import Foundation
import Testing
@testable import Earfox

/// Relecture réelle avec GPT, sur une transcription fabriquée à partir d'une vérité terrain
/// (`reunion4-fr.truth.json`) où l'on a glissé 5 erreurs réalistes. Un appel payant par lancement
/// (deux si le bloc est réessayé). Lancer avec :
///
///     TEST_RUNNER_EARFOX_OPENAI_LIVE=1 TEST_RUNNER_OPENAI_API_KEY=… \
///     TEST_RUNNER_EARFOX_REVIEW_MODEL=openAI/gpt-5-mini \
///     xcodebuild test-without-building … -only-testing:EarfoxTests/ReviewLiveTests
///
/// `EARFOX_REVIEW_MODEL` : identifiant du catalogue (`LLMModel.id`), GPT-5 mini par défaut. Sans clé ni coût avec
/// `localServer/default` (serveur lancé sur le port 8080) ou `appleIntelligence/on-device`.
/// Les propositions et la consommation sont imprimées (lignes `REVIEW|`) ; la clé, jamais.
@Suite("Relecture : test réel")
struct ReviewLiveTests {
    nonisolated static let environment = ProcessInfo.processInfo.environment
    nonisolated static let enabled = environment["EARFOX_OPENAI_LIVE"] == "1"

    struct Truth: Decodable {
        struct Line: Decodable {
            var speaker: String
            var start: Double
            var end: Double
            var text: String
        }
        var lines: [Line]
    }

    /// Erreur glissée dans la vérité terrain.
    struct InjectedError {
        enum Kind: String { case glossary, homophone, absurd }
        /// Réplique concernée (index dans `lines`).
        var line: Int
        /// Texte juste…
        var truth: String
        /// …remplacé par ce que le moteur aurait pu entendre.
        var wrong: String
        var kind: Kind
        /// Terme attendu dans la correction (erreurs du glossaire).
        var expected: String?
    }

    static let errors: [InjectedError] = [
        InjectedError(line: 5, truth: "Camille,", wrong: "Camil,", kind: .glossary, expected: "Camille"),
        InjectedError(line: 9, truth: "Thomas,", wrong: "Tu m'as,", kind: .glossary, expected: "Thomas"),
        InjectedError(line: 3, truth: "la nuit.", wrong: "l'ennui.", kind: .homophone),
        InjectedError(line: 4, truth: "captures d'écran", wrong: "captures des crans", kind: .homophone),
        InjectedError(line: 11, truth: "nom de version", wrong: "nom de verre Sion", kind: .absurd),
    ]

    static let glossary = [
        GlossaryEntry(term: "Camille", note: "design", source: .manual),
        GlossaryEntry(term: "Thomas", note: "serveur", source: .manual),
        GlossaryEntry(term: "Earfox", note: "app de transcription", source: .manual),
    ]

    static let context = "Réunion d'équipe hebdomadaire."

    /// Transcription comme un moteur la rendrait : une réplique par tour, mots répartis sur la durée.
    static func transcript() throws -> (Transcript, [(segment: Int, range: Range<Int>, error: InjectedError)]) {
        let truth = try JSONDecoder().decode(Truth.self, from: Data(contentsOf: Fixtures.url("reunion4-fr.truth", "json")))
        var labels: [String: String] = [:]
        var segments: [TranscriptSegment] = []
        for (index, line) in truth.lines.enumerated() {
            var text = line.text
            for error in errors where error.line == index {
                let range = try #require(text.range(of: error.truth), "« \(error.truth) » absent de la réplique \(index)")
                text.replaceSubrange(range, with: error.wrong)
            }
            let pieces = text.split(separator: " ").map(String.init)
            let step = (line.end - line.start) / Double(max(1, pieces.count))
            let words = pieces.enumerated().map { position, piece in
                TranscriptWord(text: piece, start: line.start + Double(position) * step, end: line.start + Double(position + 1) * step)
            }
            let speaker = labels[line.speaker] ?? "S\(labels.count + 1)"
            labels[line.speaker] = speaker
            segments.append(TranscriptSegment(speakerID: speaker, words: words))
        }
        let transcript = Transcript(engineID: "test", engineName: "Vérité terrain abîmée", languageCode: "fr", segments: segments)

        let located = try errors.map { error in
            let match = try #require(QuoteMatcher.locate(
                quote: error.wrong, turnIndex: error.line, in: segments, allowed: error.line..<(error.line + 1)
            ))
            return (segment: match.segmentIndex, range: match.wordRange, error: error)
        }
        return (transcript, located)
    }

    @Test("Transcription construite : les erreurs sont bien en place")
    func fixtureIsBuilt() throws {
        let (transcript, located) = try Self.transcript()
        #expect(transcript.segments.count == 13)
        #expect(located.count == Self.errors.count)
        #expect(transcript.segments[5].text.hasPrefix("Camil, tu peux"))
    }

    @Test(
        "Relecture réelle : erreurs du glossaire corrigées, autres signalées, peu de fausses alertes",
        .enabled(if: ReviewLiveTests.enabled),
        .timeLimit(.minutes(5))
    )
    func live() async throws {
        let modelID = Self.environment["EARFOX_REVIEW_MODEL"].flatMap { $0.isEmpty ? nil : $0 } ?? "openAI/gpt-5-mini"
        let model = try #require(LLMCatalog.model(id: modelID), "Modèle inconnu : \(modelID)")
        let key = model.provider.requiresKey
            ? try #require(Self.environment["OPENAI_API_KEY"].flatMap { $0.isEmpty ? nil : $0 }, "OPENAI_API_KEY absente")
            : ""
        let (transcript, located) = try Self.transcript()

        let client = UsageRecorder(LLMCatalog.makeClient(for: model, apiKey: key))
        let engine = ReviewEngine(client: client)
        let start = Date()
        let outcome = try await engine.review(transcript: transcript, speakers: [], context: Self.context, glossary: Self.glossary)
        if let failure = outcome.failure { Issue.record("Bloc en échec : \(failure.localizedDescription)") }
        let items = outcome.items
        let seconds = Date().timeIntervalSince(start)

        for (index, usage) in client.usages.enumerated() {
            print("REVIEW| \(model.id) appel \(index + 1) : in=\(usage.input ?? -1) out=\(usage.output ?? -1) jetons")
        }
        print("REVIEW| \(model.id) : \(items.count) proposition(s) en \(String(format: "%.1f", seconds)) s")
        let order = Dictionary(uniqueKeysWithValues: transcript.segments.enumerated().map { ($1.id, $0) })
        func overlaps(_ item: ReviewItem, _ spot: (segment: Int, range: Range<Int>, error: InjectedError)) -> Bool {
            order[item.segmentID] == spot.segment && item.wordRange.overlaps(spot.range)
        }
        for item in items {
            let turn = order[item.segmentID] ?? -1
            let target = located.first { overlaps(item, $0) }.map { "erreur \($0.error.kind.rawValue)" } ?? "FAUSSE ALERTE ?"
            var line = "REVIEW| [\(turn + 1)] \(item.level.rawValue) « \(item.original) » → « \(item.replacement) »"
            if !item.alternatives.isEmpty { line += " (ou \(item.alternatives.map { "« \($0) »" }.joined(separator: ", ")))" }
            line += " · \(target) · \(item.reason)"
            if let question = item.question { line += " · Q : \(question)" }
            if let term = item.glossaryTerm { line += " · glossaire : \(term)" }
            print(line)
        }

        for spot in located {
            let found = items.filter { overlaps($0, spot) }
            print("REVIEW| \(spot.error.kind.rawValue) « \(spot.error.wrong) » (vrai : « \(spot.error.truth) ») : "
                + (found.isEmpty ? "MANQUÉE" : found.map(\.level.rawValue).joined(separator: ", ")))
            if let expected = spot.error.expected {
                #expect(found.contains { $0.level == .correction && QuoteMatcher.comparable($0.replacement).contains(QuoteMatcher.comparable(expected)) },
                        "« \(spot.error.wrong) » devait être corrigé en « \(expected) »")
            } else {
                #expect(!found.isEmpty, "« \(spot.error.wrong) » n'a pas été signalé")
            }
        }
        let falseAlerts = items.filter { item in !located.contains { overlaps(item, $0) } }
        print("REVIEW| fausses alertes sur le texte intact : \(falseAlerts.count)")
        #expect(falseAlerts.count <= 3)
    }
}

/// Garde la consommation de chaque appel, pour l'imprimer.
private nonisolated final class UsageRecorder: LLMClient, @unchecked Sendable {
    let base: any LLMClient
    private let lock = NSLock()
    private var recorded: [(input: Int?, output: Int?)] = []

    init(_ base: any LLMClient) { self.base = base }

    var model: LLMModel { base.model }
    var usages: [(input: Int?, output: Int?)] { lock.withLock { recorded } }

    func complete(_ request: LLMRequest) async throws -> LLMResponse {
        let response = try await base.complete(request)
        lock.withLock { recorded.append((response.inputTokens, response.outputTokens)) }
        return response
    }
}
