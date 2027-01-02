import Foundation
import Network
import Synchronization
import Testing
@testable import Earfox

/// Serveur local au format OpenAI : adresse limitée à ce Mac, requête sans clé, modèle trouvé tout seul, erreurs qui
/// disent quoi faire, réponse courte. Contre un faux réseau, sauf pour les redirections.
@Suite("Serveur local", .timeLimit(.minutes(1)))
struct LocalServerTests {
    static let model = LLMCatalog.model(id: LLMCatalog.localServerModelID)!
    static let request = LLMRequest(system: "Tu relis.", prompt: "Bonjour.", jsonSchema: ReviewPrompt.briefJSONSchema, schemaName: "review")
    static let answer = MockReply.json(200, OpenAIResponses.message(content: #"{"items":[]}"#))
    static let twoModels = MockReply.json(200, #"{"object":"list","data":[{"id":"gemma"},{"id":"mistral"}]}"#)

    static func client(_ mock: MockLLM, modelName: String = "gemma") -> OpenAICompatibleClient {
        OpenAICompatibleClient(model: model, server: LocalServer(address: "", modelName: modelName)!, session: mock.session)
    }

    // MARK: - Adresse

    @Test("Adresse : valeur par défaut, « /v1 » ajouté, route complète acceptée", arguments: [
        ("", "http://127.0.0.1:8080/v1"),
        ("  localhost:1234 ", "http://localhost:1234/v1"),
        ("http://localhost:1234/", "http://localhost:1234/v1"),
        ("http://127.0.0.1:8080/v1/", "http://127.0.0.1:8080/v1"),
        ("http://127.0.0.1:8080/v1/chat/completions", "http://127.0.0.1:8080/v1"),
        ("http://127.0.0.1:8080/v1/models", "http://127.0.0.1:8080/v1"),
        ("http://[::1]:8080/v1", "http://[::1]:8080/v1"),
    ])
    func addresses(typed: String, expected: String) throws {
        #expect(try #require(LocalServer(address: typed)).baseURL.absoluteString == expected)
    }

    @Test("Adresse : tout ce qui n'est pas sur ce Mac est refusé", arguments: [
        "https://api.openai.com/v1", "http://192.168.1.20:8080", "http://localhost.exemple.com", "http://127.0.0.1@exemple.com",
        "http://user:secret@localhost:8080", "file:///etc/hosts", "pas une adresse",
    ])
    func remoteAddressesRefused(typed: String) {
        #expect(LocalServer(address: typed) == nil)
    }

    @Test("Redirection vers un autre serveur : pas suivie, le texte ne lui arrive jamais ; aucun proxy")
    func redirectRefused() async throws {
        let other = try await TinyServer(response: "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        let local = try await TinyServer(
            response: "HTTP/1.1 307 Temporary Redirect\r\nLocation: http://127.0.0.1:\(other.port)/\r\nContent-Length: 0\r\n\r\n"
        )
        defer { [other, local].forEach { $0.stop() } }
        let client = OpenAICompatibleClient(model: Self.model, server: LocalServer(address: "127.0.0.1:\(local.port)", modelName: "gemma")!)
        let error = await #expect(throws: LLMError.self) { try await client.complete(Self.request) }
        #expect({ if case .http(status: 307, _)? = error { true } else { false } }())
        #expect(local.connections == 1)
        #expect(other.connections == 0)
        #expect(LocalServer.session.configuration.connectionProxyDictionary?.isEmpty == true)
    }

    // MARK: - Catalogue

    @Test("Catalogue : sans clé, hors des Clés API, petits blocs et réponse plafonnée ; le défaut ne change pas")
    func catalog() {
        #expect(!APIProvider.localServer.requiresKey)
        #expect(!APIProvider.supported.contains(.localServer))
        #expect(Self.model.maxWordsPerRequest == LocalServer.wordsPerRequest)
        #expect(Self.model.maxOutputTokens == LocalServer.maxOutputTokens)
        #expect(LLMCatalog.defaultModelID == "anthropic/claude-opus-5-5")
        let invalid = LLMCatalog.readiness(of: Self.model, hasKey: { _ in true }, localReadiness: { _ in .invalidLocalServerAddress })
        #expect(!invalid.isReady)
        #expect(invalid.message?.contains("sur ce Mac") == true)
    }

    // MARK: - Requête

    @Test("Requête : aucune clé envoyée, max_tokens, température nulle, sans réflexion, schéma")
    func requestShape() async throws {
        let mock = MockLLM([Self.answer])
        _ = try await Self.client(mock).complete(Self.request)

        let sent = try #require(mock.requests.first)
        #expect(mock.requests.count == 1)
        #expect(sent.url?.absoluteString == "http://127.0.0.1:8080/v1/chat/completions")
        #expect(sent.value(forHTTPHeaderField: "Authorization") == nil)
        let body = try mock.json(0)
        #expect(body["model"] as? String == "gemma")
        #expect(body["max_tokens"] as? Int == 16_000)
        #expect(body["temperature"] as? Int == 0)
        #expect((body["chat_template_kwargs"] as? [String: Any])?["enable_thinking"] as? Bool == false)
        #expect(body["reasoning_effort"] as? String == "none")
        #expect((body["response_format"] as? [String: Any])?["type"] as? String == "json_schema")
    }

    @Test("Modèle non précisé : le seul annoncé par le serveur ; s'il y en a plusieurs, il faut choisir")
    func modelFound() async throws {
        let several = MockLLM([Self.twoModels])
        let error = await #expect(throws: LLMError.self) { try await Self.client(several, modelName: "").complete(Self.request) }
        #expect(error?.errorDescription?.contains("plusieurs modèles") == true)
        #expect(several.requests.count == 1)

        let mock = MockLLM([.json(200, #"{"data":[{"id":"gemma"}]}"#), Self.answer])
        _ = try await Self.client(mock, modelName: " ").complete(Self.request)
        #expect(mock.requests.map { $0.url?.path() } == ["/v1/models", "/v1/chat/completions"])
        #expect(try mock.json(1)["model"] as? String == "gemma")
    }

    @Test("Aucun modèle chargé : message clair, rien n'est envoyé")
    func noModel() async {
        let mock = MockLLM([.json(200, #"{"data":[]}"#)])
        await #expect(throws: LLMError.modelUnavailable("Le serveur local n'a aucun modèle. Charge un modèle, puis réessaie.")) {
            try await Self.client(mock, modelName: "").complete(Self.request)
        }
        #expect(mock.requests.count == 1)
    }

    // MARK: - Erreurs

    @Test("Serveur éteint, arrêté ou trop lent : on parle du serveur, pas d'Internet, et un seul essai",
          arguments: [URLError.Code.cannotConnectToHost, .networkConnectionLost, .timedOut])
    func serverDown(code: URLError.Code) async throws {
        let mock = MockLLM([.failure(code)])
        let error = await #expect(throws: LLMError.self) { try await Self.client(mock).complete(Self.request) }
        let message = try #require(error?.errorDescription)
        #expect(message.contains("serveur local"))
        #expect(!message.contains("Internet"))
        #expect(mock.requests.count == 1)
    }

    @Test("Serveur qui demande une clé : ne renvoie pas vers les Clés API")
    func serverWithKey() async throws {
        let mock = MockLLM([.json(401, #"{"error":{"message":"Invalid API Key"}}"#)])
        let error = await #expect(throws: LLMError.self) { try await Self.client(mock).complete(Self.request) }
        #expect(error?.errorDescription?.contains("sans clé") == true)
    }

    @Test("Serveur éteint : la mise en forme ne réessaie pas")
    func serverDownNotRetried() {
        let error = LocalServer(address: "")!.networkFailure(URLError(.timedOut)).error
        #expect(!FormattingEngine.isWorthRetrying(error))
        #expect(!ReviewEngine.isWorthRetrying(error))
    }

    @Test("Bloc trop long pour la fenêtre du modèle : à redécouper, comme une réponse coupée")
    func contextExceeded() async {
        let mock = MockLLM([.json(400, #"{"error":{"code":400,"message":"too long","type":"exceed_context_size_error"}}"#)])
        await #expect(throws: LLMError.truncated) { try await Self.client(mock).complete(Self.request) }
    }

    @Test("Réponses coupées : la relecture s'arrête si elles le sont toujours, dès le début ou après un bloc relu", arguments: [0, 1])
    func alwaysTruncated(reviewedFirst: Int) async throws {
        let transcript = TestTranscripts.make((1...300).map { ("S1", "un deux trois quatre phrase numéro \($0)") })
        let client = FakeLLMClient(model: Self.model) { _, index in
            guard index < reviewedFirst else { throw LLMError.truncated }
            return reviewJSON([])
        }
        let outcome = try await ReviewEngine(client: client).review(transcript: transcript, speakers: [], context: nil, glossary: [])
        #expect(client.requests.count == reviewedFirst + ReviewEngine.maxTruncationsPerPiece * ReviewEngine.maxAbandonedPieces)
        #expect(outcome.reviewedChunks == reviewedFirst)
        #expect(outcome.unreviewed.last == 299)
        #expect(outcome.failure?.localizedDescription.contains("fenêtre de contexte") == true)
    }

    @Test("Réponses coupées : un seul mauvais passage au début n'arrête pas la relecture du reste")
    func oneBadPassage() async throws {
        let transcript = TestTranscripts.make((1...300).map { ("S1", $0 == 1 ? "passage infernal" : "un deux trois quatre phrase numéro \($0)") })
        // Les tours à relire sont ceux qui suivent le contexte ; le mauvais passage est le tout premier.
        let client = FakeLLMClient(model: Self.model) { request, _ in
            if request.prompt.contains("infernal") { throw LLMError.truncated }
            return reviewJSON([])
        }
        let outcome = try await ReviewEngine(client: client).review(transcript: transcript, speakers: [], context: nil, glossary: [])
        #expect(outcome.failure as? LLMError == .truncated)
        #expect(outcome.reviewedChunks > 0)
        #expect(outcome.unreviewed.first == 0)
        #expect(outcome.unreviewed.count < 75)
    }

    // MARK: - Réponse courte

    @Test("Consigne courte en réponse : mêmes règles, sans les champs qui ne sont pas demandés")
    func briefPrompt() throws {
        #expect(ReviewPrompt.Style.for(Self.model) == .brief)
        let full = ReviewPrompt.system(style: .full), brief = ReviewPrompt.system(style: .brief)
        for field in ["- \"reason\":", "- \"question\": for", "- \"alternatives\":", "- \"glossary_term\":"] {
            #expect(full.contains(field))
            #expect(!brief.contains(field))
        }
        #expect(!brief.contains("alternatives"))
        #expect(!brief.contains("Ask the user"))
        // Le niveau « question » reste expliqué, et l'exemple suit le schéma.
        #expect(brief.contains("- \"question\": the words are clearly wrong"))
        #expect(brief.contains(#"{"items":[{"segment":12,"quote":"…","replacement":"…","level":"correction"}]}"#))

        let schema = try #require(try JSONSerialization.jsonObject(with: Data(ReviewPrompt.briefJSONSchema.utf8)) as? [String: Any])
        let items = (schema["properties"] as? [String: Any])?["items"] as? [String: Any]
        #expect((items?["items"] as? [String: Any])?["required"] as? [String] == ["segment", "quote", "replacement", "level"])
    }

    @Test("Relecture : réponse plafonnée, proposition sans raison acceptée")
    func reviewWithBriefAnswer() async throws {
        let transcript = TestTranscripts.make([("S1", "On a testé Air Fox hier")])
        let client = FakeLLMClient(model: Self.model) { request, _ in
            #expect(request.maxOutputTokens == LocalServer.maxOutputTokens)
            #expect(request.jsonSchema == ReviewPrompt.briefJSONSchema)
            return #"{"items":[{"segment":1,"quote":"Air Fox","replacement":"Earfox","level":"correction"}]}"#
        }
        let outcome = try await ReviewEngine(client: client).review(transcript: transcript, speakers: [], context: nil, glossary: [])
        #expect(outcome.items.map(\.replacement) == ["Earfox"])
        #expect(outcome.items.first?.reason == "")
    }

    @Test("Prudence : une correction hors du glossaire devient une suggestion")
    func caution() {
        let item = ReviewItem(level: .correction, segmentID: UUID(), wordRange: 0..<1, original: "litre", replacement: "lettre", reason: "")
        let result = ReviewCoordinator.applyingModelCaution([item], model: Self.model, glossary: [])
        #expect(result.first?.level == .suggestion)
    }

    @Test("Menu des modèles : un seul groupe « Sur ton Mac », Apple Intelligence et serveur local")
    @MainActor
    func pickerGroups() {
        let groups = ReviewSettingsView.modelGroups
        #expect(Set(groups.map(\.title)).count == groups.count)
        #expect(groups.last?.models.map(\.provider) == [.appleIntelligence, .localServer])
        #expect(groups.flatMap(\.models) == LLMCatalog.models)
    }
}

/// Un vrai serveur HTTP sur ce Mac, qui rend toujours la même réponse et compte les connexions.
private nonisolated final class TinyServer: Sendable {
    private let listener: NWListener
    private let count = Mutex(0)

    var port: UInt16 { listener.port?.rawValue ?? 0 }
    var connections: Int { count.withLock { $0 } }

    init(response: String) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [self] connection in
            count.withLock { $0 += 1 }
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .global())
        while port == 0 { try await Task.sleep(for: .milliseconds(5)) }
    }

    func stop() { listener.cancel() }
}
