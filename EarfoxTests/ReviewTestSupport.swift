import Foundation
import Testing
@testable import Earfox

// Outils communs aux tests de la relecture : faux LLM, transcriptions fabriquées, bibliothèque temporaire.

/// Faux client LLM : renvoie un texte préparé et garde les demandes reçues.
nonisolated final class FakeLLMClient: LLMClient, @unchecked Sendable {
    let model: LLMModel
    private let lock = NSLock()
    private var received: [LLMRequest] = []
    private let respond: @Sendable (LLMRequest, Int) async throws -> String

    /// `respond` reçoit la demande et son rang (0 pour la première).
    init(
        model: LLMModel = TestModels.gpt,
        respond: @escaping @Sendable (LLMRequest, Int) async throws -> String
    ) {
        self.model = model
        self.respond = respond
    }

    /// Réponses dans l'ordre ; la dernière est répétée.
    convenience init(responses: [String]) {
        self.init { _, index in responses[min(index, responses.count - 1)] }
    }

    func complete(_ request: LLMRequest) async throws -> LLMResponse {
        let index = lock.withLock {
            received.append(request)
            return received.count - 1
        }
        return LLMResponse(text: try await respond(request, index))
    }

    var requests: [LLMRequest] { lock.withLock { received } }
}

/// Barrière ouverte par le test, pour retenir une réponse du faux LLM.
nonisolated final class TestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false

    func open() { lock.withLock { opened = true } }

    func wait() async throws {
        while !lock.withLock({ opened }) {
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

nonisolated enum TestModels {
    static let gpt = LLMModel(provider: .openAI, modelID: "gpt-test", displayName: "GPT test", detail: "")
}

nonisolated enum TestTranscripts {
    /// Un tour par élément ; les mots sont séparés par des espaces. « […] » donne un passage non transcrit,
    /// un mot entre parenthèses un son (« (rires) »). Chaque mot dure 0,4 s.
    static func make(
        _ turns: [(speaker: String, text: String)],
        createdAt: Date = Date(timeIntervalSince1970: 1_800_000_000),
        languageCode: String? = "fr"
    ) -> Transcript {
        var time: TimeInterval = 0
        let segments = turns.map { turn in
            let words = turn.text.split(separator: " ").map { piece -> TranscriptWord in
                defer { time += 0.4 }
                let text = String(piece)
                if text == ReviewPrompt.untranscribedMark {
                    return .untranscribed(start: time, end: time + 0.4)
                }
                if text.hasPrefix("("), text.hasSuffix(")") {
                    return TranscriptWord(text: text, start: time, end: time + 0.4, kind: .audioEvent)
                }
                return TranscriptWord(text: text, start: time, end: time + 0.4)
            }
            time += 1
            return TranscriptSegment(speakerID: turn.speaker, words: words)
        }
        return Transcript(engineID: "test", engineName: "Test", languageCode: languageCode, createdAt: createdAt, segments: segments)
    }

    /// Tour de `count` mots numérotés : « mot1 mot2 … ».
    static func words(_ count: Int, prefix: String = "mot") -> String {
        (1...max(1, count)).map { "\(prefix)\($0)" }.joined(separator: " ")
    }
}

/// Réponse JSON du LLM, construite comme le ferait le modèle.
nonisolated func reviewJSON(_ items: [[String: Any]]) -> String {
    let full = items.map { item -> [String: Any] in
        var entry: [String: Any] = [
            "replacement": "", "level": "correction", "reason": "", "question": "",
            "alternatives": [String](), "glossary_term": "",
        ]
        entry.merge(item) { _, new in new }
        return entry
    }
    let data = try! JSONSerialization.data(withJSONObject: ["items": full], options: [.sortedKeys])
    return String(decoding: data, as: UTF8.self)
}

/// Dossier temporaire unique, supprimé par `cleanUp()`. Jamais la vraie bibliothèque ni le vrai glossaire.
@MainActor
final class TestLibrary {
    let root: URL
    let store: LibraryStore
    let glossary: GlossaryStore

    init() {
        root = FileManager.default.temporaryDirectory
            .appending(path: "earfox-review-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        store = LibraryStore(rootURL: root.appending(path: "Library", directoryHint: .isDirectory))
        glossary = GlossaryStore(fileURL: root.appending(path: "glossary.json"))
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }

    /// Crée un enregistrement (sans audio) et, si donnée, sa transcription brute.
    @discardableResult
    func addRecording(transcript: Transcript?, context: String? = nil, speakers: [Speaker]? = nil) throws -> UUID {
        var recording = Recording(title: "Test", audioFileName: "audio.m4a", status: transcript == nil ? .ready : .transcribed)
        recording.context = context
        if let transcript {
            recording.speakers = speakers ?? TranscriptBuilder.makeSpeakers(for: transcript)
        }
        try FileManager.default.createDirectory(at: store.folderURL(for: recording.id), withIntermediateDirectories: true)
        store.update(recording)
        store.reload()
        if let transcript { try store.saveRawTranscript(transcript, for: recording.id) }
        return recording.id
    }

    /// Fichiers `review-<date>.json` archivés pour cet enregistrement.
    func archivedReviews(_ id: UUID) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: store.folderURL(for: id), includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.lastPathComponent.hasPrefix("review-") }
    }

    func hasReviewFile(_ id: UUID) -> Bool {
        FileManager.default.fileExists(atPath: store.folderURL(for: id).appending(path: "review.json").path)
    }
}

/// Attend qu'une condition soit vraie (5 s au plus).
@MainActor
func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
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
