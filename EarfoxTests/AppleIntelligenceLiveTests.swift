import Foundation
import FoundationModels
import Testing
@testable import Earfox

/// Apple Intelligence en vrai, sur ce Mac : gratuit, local, aucune clé. Désactivé par défaut ; lancer avec :
///
///     TEST_RUNNER_EARFOX_APPLE_LLM_LIVE=1 xcodebuild test-without-building … \
///       -only-testing:EarfoxTests/AppleIntelligenceLiveTests
///
/// Les propositions, la consommation et les mesures de la fenêtre sont imprimées (lignes `APPLE|`).
@Suite("Apple Intelligence : test réel", .serialized)
struct AppleIntelligenceLiveTests {
    nonisolated static let enabled = ProcessInfo.processInfo.environment["EARFOX_APPLE_LLM_LIVE"] == "1"

    static var model: LLMModel { LLMCatalog.model(id: LLMCatalog.appleModelID)! }

    /// Trois tours ; « Air Fox » est glissé à la place d'« Earfox » (terme du glossaire) dans le deuxième.
    static let transcript = TestTranscripts.make([
        ("S1", "Bonjour à tous, on fait le point sur la nouvelle version de l'application."),
        ("S2", "J'ai installé la nouvelle version d'Air Fox hier soir et la transcription marche très bien."),
        ("S1", "Parfait, on peut l'envoyer aux testeurs vendredi."),
    ])
    static let glossary = [GlossaryEntry(term: "Earfox", note: "app de transcription", source: .manual)]

    @Test(
        "Relecture réelle de 3 tours : l'erreur glissée est signalée, peu de fausses alertes",
        .enabled(if: AppleIntelligenceLiveTests.enabled),
        .timeLimit(.minutes(3))
    )
    func review() async throws {
        try #require(AppleFoundationClient.readiness() == .ready, "Apple Intelligence n'est pas prête sur ce Mac")
        let client = AppleUsageRecorder(LLMCatalog.makeClient(for: Self.model, apiKey: ""))
        let start = Date()
        let outcome = try await ReviewEngine(client: client).review(
            transcript: Self.transcript, speakers: [], context: "Réunion d'équipe.", glossary: Self.glossary
        )
        let seconds = Date().timeIntervalSince(start)
        if let failure = outcome.failure { Issue.record("Bloc en échec : \(failure.localizedDescription)") }
        for (index, call) in client.calls.enumerated() {
            print("APPLE| relecture appel \(index + 1) : in=\(call.input ?? -1) out=\(call.output ?? -1) jetons")
            print("APPLE| réponse brute : \(call.text)")
        }
        print("APPLE| relecture : \(outcome.items.count) proposition(s) en \(String(format: "%.1f", seconds)) s")
        let turns = Dictionary(uniqueKeysWithValues: Self.transcript.segments.enumerated().map { ($1.id, $0) })
        for item in outcome.items {
            var line = "APPLE| [\((turns[item.segmentID] ?? -1) + 1)] \(item.level.rawValue) « \(item.original) » → « \(item.replacement) » · \(item.reason)"
            if let question = item.question { line += " · Q : \(question)" }
            if let term = item.glossaryTerm { line += " · glossaire : \(term)" }
            print(line)
        }

        // « Air Fox » : mots 7 et 8 du deuxième tour (« d'Air Fox »).
        let error = Self.transcript.segments[1].id
        let found = outcome.items.filter { $0.segmentID == error && $0.original.contains("Fox") }
        print("APPLE| erreur glissée « d'Air Fox » : " + (found.isEmpty ? "MANQUÉE" : found.map { "\($0.level.rawValue) → « \($0.replacement) »" }.joined(separator: ", ")))
        #expect(!found.isEmpty, "« Air Fox » n'a pas été signalé")
        #expect(found.contains { $0.replacement.contains("Earfox") }, "« Air Fox » devait devenir « Earfox »")
        let falseAlerts = outcome.items.filter { !($0.segmentID == error && $0.original.contains("Fox")) }
        print("APPLE| fausses alertes : \(falseAlerts.count)")
        #expect(falseAlerts.count <= 1)
    }

    @Test(
        "Mise en forme réelle des mêmes 3 tours : ponctuée, aucun mot perdu",
        .enabled(if: AppleIntelligenceLiveTests.enabled),
        .timeLimit(.minutes(3))
    )
    func formatting() async throws {
        try #require(AppleFoundationClient.readiness() == .ready, "Apple Intelligence n'est pas prête sur ce Mac")
        let raw = TestTranscripts.make([
            ("S1", "bonjour à tous euh on fait le point sur la nouvelle version de l'application"),
            ("S2", "j'ai installé la nouvelle version hier soir et la transcription marche très bien est-ce que tu l'as testée"),
            ("S1", "oui parfait on peut l'envoyer aux testeurs vendredi"),
        ])
        let client = LLMCatalog.makeClient(for: Self.model, apiKey: "")
        let start = Date()
        let formatted = try await FormattingEngine(client: client).format(transcript: raw, review: nil)
        print("APPLE| mise en forme en \(String(format: "%.1f", Date().timeIntervalSince(start))) s, problème : \(formatted.llmIssue ?? "aucun")")
        for turn in formatted.turns {
            print("APPLE| \(turn.status) : \(FormattingRenderer.paragraphs(of: turn.tokens, languageCode: raw.languageCode).joined(separator: " ¶ "))")
        }
        #expect(formatted.llmIssue == nil)
        #expect(formatted.turns.allSatisfy { $0.status == .punctuated })
    }

    /// Le pire cas prévu tient-il dans la fenêtre ? Consigne courte, schéma, 30 termes de glossaire bornés,
    /// contexte borné, et un bloc de 500 mots en tours courts (les 5 vérités terrain bout à bout, 48 tours).
    @Test(
        "Fenêtre : le pire cas d'un bloc de 500 mots laisse de la place à la réponse",
        .enabled(if: AppleIntelligenceLiveTests.enabled),
        .timeLimit(.minutes(1))
    )
    func windowBudget() async throws {
        guard #available(macOS 26.4, *) else { return }
        let language = SystemLanguageModel.default
        print("APPLE| fenêtre de contexte : \(language.contextSize) jetons")
        if #available(macOS 27, *) { print("APPLE| variante : \(language.variant.displayName)") }

        let transcript = try Self.fixtureDialogue()
        let words = ReviewEngine.wordCounts(transcript).reduce(0, +)
        let glossary = (1...30).map { index in
            GlossaryEntry(term: "NomPropre\(index)", misheard: ["nom propre \(index)", "non propre", "nom pro"],
                          note: "client important du projet, à bien écrire", source: .manual)
        }
        let context = (1...100).map { _ in "réunion" }.joined(separator: " ")
        let system = ReviewPrompt.system(audioLanguageCode: "fr", context: context, glossary: glossary, style: .compact)
        let chunk = ReviewEngine.Chunk(reviewRange: 0..<transcript.segments.count, contextRange: 0..<transcript.segments.count)
        let request = LLMRequest(
            system: system,
            prompt: ReviewPrompt.userMessage(turns: ReviewEngine.turns(for: chunk, transcript: transcript, speakers: []), style: .compact),
            jsonSchema: ReviewPrompt.jsonSchema
        )
        let instructions = try await language.tokenCount(for: Instructions(AppleFoundationClient.instructions(for: request)))
        let prompt = try await language.tokenCount(for: Prompt(request.prompt))
        let reviewLeft = language.contextSize - instructions - prompt
        print("APPLE| relecture, \(words) mots en \(transcript.segments.count) tours : consigne+schéma+glossaire+contexte=\(instructions), tours=\(prompt), reste pour la réponse=\(reviewLeft)")
        #expect(reviewLeft >= 800, "Moins de 800 jetons pour la réponse de la relecture")

        let formatting = FormattingPrompt.userMessage(
            turns: transcript.segments.enumerated().map { FormattingPrompt.Turn(number: $0 + 1, text: $1.text) },
            languageCode: "fr"
        )
        let formatSystem = try await language.tokenCount(for: Instructions(FormattingPrompt.system))
        let formatPrompt = try await language.tokenCount(for: Prompt(formatting))
        // La réponse reprend le texte avec la ponctuation : compter un peu plus que le message.
        let formatLeft = language.contextSize - formatSystem - formatPrompt - formatPrompt * 11 / 10
        print("APPLE| mise en forme : consigne=\(formatSystem), tours=\(formatPrompt), reste après une réponse estimée=\(formatLeft)")
        #expect(formatLeft >= 0)
    }

    /// Les cinq vérités terrain bout à bout : ~500 mots de dialogue en tours courts.
    static func fixtureDialogue() throws -> Earfox.Transcript {
        struct Truth: Decodable {
            struct Line: Decodable {
                var speaker: String
                var text: String
            }
            var lines: [Line]
        }
        var turns: [(speaker: String, text: String)] = []
        var labels: [String: String] = [:]
        for name in ["reunion3-fr", "reunion4-fr", "reunion6-fr", "solo-fr", "duo-court-fr"] {
            let truth = try JSONDecoder().decode(Truth.self, from: Data(contentsOf: Fixtures.url("\(name).truth", "json")))
            for line in truth.lines {
                let label = labels[line.speaker] ?? "S\(labels.count + 1)"
                labels[line.speaker] = label
                turns.append((speaker: label, text: line.text))
            }
        }
        return TestTranscripts.make(turns)
    }
}

/// Garde la consommation et le texte de chaque appel, pour l'imprimer.
private nonisolated final class AppleUsageRecorder: LLMClient, @unchecked Sendable {
    let base: any LLMClient
    private let lock = NSLock()
    private var recorded: [(input: Int?, output: Int?, text: String)] = []

    init(_ base: any LLMClient) { self.base = base }

    var model: LLMModel { base.model }
    var calls: [(input: Int?, output: Int?, text: String)] { lock.withLock { recorded } }

    func complete(_ request: LLMRequest) async throws -> LLMResponse {
        let response = try await base.complete(request)
        lock.withLock { recorded.append((response.inputTokens, response.outputTokens, response.text)) }
        return response
    }
}
