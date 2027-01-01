import Foundation
import Testing
@testable import Earfox

// Outils communs aux tests de la mise en forme : transcriptions avec pauses, faux LLM, bibliothèque temporaire.
// Indépendants de ceux de la relecture, pour ne pas dépendre de leurs évolutions.

nonisolated enum FormattingFixtures {
    static let createdAt = Date(timeIntervalSince1970: 1_800_000_000)

    /// Un tour par élément ; les mots sont séparés par des espaces. Chaque mot dure 0,3 s, 0,1 s de silence entre
    /// deux mots ; « | » ajoute une pause d'une seconde. « […] » donne un passage non transcrit, un mot entre
    /// parenthèses un son (« (rires) »).
    static func transcript(
        _ turns: [(speaker: String, text: String)],
        languageCode: String? = "fr",
        createdAt: Date = FormattingFixtures.createdAt
    ) -> Transcript {
        var time: TimeInterval = 0
        let segments = turns.map { turn -> TranscriptSegment in
            var words: [TranscriptWord] = []
            for piece in turn.text.split(separator: " ") {
                let text = String(piece)
                if text == "|" {
                    time += 1
                    continue
                }
                if text == FormattingPrompt.untranscribedMark {
                    words.append(.untranscribed(start: time, end: time + 1))
                    time += 1.1
                    continue
                }
                let kind: TranscriptWord.Kind = text.hasPrefix("(") && text.hasSuffix(")") ? .audioEvent : .word
                words.append(TranscriptWord(text: text, start: time, end: time + 0.3, kind: kind))
                time += 0.4
            }
            time += 1
            return TranscriptSegment(speakerID: turn.speaker, words: words)
        }
        return Transcript(engineID: "test", engineName: "Test", languageCode: languageCode, createdAt: createdAt, segments: segments)
    }

    /// Jetons d'un tour seul, après les règles fixes.
    static func rules(_ text: String, languageCode: String? = "fr", options: FormattingOptions = FormattingOptions()) -> [FormattedToken] {
        let transcript = transcript([("S1", text)], languageCode: languageCode)
        return FormattingRules.apply(
            to: ReviewedText.words(of: transcript.segments[0], review: nil),
            languageCode: languageCode, options: options
        )
    }

    /// Texte propre d'un tour seul, après les règles fixes (paragraphes séparés d'une ligne vide).
    static func clean(_ text: String, languageCode: String? = "fr", options: FormattingOptions = FormattingOptions()) -> String {
        cleanText(rules(text, languageCode: languageCode, options: options), languageCode: languageCode)
    }

    /// Texte propre (paragraphes séparés d'une ligne vide), avec la typographie de la langue.
    static func cleanText(_ tokens: [FormattedToken], languageCode: String? = "fr") -> String {
        FormattingRenderer.paragraphs(of: tokens, languageCode: languageCode).joined(separator: "\n\n")
    }

    static func cleanText(_ turn: FormattedTurn?, languageCode: String? = "fr") -> String {
        cleanText(turn?.tokens ?? [], languageCode: languageCode)
    }
}

/// Faux LLM : répond avec une fonction de la demande et de son rang, et garde les demandes reçues.
nonisolated final class FormattingFakeLLM: LLMClient, @unchecked Sendable {
    let model: LLMModel
    private let lock = NSLock()
    private var received: [LLMRequest] = []
    private let respond: @Sendable (LLMRequest, Int) async throws -> String

    init(
        model: LLMModel = LLMModel(provider: .openAI, modelID: "gpt-format-test", displayName: "GPT format test", detail: ""),
        respond: @escaping @Sendable (LLMRequest, Int) async throws -> String
    ) {
        self.model = model
        self.respond = respond
    }

    /// Un tour du message envoyé.
    struct PromptTurn: Sendable {
        var number: Int
        var text: String
    }

    /// Réécrit le texte de chaque tour reçu avec `transform`, en gardant les numéros.
    convenience init(transforming transform: @escaping @Sendable (PromptTurn) -> String) {
        self.init { request, _ in
            FormattingFakeLLM.turns(in: request.prompt)
                .map { "[\($0.number)]\n\(transform($0))" }
                .joined(separator: "\n\n")
        }
    }

    func complete(_ request: LLMRequest) async throws -> LLMResponse {
        let index = lock.withLock {
            received.append(request)
            return received.count - 1
        }
        return LLMResponse(text: try await respond(request, index))
    }

    var requests: [LLMRequest] { lock.withLock { received } }

    /// Tours du message envoyé : « [n] » sur une ligne, puis le texte.
    static func turns(in prompt: String) -> [PromptTurn] {
        var turns: [PromptTurn] = []
        for line in prompt.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("["), trimmed.hasSuffix("]"), let number = Int(trimmed.dropFirst().dropLast()) {
                turns.append(PromptTurn(number: number, text: ""))
            } else if !turns.isEmpty {
                let last = turns.count - 1
                turns[last].text += (turns[last].text.isEmpty ? "" : " ") + trimmed
            }
        }
        return turns
    }
}

/// Barrière ouverte par le test, pour retenir une réponse du faux LLM.
nonisolated final class FormattingGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false

    func open() { lock.withLock { opened = true } }

    func wait() async throws {
        while !lock.withLock({ opened }) {
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// Générateur pseudo-aléatoire reproductible (SplitMix64).
nonisolated struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Écarts entre une mise en forme et la référence (règles fixes seules) qui montreraient un mot perdu ou inventé :
/// même nombre de jetons, mêmes mots d'origine, mêmes retraits (seule la ponctuation donnée comme un mot à part peut
/// céder la place à celle du LLM), mêmes mots (à la ponctuation et à la casse près), sons et passages non transcrits
/// identiques (un son peut gagner un signe de fin), et texte propre fait des mêmes mots. Vide si tout va bien.
nonisolated func wordDifferences(_ result: FormattedTranscript, reference: FormattedTranscript, languageCode: String? = "fr") -> [String] {
    var differences: [String] = []
    guard result.turns.count == reference.turns.count else {
        return ["\(result.turns.count) tours au lieu de \(reference.turns.count)"]
    }
    for (turn, expected) in zip(result.turns, reference.turns) {
        guard turn.segmentID == expected.segmentID, turn.tokens.count == expected.tokens.count else {
            differences.append("tour \(turn.segmentID) : jetons différents")
            continue
        }
        for (token, reference) in zip(turn.tokens, expected.tokens) {
            let punctuationGivenWay = token.removed && !reference.removed && token.removalReason == .punctuation
                && FormattingText.isPunctuationOnly(reference.text)
            if token.sourceIndices != reference.sourceIndices || (token.removed != reference.removed && !punctuationGivenWay)
                || token.ellipsis != reference.ellipsis || token.kind != reference.kind {
                differences.append("« \(token.text) » : marques différentes de « \(reference.text) »")
            }
            if FormattingText.keys(token.text) != FormattingText.keys(reference.text) {
                differences.append("« \(token.text) » au lieu de « \(reference.text) »")
            }
            if token.text.contains("\u{00A0}") {
                differences.append("espace insécable dans « \(token.text) »")
            }
            if token.kind != .word || FormattingText.isBracketedTag(reference.text) {
                let added = token.text.dropFirst(reference.text.count)
                if !token.text.hasPrefix(reference.text) || !added.allSatisfy(FormattingText.soundTrailing.contains) {
                    differences.append("son ou passage changé : « \(token.text) »")
                }
            }
        }
        let words = FormattingRenderer.paragraphs(of: turn.tokens, languageCode: languageCode).flatMap { FormattingText.keys($0) }
        let expectedWords = FormattingRenderer.paragraphs(of: expected.tokens, languageCode: languageCode).flatMap { FormattingText.keys($0) }
        if words != expectedWords {
            differences.append("texte propre : \(words) au lieu de \(expectedWords)")
        }
    }
    return differences
}

/// Bibliothèque dans un dossier temporaire unique, supprimé par `cleanUp()`. Jamais la vraie bibliothèque.
@MainActor
final class FormattingTestLibrary {
    let root: URL
    let store: LibraryStore

    init() {
        root = FileManager.default.temporaryDirectory
            .appending(path: "earfox-formatting-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        store = LibraryStore(rootURL: root.appending(path: "Library", directoryHint: .isDirectory))
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }

    /// Crée un enregistrement (sans audio), sa transcription brute et, si donnée, sa relecture.
    @discardableResult
    func addRecording(transcript: Transcript, review: Review? = nil, speakers: [Speaker]? = nil) throws -> UUID {
        var recording = Recording(title: "Test", audioFileName: "audio.m4a", status: .transcribed)
        recording.speakers = speakers ?? transcript.speakerIDs.enumerated().map { Speaker(id: $1, colorIndex: $0) }
        try FileManager.default.createDirectory(at: store.folderURL(for: recording.id), withIntermediateDirectories: true)
        store.update(recording)
        store.reload()
        try store.saveRawTranscript(transcript, for: recording.id)
        if let review { try store.saveReview(review, for: recording.id) }
        return recording.id
    }

    func formattedFileExists(_ id: UUID) -> Bool {
        FileManager.default.fileExists(atPath: store.folderURL(for: id).appending(path: FormattingStore.fileName).path)
    }
}

/// Attend qu'une condition soit vraie (5 s au plus).
@MainActor
func waitUntilFormatting(timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while !condition() {
        if clock.now > deadline {
            Issue.record("Délai dépassé")
            return
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}
