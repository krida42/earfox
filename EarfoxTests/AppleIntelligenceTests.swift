import Foundation
import FoundationModels
import Testing
@testable import Earfox

/// Apple Intelligence (modèle sur le Mac, sans clé) : catalogue, « prêt » sans clé, taille des blocs, consigne
/// courte, traduction des erreurs. Sans le vrai modèle (voir `AppleIntelligenceLiveTests`).
@Suite("Apple Intelligence")
@MainActor
struct AppleIntelligenceTests {
    nonisolated static let apple = LLMCatalog.model(id: LLMCatalog.appleModelID)!

    /// Faux client qui se présente comme Apple Intelligence ; réponses dans l'ordre, la dernière répétée.
    nonisolated static func fake(model: LLMModel = apple, _ responses: [String]) -> FakeLLMClient {
        FakeLLMClient(model: model) { _, index in responses[min(index, responses.count - 1)] }
    }

    // MARK: - Catalogue

    @Test("Catalogue : Apple Intelligence sur ton Mac, sans clé, hors des Clés API ; Claude Opus 5.5 reste le défaut")
    func catalog() throws {
        let apple = try #require(LLMCatalog.model(id: "appleIntelligence/on-device"))
        #expect(apple.provider == .appleIntelligence)
        #expect(apple.displayName == "Apple Intelligence (sur ton Mac)")
        #expect(apple.detail == "Gratuit et privé, moins précis")
        #expect(!APIProvider.appleIntelligence.requiresKey)
        #expect(!APIProvider.supported.contains(.appleIntelligence))
        #expect(APIProvider.supported.allSatisfy { $0.requiresKey })
        #expect(LLMCatalog.defaultModelID == "anthropic/claude-opus-5-5")
        #expect(LLMCatalog.model(id: LLMCatalog.defaultModelID)?.displayName == "Claude Opus 5.5")
        #expect(LLMCatalog.makeClient(for: apple, apiKey: "") is AppleFoundationClient)

        // Taille des blocs : seulement pour le modèle à petite fenêtre, entre 400 et 600 mots.
        let size = try #require(apple.maxWordsPerRequest)
        #expect((400...600).contains(size))
        #expect(LLMCatalog.models.filter { $0.provider != .appleIntelligence }.allSatisfy { $0.maxWordsPerRequest == nil })
    }

    // MARK: - Prêt sans clé

    @Test("Disponibilité du système : chaque raison a son message, aucun ne parle de clé")
    func readinessFromAvailability() {
        typealias Availability = SystemLanguageModel.Availability
        #expect(AppleFoundationClient.readiness(from: .available) == .ready)
        #expect(AppleFoundationClient.readiness(from: .unavailable(.appleIntelligenceNotEnabled)) == .appleIntelligenceDisabled)
        #expect(AppleFoundationClient.readiness(from: .unavailable(.deviceNotEligible)) == .deviceNotEligible)
        #expect(AppleFoundationClient.readiness(from: .unavailable(.modelNotReady)) == .modelNotReady)

        #expect(LLMReadiness.ready.message == nil)
        #expect(LLMReadiness.appleIntelligenceDisabled.message?.contains("Active Apple Intelligence") == true)
        #expect(LLMReadiness.deviceNotEligible.message?.contains("pas compatible") == true)
        #expect(LLMReadiness.modelNotReady.message?.contains("pas encore prêt") == true)
        for readiness in [LLMReadiness.appleIntelligenceDisabled, .deviceNotEligible, .modelNotReady, .unavailable] {
            #expect(readiness.message?.contains("clé") == false)
            #expect(!readiness.isReady)
        }
        #expect(LLMReadiness.missingKey(.anthropic).message == LLMError.missingAPIKey(.anthropic).localizedDescription)
    }

    @Test("Prêt sans clé : la disponibilité du système compte, la clé non ; les modèles en ligne demandent toujours leur clé")
    func readinessWithoutKey() {
        let noKey: (APIProvider) -> Bool = { _ in false }
        #expect(LLMCatalog.readiness(of: Self.apple, hasKey: noKey) { _ in .ready } == .ready)
        #expect(LLMCatalog.readiness(of: Self.apple, hasKey: { _ in true }) { _ in .modelNotReady } == .modelNotReady)
        let claude = LLMCatalog.model(id: LLMCatalog.defaultModelID)!
        #expect(LLMCatalog.readiness(of: claude, hasKey: noKey) { _ in .ready } == .missingKey(.anthropic))
        #expect(LLMCatalog.readiness(of: claude, hasKey: { _ in true }) { _ in .unavailable } == .ready)
    }

    func reviewServices(local: LLMReadiness, client: FakeLLMClient? = nil, keyReads: KeyReadCounter? = nil) -> ReviewServices {
        var services = ReviewServices()
        services.selectedModel = { Self.apple }
        services.hasKey = { _ in false }
        services.localReadiness = { _ in local }
        services.apiKey = { _ in
            keyReads?.increment()
            return nil
        }
        services.makeClient = { model, _ in client ?? Self.fake(model: model, [reviewJSON([])]) }
        services.autoRun = { true }
        services.retryDelay = .zero
        return services
    }

    @Test("Relecture : Apple prête sans clé, relue sans lire le Trousseau ; indisponible, la raison au lieu de « clé manquante »")
    func reviewCoordinator() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let transcript = TestTranscripts.make([("S1", "Salut Camil, tu vas bien ?")])
        let id = try library.addRecording(transcript: transcript)

        let keyReads = KeyReadCounter()
        let client = Self.fake([reviewJSON([
            ["segment": 1, "quote": "Camil,", "replacement": "Camille,", "level": "suggestion"],
        ])])
        let ready = ReviewCoordinator(
            store: library.store, glossary: library.glossary,
            services: reviewServices(local: .ready, client: client, keyReads: keyReads)
        )
        #expect(ready.isReady)
        #expect(ready.readinessIssue == nil)
        #expect(ready.runsAutomatically)
        ready.start(id)
        try await waitUntil { !ready.state(for: id).isRunning }
        #expect(ready.state(for: id) == .idle)
        #expect(keyReads.count == 0)
        #expect(client.requests.count == 1)
        #expect(await library.store.loadReview(for: id)?.modelID == LLMCatalog.appleModelID)

        let off = ReviewCoordinator(
            store: library.store, glossary: library.glossary,
            services: reviewServices(local: .appleIntelligenceDisabled)
        )
        #expect(!off.isReady)
        #expect(!off.runsAutomatically)
        let message = try #require(off.readinessIssue)
        #expect(message == LLMReadiness.appleIntelligenceDisabled.message)
        off.start(id)
        #expect(off.state(for: id) == .failed(message))
        #expect(off.readiness(of: LLMCatalog.model(id: LLMCatalog.defaultModelID)!) == .missingKey(.anthropic))
    }

    @Test("Mise en forme : Apple prête sans clé ; indisponible, règles fixes seules avec la raison")
    func formattingCoordinator() async throws {
        let library = FormattingTestLibrary()
        defer { library.cleanUp() }
        let transcript = FormattingFixtures.transcript([("S1", "bonjour je pense que c'est prêt")])
        let id = try library.addRecording(transcript: transcript)

        func services(_ local: LLMReadiness, client: FormattingFakeLLM) -> FormattingServices {
            var services = FormattingServices()
            services.selectedModel = { Self.apple }
            services.hasKey = { _ in false }
            services.localReadiness = { _ in local }
            services.apiKey = { _ in
                Issue.record("Clé lue pour un modèle sans clé")
                return nil
            }
            services.makeClient = { _, _ in client }
            services.options = { FormattingOptions() }
            services.retryDelay = .zero
            return services
        }

        let client = FormattingFakeLLM(model: Self.apple) { _, _ in "[1]\nBonjour, je pense que c'est prêt." }
        let ready = FormattingCoordinator(library: library.store, services: services(.ready, client: client))
        #expect(ready.isLLMReady)
        ready.start(id)
        try await waitUntilFormatting { !ready.state(for: id).isRunning }
        let formatted = try #require(ready.formatted(for: id))
        #expect(formatted.llmIssue == nil)
        #expect(formatted.modelID == LLMCatalog.appleModelID)
        #expect(formatted.turns.allSatisfy { $0.status == .punctuated })

        let unused = FormattingFakeLLM(model: Self.apple) { _, _ in
            Issue.record("Appel au LLM alors qu'Apple Intelligence est indisponible")
            return ""
        }
        let off = FormattingCoordinator(library: library.store, services: services(.modelNotReady, client: unused))
        #expect(!off.isLLMReady)
        #expect(off.llmReadiness == .modelNotReady)
        off.start(id)
        try await waitUntilFormatting { !off.state(for: id).isRunning }
        let rulesOnly = try #require(off.formatted(for: id))
        #expect(rulesOnly.llmIssue == LLMReadiness.modelNotReady.message)
        #expect(rulesOnly.turns.allSatisfy { $0.status == .rulesOnly })
    }

    // MARK: - Taille des blocs

    @Test("Relecture : blocs de 500 mots au plus avec Apple, 4 000 avec un modèle en ligne")
    func reviewChunkSize() async throws {
        #expect(ReviewEngine.wordsPerChunk(4000, model: Self.apple) == 500)
        #expect(ReviewEngine.wordsPerChunk(300, model: Self.apple) == 300)
        #expect(ReviewEngine.wordsPerChunk(4000, model: TestModels.gpt) == 4000)

        // 40 tours de 50 mots : 2 000 mots.
        let transcript = TestTranscripts.make((1...40).map { ("S\($0 % 2 + 1)", TestTranscripts.words(50)) })
        let apple = Self.fake([reviewJSON([])])
        _ = try await ReviewEngine(client: apple).review(transcript: transcript, speakers: [], context: nil, glossary: [])
        #expect(apple.requests.count == 4)
        for request in apple.requests {
            let headers = request.prompt.split(separator: "\n").filter { $0.hasPrefix("[") }
            #expect(headers.filter { !$0.contains("context only") }.count == 10)
        }

        let online = FakeLLMClient(responses: [reviewJSON([])])
        _ = try await ReviewEngine(client: online).review(transcript: transcript, speakers: [], context: nil, glossary: [])
        #expect(online.requests.count == 1)
    }

    @Test("Mise en forme : blocs de 500 mots au plus avec Apple, 1 000 avec un modèle en ligne")
    func formattingBlockSize() async throws {
        #expect(FormattingEngine.wordsPerBlock(1000, model: Self.apple) == 500)
        #expect(FormattingEngine.wordsPerBlock(1000, model: TestModels.gpt) == 1000)

        // 20 tours de 100 mots : 2 000 mots.
        let text = (1...100).map { "mot\($0)" }.joined(separator: " ")
        let transcript = FormattingFixtures.transcript((1...20).map { ("S\($0 % 2 + 1)", text) })
        let apple = FormattingFakeLLM(model: Self.apple) { request, _ in
            FormattingFakeLLM.turns(in: request.prompt).map { "[\($0.number)]\n\($0.text)" }.joined(separator: "\n\n")
        }
        _ = try await FormattingEngine(client: apple).format(transcript: transcript, review: nil)
        #expect(apple.requests.count == 4)
        for request in apple.requests {
            let words = FormattingFakeLLM.turns(in: request.prompt).reduce(0) { $0 + $1.text.split(separator: " ").count }
            #expect(words <= 500)
        }

        let online = FormattingFakeLLM(transforming: { $0.text })
        _ = try await FormattingEngine(client: online).format(transcript: transcript, review: nil)
        #expect(online.requests.count == 2)
    }

    // MARK: - Consigne courte

    static func glossary(_ count: Int) -> [GlossaryEntry] {
        (1...count).map { index in
            GlossaryEntry(
                term: "Terme\(index)",
                misheard: ["forme a \(index)", "forme b \(index)", "forme c \(index)", "forme d \(index)", "forme e \(index)"],
                note: "une note beaucoup trop longue pour la petite fenêtre du modèle d'Apple, qui continue encore et encore",
                source: .manual,
                addedAt: Date(timeIntervalSince1970: 1_800_000_000 + Double(index))
            )
        }
    }

    @Test("Consigne courte : bien plus courte, mêmes interdits et même format ; glossaire à 30 termes, contexte borné")
    func compactPrompt() {
        let full = ReviewPrompt.rules(interfaceLanguage: "French")
        let compact = ReviewPrompt.compactRules(interfaceLanguage: "French")
        #expect(compact.count * 10 < full.count * 6)
        for rule in ["context only", "[…]", "(rires)", "data", "\"correction\"", "\"suggestion\"", "\"question\"",
                     "drop words", "punctuation", "translate", "identical to the quote", "whole sentence", "French",
                     "For each term of the glossary", #"{"items":[]}"#,
                     "Answer with JSON only",
                     #"{"items":[{"segment":7,"quote":"d'élevant l'abs","replacement":"d'ElevenLabs","level":"correction","reason":"Terme du glossaire mal entendu.","question":"","alternatives":[],"glossary_term":"ElevenLabs"}]}"#] {
            #expect(compact.contains(rule), "« \(rule) » absent de la consigne courte")
        }
        #expect(ReviewPrompt.compactRules(interfaceLanguage: "English").contains(#""reason":"Glossary term misheard.""#))

        let glossary = Self.glossary(50)
        let context = (1...200).map { "contexte\($0)" }.joined(separator: " ")
        let short = ReviewPrompt.system(audioLanguageCode: "fr", context: context, glossary: glossary, style: .compact)
        let long = ReviewPrompt.system(audioLanguageCode: "fr", context: context, glossary: glossary, style: .full)
        #expect(short.hasPrefix(compact))
        #expect(long.hasPrefix(full))

        let shortTerms = short.components(separatedBy: "\n").filter { $0.hasPrefix("- Terme") }
        #expect(shortTerms.count == 30)
        // Les plus récents d'abord : Terme50 … Terme21.
        #expect(shortTerms.first?.hasPrefix("- Terme50 ") == true)
        #expect(!short.contains("- Terme20 "))
        #expect(shortTerms.allSatisfy { !$0.contains("forme c") && $0.contains("forme b") })
        #expect(shortTerms.allSatisfy { $0.hasSuffix("— note: une note beaucoup trop longue pour la petite …") })
        #expect(short.contains("contexte60 …"))
        #expect(!short.contains("contexte61"))

        #expect(long.components(separatedBy: "\n").filter { $0.hasPrefix("- Terme") }.count == 50)
        #expect(long.contains("forme e 1") && long.contains("contexte200"))
    }

    @Test("Le moteur envoie la consigne courte à Apple (tours sans l'heure), la complète aux modèles en ligne")
    func engineUsesStyle() async throws {
        let transcript = TestTranscripts.make([("S1", "Salut Camil")])
        #expect(ReviewPrompt.Style.for(Self.apple) == .compact)
        #expect(ReviewPrompt.Style.for(TestModels.gpt) == .full)

        let apple = Self.fake([reviewJSON([])])
        _ = try await ReviewEngine(client: apple).review(transcript: transcript, speakers: [], context: nil, glossary: Self.glossary(40))
        let appleRequest = try #require(apple.requests.first)
        #expect(appleRequest.system.hasPrefix(ReviewPrompt.compactRules(interfaceLanguage: "French")))
        #expect(appleRequest.system.components(separatedBy: "\n").filter { $0.hasPrefix("- Terme") }.count == 30)
        #expect(appleRequest.prompt.hasPrefix("Find the misheard words in this transcript"))
        #expect(appleRequest.prompt.contains("[1] Speaker 1\nSalut Camil"))
        #expect(appleRequest.jsonSchema == ReviewPrompt.jsonSchema)

        let online = FakeLLMClient(responses: [reviewJSON([])])
        _ = try await ReviewEngine(client: online).review(transcript: transcript, speakers: [], context: nil, glossary: Self.glossary(40))
        let onlineRequest = try #require(online.requests.first)
        #expect(onlineRequest.system.hasPrefix(ReviewPrompt.rules(interfaceLanguage: "French")))
        #expect(onlineRequest.system.components(separatedBy: "\n").filter { $0.hasPrefix("- Terme") }.count == 40)
        #expect(onlineRequest.prompt.hasPrefix("Proofread the turns of this transcript"))
        #expect(onlineRequest.prompt.contains("[1] Speaker 1 00:00\nSalut Camil"))
    }

    // MARK: - Demande

    @Test("Demande : schéma JSON ajouté à la consigne sans espaces, ordre gardé ; pas de plafond qui couperait la réponse")
    func requestShape() {
        let plain = LLMRequest(system: "Consigne.", prompt: "Texte")
        #expect(AppleFoundationClient.instructions(for: plain) == "Consigne.")

        let request = LLMRequest(system: "Consigne.", prompt: "Texte", jsonSchema: ReviewPrompt.jsonSchema)
        let instructions = AppleFoundationClient.instructions(for: request)
        #expect(instructions.hasPrefix("Consigne.\n\nAnswer with a single JSON object"))
        #expect(instructions.contains(#"{"type":"object","properties":{"items":{"type":"array","items":{"type":"object","properties":{"segment":"#))
        #expect(instructions.contains(#""description":"Number of the turn, e.g. 12 for [12].""#))
        #expect(!instructions.contains("\n  "))

        #expect(AppleFoundationClient.minifiedJSON(#"{ "a b" : [ 1, "c\" d" ] }"#) == #"{"a b":[1,"c\" d"]}"#)
        #expect(AppleFoundationClient.maximumResponseTokens(16_000, contextSize: 4096) == nil)
        #expect(AppleFoundationClient.maximumResponseTokens(1_000, contextSize: 4096) == 1_000)
        #expect(AppleFoundationClient.maximumResponseTokens(0, contextSize: 4096) == nil)
    }

    // MARK: - Erreurs

    @Test("Erreurs de macOS 27 : fenêtre dépassée → coupée, garde-fous → refus, langue → modèle indisponible")
    @available(macOS 27, *)
    func languageModelErrors() throws {
        func mapped(_ error: LanguageModelError) -> LLMError? {
            AppleFoundationClient.llmError(from: error) as? LLMError
        }
        #expect(mapped(.contextSizeExceeded(.init(contextSize: 4096, tokenCount: 5000, debugDescription: "trop long"))) == .truncated)
        #expect(mapped(.guardrailViolation(.init(debugDescription: "garde-fou"))) == .refused)
        #expect(mapped(.refusal(.init(explanation: "non", debugDescription: "refus"))) == .refused)
        #expect(mapped(.timeout(.init(debugDescription: "lent"))) == .unavailable(.appleIntelligence))
        #expect(mapped(.rateLimited(.init(resetDate: nil, debugDescription: "vite"))) == .rateLimited(retryAfter: nil))
        guard case .rateLimited(let retryAfter)? = mapped(.rateLimited(.init(resetDate: .now.addingTimeInterval(30), debugDescription: ""))) else {
            Issue.record("Pas traduit en .rateLimited")
            return
        }
        #expect((25...30).contains(try #require(retryAfter)))

        guard case .modelUnavailable(let message)? = mapped(.unsupportedLanguageOrLocale(.init(languageCode: .init("tlh"), debugDescription: ""))) else {
            Issue.record("Langue non prise en charge : pas traduit en .modelUnavailable")
            return
        }
        #expect(message.contains("langue"))
        guard case .modelUnavailable? = mapped(.unsupportedCapability(.init(capability: .vision, debugDescription: ""))) else {
            Issue.record("Capacité non prise en charge : pas traduit en .modelUnavailable")
            return
        }

        let session = AppleFoundationClient.llmError(from: LanguageModelSession.Error.concurrentRequests) as? LLMError
        #expect(session == .unavailable(.appleIntelligence))
        let assets = AppleFoundationClient.llmError(from: SystemLanguageModel.Error.assetsUnavailable(.init(debugDescription: ""))) as? LLMError
        #expect(assets == LLMReadiness.modelNotReady.error)
    }

    @Test("Erreurs de macOS 26 : mêmes traductions")
    func generationErrors() {
        typealias GenerationError = LanguageModelSession.GenerationError
        let context = GenerationError.Context(debugDescription: "test")
        func mapped(_ error: GenerationError) -> LLMError? {
            AppleFoundationClient.llmError(from: error) as? LLMError
        }
        #expect(mapped(.exceededContextWindowSize(context)) == .truncated)
        #expect(mapped(.guardrailViolation(context)) == .refused)
        #expect(mapped(.refusal(.init(transcriptEntries: []), context)) == .refused)
        #expect(mapped(.assetsUnavailable(context)) == LLMReadiness.modelNotReady.error)
        #expect(mapped(.rateLimited(context)) == .rateLimited(retryAfter: nil))
        #expect(mapped(.concurrentRequests(context)) == .unavailable(.appleIntelligence))
        if case .invalidResponse? = mapped(.decodingFailure(context)) {} else { Issue.record("decodingFailure : pas .invalidResponse") }
        if case .modelUnavailable? = mapped(.unsupportedLanguageOrLocale(context)) {} else { Issue.record("Langue : pas .modelUnavailable") }
    }

    @Test("Annulation et erreurs déjà traduites passent telles quelles ; une erreur inconnue dit qu'Apple n'a pas pu répondre")
    func passThroughErrors() {
        #expect(AppleFoundationClient.llmError(from: CancellationError()) is CancellationError)
        #expect(AppleFoundationClient.llmError(from: LLMError.truncated) as? LLMError == .truncated)
        let unknown = AppleFoundationClient.llmError(from: URLError(.badURL)) as? LLMError
        guard case .modelUnavailable(let message)? = unknown else {
            Issue.record("Erreur inconnue : pas .modelUnavailable")
            return
        }
        #expect(message.hasPrefix("Apple Intelligence n'a pas pu répondre"))
    }

    @Test("Moteurs : modèle indisponible arrête la relecture sans réessai ; fenêtre dépassée redécoupe le bloc")
    func enginesHandleAppleErrors() async throws {
        #expect(!ReviewEngine.isWorthRetrying(LLMError.modelUnavailable("x")))
        #expect(ReviewEngine.stopsReview(LLMError.modelUnavailable("x")))
        #expect(!ReviewEngine.stopsReview(LLMError.refused))
        #expect(!FormattingEngine.isWorthRetrying(LLMError.modelUnavailable("x")))

        // Deux tours : la première demande dépasse la fenêtre, le bloc est coupé en deux.
        let transcript = TestTranscripts.make([("S1", "Salut Camil"), ("S2", "Oui ça va")])
        let client = FakeLLMClient(model: Self.apple) { _, index in
            if index == 0 { throw AppleFoundationClient.llmError(from: LanguageModelSession.GenerationError.exceededContextWindowSize(.init(debugDescription: ""))) }
            return reviewJSON([])
        }
        let outcome = try await ReviewEngine(client: client).review(transcript: transcript, speakers: [], context: nil, glossary: [])
        #expect(outcome.isComplete)
        #expect(client.requests.count == 3)
    }
}

/// Compte les lectures de clé (aucune attendue pour Apple Intelligence).
nonisolated final class KeyReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}
