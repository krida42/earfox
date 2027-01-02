import Foundation

/// Client des API au format Chat Completions d'OpenAI : OpenAI, DeepSeek et les serveurs locaux « compatibles OpenAI ».
/// Doc : POST <base>/chat/completions, en-tête `Authorization: Bearer`.
///
/// Chat Completions plutôt que Responses : OpenAI documente les deux (ses modèles GPT y sont servis,
/// avec la sortie structurée), et c'est le seul format commun à OpenAI, DeepSeek et aux serveurs
/// « compatibles OpenAI ».
///
/// Ce que disent les docs (consultées en décembre 2026) :
/// - OpenAI : `max_completion_tokens` (réflexion comprise ; `max_tokens` est déprécié et refusé par les
///   modèles qui raisonnent), sortie structurée par `response_format` `json_schema` avec `strict: true`,
///   refus dans `message.refusal`, réponse coupée si `finish_reason` vaut "length" ;
///   429 avec le code `insufficient_quota` = plus de crédit.
/// - DeepSeek : modèles `deepseek-v4-pro` et `deepseek-flash` (`deepseek-chat` est arrêté depuis le
///   24 juillet 2026), `max_tokens`, mode JSON seulement (`json_object`, pas de schéma) : le mot « json »
///   doit apparaître dans la consigne et le schéma y est recopié ; un JSON raté revient en espaces
///   (réessayé une fois). 402 = solde épuisé, 503 = serveur surchargé.
///   La réflexion est active par défaut et reste active (la relecture demande du jugement, et DeepSeek
///   coûte peu) ; la référence de l'API fait passer le `max_tokens` par défaut de 8K à 64K quand elle
///   l'est, signe que la réflexion entre dans ce plafond : il vaut donc au moins `deepSeekMinimumMaxTokens`.
/// - Serveur local (`LocalServer`) : ni clé ni en-tête `Authorization`, `max_tokens`, et le schéma au format d'OpenAI ;
///   un serveur qui l'ignore s'en remet à la consigne, qui décrit déjà le JSON attendu.
/// Aucun paramètre d'échantillonnage n'est envoyé aux services en ligne (les modèles qui raisonnent les refusent ou
/// les ignorent) ; un serveur local reçoit `temperature: 0`, pour une relecture stable, et la demande de ne pas réfléchir.
nonisolated struct OpenAICompatibleClient: LLMClient {
    /// Fournisseur au format OpenAI.
    nonisolated enum Flavor: Sendable {
        case openAI
        case deepSeek
        case localServer

        var provider: APIProvider {
            switch self {
            case .openAI: .openAI
            case .deepSeek: .deepSeek
            case .localServer: .localServer
            }
        }

        var endpoint: URL {
            switch self {
            case .openAI: URL(string: "https://api.openai.com/v1/chat/completions")!
            case .deepSeek: URL(string: "https://api.deepseek.com/chat/completions")!
            case .localServer: URL(string: LocalServer.defaultAddress + "/chat/completions")!
            }
        }

        /// Nom du plafond de jetons de sortie.
        var maxTokensField: String {
            switch self {
            case .openAI: "max_completion_tokens"
            case .deepSeek, .localServer: "max_tokens"
            }
        }

        /// Vrai si l'API impose un schéma JSON à la réponse ; sinon mode JSON et schéma dans la consigne.
        var supportsJSONSchema: Bool {
            switch self {
            case .openAI, .localServer: true
            case .deepSeek: false
            }
        }
    }

    let model: LLMModel
    let flavor: Flavor
    private let apiKey: String
    private let session: URLSession
    private let endpoint: URL
    private let retryPolicy: LLMRetryPolicy
    /// Le serveur local, pour `flavor == .localServer`.
    private let server: LocalServer?

    /// - Parameters:
    ///   - endpoint: celui du fournisseur par défaut ; un faux serveur dans les tests.
    ///   - retryPolicy: attentes entre deux essais ; raccourcies dans les tests.
    init(
        model: LLMModel,
        flavor: Flavor,
        apiKey: String,
        session: URLSession = LLMHTTP.session,
        endpoint: URL? = nil,
        retryPolicy: LLMRetryPolicy = .standard
    ) {
        self.model = model
        self.flavor = flavor
        self.apiKey = apiKey
        self.session = session
        self.endpoint = endpoint ?? flavor.endpoint
        self.retryPolicy = retryPolicy
        server = nil
    }

    /// Client d'un serveur local, sans clé.
    init(model: LLMModel, server: LocalServer, session: URLSession = LocalServer.session, retryPolicy: LLMRetryPolicy = .standard) {
        self.model = model
        flavor = .localServer
        apiKey = ""
        self.session = session
        endpoint = server.chatCompletionsURL
        self.retryPolicy = retryPolicy
        self.server = server
    }

    func complete(_ request: LLMRequest) async throws -> LLMResponse {
        try await run(request)
    }

    @concurrent
    private func run(_ request: LLMRequest) async throws -> LLMResponse {
        guard !flavor.provider.requiresKey || !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LLMError.missingAPIKey(flavor.provider)
        }
        let modelName = try await server?.resolvedModelName(session: session)
        let urlRequest = try makeURLRequest(request, modelID: modelName)
        // DeepSeek remplace un JSON raté par des espaces : une réponse vide mérite un nouvel essai.
        var blankRetries = flavor == .deepSeek ? 1 : 0
        while true {
            do {
                return try await LLMHTTP.withRetries(policy: retryPolicy, provider: flavor.provider) {
                    try await send(urlRequest)
                }
            } catch let error as LLMError where error == Self.blankResponse && blankRetries > 0 {
                blankRetries -= 1
            }
        }
    }

    static let blankResponse = LLMError.invalidResponse(String(localized: "réponse vide"))

    /// Plafond minimal chez DeepSeek, réflexion comprise (voir l'en-tête).
    static let deepSeekMinimumMaxTokens = 32_000

    // MARK: - Requête

    /// `modelID` : nom du modèle du serveur local ; celui du catalogue sinon.
    func makeURLRequest(_ request: LLMRequest, modelID: String? = nil) throws -> URLRequest {
        var urlRequest = URLRequest(url: endpoint)
        urlRequest.httpMethod = "POST"
        if !apiKey.isEmpty {
            urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        // Réponse d'un bloc : rien n'arrive tant que le modèle réfléchit.
        urlRequest.timeoutInterval = LLMHTTP.timeout
        urlRequest.httpBody = try JSONSerialization.data(
            withJSONObject: Self.body(for: request, modelID: modelID ?? model.modelID, flavor: flavor)
        )
        return urlRequest
    }

    static func body(for request: LLMRequest, modelID: String, flavor: Flavor) throws -> [String: Any] {
        var system = request.system
        var responseFormat: [String: Any]?
        if let schema = request.jsonSchema {
            let schemaObject = try LLMHTTP.schemaObject(schema)
            if flavor.supportsJSONSchema {
                responseFormat = [
                    "type": "json_schema",
                    "json_schema": [
                        "name": schemaName(request.schemaName),
                        "strict": true,
                        "schema": schemaObject,
                    ] as [String: Any],
                ]
            } else {
                responseFormat = ["type": "json_object"]
                system = jsonInstruction(system: system, schema: schema)
            }
        }

        var messages: [[String: Any]] = []
        if !system.isEmpty {
            messages.append(["role": "system", "content": system])
        }
        messages.append(["role": "user", "content": request.prompt])

        let maxTokens = switch flavor {
        case .openAI, .localServer: request.maxOutputTokens
        case .deepSeek: max(request.maxOutputTokens, deepSeekMinimumMaxTokens)
        }
        var body: [String: Any] = [
            "model": modelID,
            "messages": messages,
            flavor.maxTokensField: maxTokens,
        ]
        if let responseFormat {
            body["response_format"] = responseFormat
        }
        if flavor == .localServer {
            body["temperature"] = 0
            // Réflexion coupée : active par défaut avec certains modèles (Gemma 4, Qwen…), elle épuise le plafond de
            // la réponse avant le premier mot utile. Le premier champ vaut pour llama-server et MLX, le second pour
            // Ollama ; chacun ignore celui qu'il ne connaît pas.
            body["chat_template_kwargs"] = ["enable_thinking": false]
            body["reasoning_effort"] = "none"
        }
        return body
    }

    /// Mode JSON sans schéma (DeepSeek) : la consigne doit parler de JSON et montrer la forme attendue.
    /// Texte destiné au modèle, pas à l'interface : non traduit.
    static func jsonInstruction(system: String, schema: String) -> String {
        let instruction = """
        Format de la réponse : un seul objet json valide, sans texte autour ni bloc de code, \
        qui respecte exactement ce schéma JSON :
        \(schema)
        """
        return system.isEmpty ? instruction : system + "\n\n" + instruction
    }

    /// Nom du schéma accepté par OpenAI : lettres, chiffres, « _ » et « - », 64 caractères au plus.
    static func schemaName(_ name: String) -> String {
        let allowed = name.unicodeScalars.filter {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "_" || $0 == "-"
        }
        let cleaned = String(String.UnicodeScalarView(allowed).prefix(64))
        return cleaned.isEmpty ? "response" : cleaned
    }

    // MARK: - Réponse

    private func send(_ request: URLRequest) async throws -> LLMResponse {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where server != nil && !Task.isCancelled {
            throw server?.networkFailure(error) ?? error
        }
        guard let http = response as? HTTPURLResponse else {
            throw LLMError.invalidResponse(String(localized: "pas de réponse HTTP"))
        }
        guard (200..<300).contains(http.statusCode) else {
            throw LLMHTTP.failure(
                provider: flavor.provider, status: http.statusCode, body: data,
                retryAfter: LLMHTTP.retryAfter(http), apiKey: apiKey
            )
        }
        return try Self.parse(data, provider: flavor.provider)
    }

    /// Réponse : `{"choices": [{"message": {"content", "refusal", "reasoning_content"}, "finish_reason"}],
    /// "usage": {"prompt_tokens", "completion_tokens"}}`. La réflexion (`reasoning_content`) est ignorée.
    static func parse(_ data: Data, provider: APIProvider) throws -> LLMResponse {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]],
              let choice = choices.first
        else {
            throw LLMError.invalidResponse(String(localized: "pas de réponse dans le JSON reçu"))
        }
        let message = choice["message"] as? [String: Any]
        if let refusal = message?["refusal"] as? String, !refusal.isEmpty {
            throw LLMError.refused
        }
        switch choice["finish_reason"] as? String {
        case "length":
            throw LLMError.truncated
        case "content_filter":
            throw LLMError.refused
        case "insufficient_system_resource":
            // DeepSeek : serveur à court de ressources, la réponse est interrompue.
            throw LLMAttemptFailure(error: .unavailable(provider), isRetryable: true)
        case "aborted":
            throw LLMError.invalidResponse(String(localized: "réponse interrompue avant la fin"))
        default:
            break
        }
        guard let text = message?["content"] as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw blankResponse
        }
        let usage = object["usage"] as? [String: Any]
        return LLMResponse(
            text: text,
            inputTokens: usage?["prompt_tokens"] as? Int,
            outputTokens: usage?["completion_tokens"] as? Int
        )
    }
}
