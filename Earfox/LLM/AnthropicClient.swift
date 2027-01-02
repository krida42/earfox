import Foundation

/// Client de l'API Messages d'Anthropic (Claude), en HTTP brut : pas de SDK Swift officiel.
/// Doc : POST https://api.anthropic.com/v1/messages, en-têtes `x-api-key`, `anthropic-version`, `content-type`.
///
/// Ce que dit la doc Anthropic (consultée en décembre 2026) :
/// - au-delà d'environ 16 000 jetons de sortie, une requête simple risque de dépasser les délais HTTP :
///   la réponse est donc toujours lue en flux (SSE), qui envoie aussi des `ping` pendant la réflexion ;
/// - Claude Opus 5.5, Opus 5.6 et Sonnet 5.6 réfléchissent toujours : ni `thinking` ni budget ne sont envoyés
///   (refusés), pas plus que `temperature`, `top_p` ou `top_k` (refusés avec la version d'API 2026-10-21) ;
/// - sortie structurée par `output_config.format` (`json_schema`) ; le JSON arrive dans le bloc `text` ;
/// - `stop_reason` "refusal" (refus, réponse 200) et "max_tokens" (réponse coupée) sont à traiter ;
/// - un manque de crédit répond 402 (`billing_error`) ou 400 « credit balance is too low » ; 529 = surcharge.
nonisolated struct AnthropicClient: LLMClient {
    static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    static let apiVersion = "2026-10-21"

    let model: LLMModel
    private let apiKey: String
    private let session: URLSession
    private let endpoint: URL
    private let retryPolicy: LLMRetryPolicy

    /// - Parameters:
    ///   - endpoint: l'API d'Anthropic ; un faux serveur dans les tests.
    ///   - retryPolicy: attentes entre deux essais ; raccourcies dans les tests.
    init(
        model: LLMModel,
        apiKey: String,
        session: URLSession = LLMHTTP.session,
        endpoint: URL = AnthropicClient.endpoint,
        retryPolicy: LLMRetryPolicy = .standard
    ) {
        self.model = model
        self.apiKey = apiKey
        self.session = session
        self.endpoint = endpoint
        self.retryPolicy = retryPolicy
    }

    func complete(_ request: LLMRequest) async throws -> LLMResponse {
        try await run(request)
    }

    /// Hors du thread principal : la lecture du flux découpe et décode des milliers de lignes.
    @concurrent
    private func run(_ request: LLMRequest) async throws -> LLMResponse {
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LLMError.missingAPIKey(.anthropic)
        }
        let urlRequest = try makeURLRequest(request)
        return try await LLMHTTP.withRetries(policy: retryPolicy, provider: .anthropic) {
            try await send(urlRequest)
        }
    }

    // MARK: - Requête

    func makeURLRequest(_ request: LLMRequest) throws -> URLRequest {
        var urlRequest = URLRequest(url: endpoint)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        urlRequest.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        urlRequest.setValue("application/json", forHTTPHeaderField: "content-type")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "accept")
        urlRequest.timeoutInterval = LLMHTTP.timeout
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: Self.body(for: request, modelID: model.modelID))
        return urlRequest
    }

    /// Corps de la demande : modèle, plafond de jetons, consigne système, un message, flux,
    /// et le schéma JSON s'il y en a un. Rien d'autre (ni réflexion, ni échantillonnage).
    static func body(for request: LLMRequest, modelID: String) throws -> [String: Any] {
        var body: [String: Any] = [
            "model": modelID,
            "max_tokens": request.maxOutputTokens,
            "messages": [["role": "user", "content": request.prompt]],
            "stream": true,
        ]
        if !request.system.isEmpty {
            body["system"] = request.system
        }
        if let schema = request.jsonSchema {
            body["output_config"] = [
                "format": ["type": "json_schema", "schema": try LLMHTTP.schemaObject(schema)],
            ]
        }
        return body
    }

    // MARK: - Réponse

    private func send(_ request: URLRequest) async throws -> LLMResponse {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LLMError.invalidResponse(String(localized: "pas de réponse HTTP"))
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = try await LLMHTTP.collect(bytes)
            throw LLMHTTP.failure(
                provider: .anthropic, status: http.statusCode, body: body,
                retryAfter: LLMHTTP.retryAfter(http), apiKey: apiKey
            )
        }
        var parser = AnthropicStreamParser(apiKey: apiKey)
        var splitter = SSELineSplitter()
        for try await byte in bytes {
            guard let line = splitter.append(byte) else { continue }
            try parser.consume(line)
            if parser.isFinished { break }
        }
        if !parser.isFinished, let line = splitter.finish() {
            try parser.consume(line)
        }
        // Flux arrêté avant `message_stop` : connexion coupée, la demande est relancée.
        guard parser.isFinished else {
            throw LLMAttemptFailure(error: LLMHTTP.connectionLost(.anthropic), isRetryable: true)
        }
        return try parser.finish()
    }
}

/// Découpe un flux d'octets en lignes SSE : seulement sur LF (0x0A), en retirant un CR final.
/// `AsyncBytes.lines` coupe aussi sur U+2028, U+2029 et U+0085, ce que la norme SSE ne fait pas :
/// un de ces caractères dans le texte du modèle casserait la ligne JSON.
nonisolated struct SSELineSplitter {
    private var buffer: [UInt8] = []

    /// Ajoute un octet ; renvoie la ligne terminée par cet octet s'il vaut LF.
    mutating func append(_ byte: UInt8) -> String? {
        guard byte == 0x0A else {
            buffer.append(byte)
            return nil
        }
        return takeLine()
    }

    /// La dernière ligne, si le flux ne finit pas par LF.
    mutating func finish() -> String? {
        buffer.isEmpty ? nil : takeLine()
    }

    private mutating func takeLine() -> String {
        if buffer.last == 0x0D { buffer.removeLast() }
        let line = String(decoding: buffer, as: UTF8.self)
        buffer.removeAll(keepingCapacity: true)
        return line
    }
}

/// Lit le flux SSE de l'API Messages, une ligne à la fois. Chaque événement tient sur une ligne `data:`
/// qui porte son `type` : les lignes `event:`, les commentaires et les lignes vides sont ignorés.
/// Seuls les blocs `text` sont gardés ; la réflexion (`thinking`, `redacted_thinking`) est ignorée.
nonisolated struct AnthropicStreamParser {
    private let apiKey: String
    /// Texte des blocs `text`, par position dans la réponse.
    private var texts: [Int: String] = [:]
    private var stopReason: String?
    private var inputTokens: Int?
    private var outputTokens: Int?
    /// Vrai après `message_stop` : la réponse est complète.
    private(set) var isFinished = false

    init(apiKey: String) {
        self.apiKey = apiKey
    }

    mutating func consume(_ line: String) throws {
        guard line.hasPrefix("data:") else { return }
        var payload = line.dropFirst("data:".count)
        if payload.first == " " { payload = payload.dropFirst() }
        let data = Data(payload.utf8)
        guard let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = event["type"] as? String
        else {
            throw LLMError.invalidResponse(String(localized: "événement du flux illisible"))
        }

        switch type {
        case "message_start":
            let message = event["message"] as? [String: Any]
            readUsage(message?["usage"] as? [String: Any])
        case "content_block_start":
            guard let index = event["index"] as? Int,
                  let block = event["content_block"] as? [String: Any],
                  block["type"] as? String == "text"
            else { return }
            texts[index] = block["text"] as? String ?? ""
        case "content_block_delta":
            guard let index = event["index"] as? Int,
                  let delta = event["delta"] as? [String: Any],
                  delta["type"] as? String == "text_delta",
                  let text = delta["text"] as? String,
                  texts[index] != nil
            else { return }
            texts[index, default: ""] += text
        case "message_delta":
            if let delta = event["delta"] as? [String: Any], let reason = delta["stop_reason"] as? String {
                stopReason = reason
            }
            readUsage(event["usage"] as? [String: Any])
        case "message_stop":
            isFinished = true
        case "error":
            // Erreur au milieu du flux (surcharge…) : même corps qu'une erreur HTTP, statut déduit du type.
            let error = event["error"] as? [String: Any]
            throw LLMHTTP.failure(
                provider: .anthropic, status: Self.status(forErrorType: error?["type"] as? String),
                body: data, retryAfter: nil, apiKey: apiKey
            )
        default:
            // ping, content_block_stop, et les types à venir.
            break
        }
    }

    /// La réponse finale, une fois le flux terminé.
    func finish() throws -> LLMResponse {
        guard isFinished else {
            throw LLMError.invalidResponse(String(localized: "réponse interrompue avant la fin"))
        }
        switch stopReason {
        case "end_turn", "stop_sequence":
            break
        case "refusal":
            throw LLMError.refused
        case "max_tokens", "model_context_window_exceeded":
            throw LLMError.truncated
        case let reason?:
            // tool_use, pause_turn… : rien de tout ça n'est demandé, la réponse n'est pas finie.
            let error = LLMError.invalidResponse(String(localized: "fin de réponse inattendue (\(reason))"))
            // Claude 5.6 : réponse non conforme au schéma, à jeter ; la même demande peut réussir ensuite.
            if reason == "schema_enforcement_failed" { throw LLMAttemptFailure(error: error, isRetryable: true) }
            throw error
        case nil:
            throw LLMError.invalidResponse(String(localized: "fin de réponse inattendue"))
        }
        let text = texts.sorted { $0.key < $1.key }.map(\.value).joined()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LLMError.invalidResponse(String(localized: "réponse vide"))
        }
        return LLMResponse(text: text, inputTokens: inputTokens, outputTokens: outputTokens)
    }

    /// Jetons d'entrée : ceux du message plus ceux lus ou écrits dans le cache.
    /// Jetons de sortie : le dernier compte reçu (cumulé, réflexion comprise).
    private mutating func readUsage(_ usage: [String: Any]?) {
        guard let usage else { return }
        if let input = usage["input_tokens"] as? Int {
            let cached = (usage["cache_creation_input_tokens"] as? Int ?? 0) + (usage["cache_read_input_tokens"] as? Int ?? 0)
            inputTokens = input + cached
        }
        if let output = usage["output_tokens"] as? Int {
            outputTokens = output
        }
    }

    /// Statut HTTP équivalent à une erreur reçue dans le flux.
    static func status(forErrorType type: String?) -> Int {
        switch type {
        case "invalid_request_error": 400
        case "authentication_error": 401
        case "billing_error": 402
        case "permission_error": 403
        case "not_found_error": 404
        case "request_too_large": 413
        case "rate_limit_error": 429
        case "timeout_error": 504
        case "overloaded_error": 529
        default: 500
        }
    }
}
