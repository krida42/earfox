import Foundation

// Outils partagés par les clients LLM : session, réessais, lecture des erreurs HTTP et réseau, masquage de la clé.

/// Quand et combien de temps réessayer une demande refusée pour une raison passagère
/// (429 hors crédit, 5xx, 529, coupure réseau).
nonisolated struct LLMRetryPolicy: Sendable {
    /// Nombre de réessais après le premier essai.
    var maxRetries = 2
    /// Attente avant le premier réessai quand le service ne dit rien ; doublée ensuite.
    var baseDelay: TimeInterval = 2
    /// Attente maximale. Un service qui demande d'attendre plus longtemps (retry-after) n'est pas relancé :
    /// l'erreur remonte tout de suite, avec l'attente demandée.
    var maxDelay: TimeInterval = 20

    static let standard = LLMRetryPolicy()

    /// Attente avant le réessai numéro `retry` (0 pour le premier) ; nil s'il ne faut pas réessayer.
    func delay(retry: Int, retryAfter: TimeInterval?) -> TimeInterval? {
        if let retryAfter, retryAfter.isFinite, retryAfter >= 0 {
            return retryAfter <= maxDelay ? retryAfter : nil
        }
        return min(baseDelay * pow(2, Double(retry)), maxDelay)
    }
}

/// Échec d'un essai : l'erreur à montrer, et si un nouvel essai a des chances de passer.
nonisolated struct LLMAttemptFailure: Error {
    var error: LLMError
    var isRetryable: Bool
    var retryAfter: TimeInterval?
}

nonisolated enum LLMHTTP {
    /// Délai d'inactivité : un modèle qui réfléchit peut rester longtemps sans rien envoyer.
    static let timeout: TimeInterval = 10 * 60
    /// Durée totale d'un essai, réponse comprise.
    static let resourceTimeout: TimeInterval = 15 * 60

    /// Session des clients LLM : 10 min d'inactivité et 15 min en tout par essai, sans cache sur le disque.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = resourceTimeout
        return URLSession(configuration: configuration)
    }()

    /// Lance `attempt`, puis le relance (2 fois au plus) tant qu'il échoue pour une raison passagère :
    /// service surchargé, trop de demandes, connexion perdue. Toute erreur réseau finale devient `.network`.
    /// Respecte l'annulation : avant chaque essai et pendant l'attente.
    static func withRetries<T>(
        policy: LLMRetryPolicy,
        provider: APIProvider,
        _ attempt: () async throws -> T
    ) async throws -> T {
        var retries = 0
        while true {
            try Task.checkCancellation()
            let failure: LLMAttemptFailure
            do {
                return try await attempt()
            } catch let error as LLMAttemptFailure {
                failure = error
            } catch let error as URLError {
                if Task.isCancelled { throw CancellationError() }
                failure = networkFailure(error, provider: provider)
            }
            guard failure.isRetryable, retries < policy.maxRetries,
                  let delay = policy.delay(retry: retries, retryAfter: failure.retryAfter)
            else { throw failure.error }
            retries += 1
            try await Task.sleep(for: .seconds(delay))
        }
    }

    // MARK: - Erreurs réseau

    /// Coupure, serveur introuvable ou injoignable : réessayé. Délai dépassé : pas de réessai, l'attente
    /// a déjà été longue.
    static func networkFailure(_ error: URLError, provider: APIProvider) -> LLMAttemptFailure {
        let name = provider.displayName
        switch error.code {
        case .networkConnectionLost, .cannotConnectToHost:
            return LLMAttemptFailure(error: connectionLost(provider), isRetryable: true)
        case .cannotFindHost, .dnsLookupFailed:
            return LLMAttemptFailure(
                error: .network(String(localized: "Impossible de trouver le serveur de \(name). Vérifie ta connexion Internet.")),
                isRetryable: true
            )
        case .notConnectedToInternet:
            return LLMAttemptFailure(
                error: .network(String(localized: "Pas de connexion Internet. Vérifie ta connexion et réessaie.")),
                isRetryable: true
            )
        case .timedOut:
            return LLMAttemptFailure(
                error: .network(String(localized: "\(name) n'a pas répondu à temps. Réessaie plus tard.")),
                isRetryable: false
            )
        default:
            return LLMAttemptFailure(
                error: .network(String(localized: "Problème de connexion avec \(name) : \(error.localizedDescription)")),
                isRetryable: false
            )
        }
    }

    /// Connexion coupée en cours de route (y compris un flux arrêté avant la fin).
    static func connectionLost(_ provider: APIProvider) -> LLMError {
        .network(String(localized: "Connexion perdue avec \(provider.displayName). Vérifie ta connexion Internet et réessaie."))
    }

    // MARK: - Erreurs HTTP

    /// Corps d'erreur des API : `{"error": {"message", "type", "code", "details": {"error_code"}}}`
    /// (Anthropic, OpenAI et DeepSeek suivent tous cette forme).
    nonisolated struct ServiceError: Equatable {
        var message: String?
        var type: String?
        var code: String?
    }

    static func serviceError(from body: Data) -> ServiceError? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        if let message = object["error"] as? String {
            return ServiceError(message: message)
        }
        guard let error = object["error"] as? [String: Any] else { return nil }
        let details = error["details"] as? [String: Any]
        return ServiceError(
            message: error["message"] as? String,
            type: error["type"] as? String,
            code: (error["code"] as? String) ?? (details?["error_code"] as? String)
        )
    }

    /// Traduit une réponse HTTP en échec : clé refusée (401), plus de crédit, trop de demandes, service
    /// indisponible… Pour les autres erreurs (403 compris), le message de l'API est gardé, sans la clé.
    static func failure(
        provider: APIProvider,
        status: Int,
        body: Data,
        retryAfter: TimeInterval?,
        apiKey: String
    ) -> LLMAttemptFailure {
        let service = serviceError(from: body)
        if provider == .localServer, service?.type == "exceed_context_size_error" {
            // Bloc trop long pour la fenêtre du modèle (llama-server) : à redécouper, comme une réponse coupée.
            return LLMAttemptFailure(error: .truncated, isRetryable: false)
        }
        if status == 401, provider == .localServer {
            let message = String(localized: "Le serveur local demande une clé. Relance-le sans clé, puis réessaie.")
            return LLMAttemptFailure(error: .modelUnavailable(message), isRetryable: false)
        }
        if status == 401 {
            return LLMAttemptFailure(error: .invalidAPIKey(provider), isRetryable: false)
        }
        if isCreditProblem(service, status: status, provider: provider) {
            return LLMAttemptFailure(error: .noCredit(provider), isRetryable: false)
        }
        switch status {
        case 429:
            return LLMAttemptFailure(error: .rateLimited(retryAfter: retryAfter), isRetryable: true, retryAfter: retryAfter)
        case 500...599:
            // 529 : surcharge chez Anthropic.
            return LLMAttemptFailure(error: .unavailable(provider), isRetryable: true, retryAfter: retryAfter)
        default:
            let message = service?.message ?? fallbackMessage(body)
            return LLMAttemptFailure(error: .http(status: status, message: redact(message, apiKey: apiKey)), isRetryable: false)
        }
    }

    /// Crédit épuisé, facturation ou plafond de dépenses : inutile de réessayer.
    /// Décidé par le statut (402), le `type` ou le `code` de l'erreur ; le texte n'est lu que pour le
    /// 400 d'Anthropic « Your credit balance is too low… », qui n'a pas de code à lui. Un 429 de débit
    /// dont le message parle de facturation (« add a payment method… ») reste un 429 de débit.
    static func isCreditProblem(_ service: ServiceError?, status: Int, provider: APIProvider) -> Bool {
        if status == 402 { return true }
        guard (400..<500).contains(status), let service else { return false }
        if let type = service.type, ["billing_error", "insufficient_quota"].contains(type) { return true }
        if let code = service.code,
           ["insufficient_quota", "billing_hard_limit_reached", "enforced_spend_limit_reached", "insufficient_balance"].contains(code) {
            return true
        }
        return status == 400 && provider == .anthropic
            && service.message?.lowercased().contains("credit balance") == true
    }

    /// Début du corps quand il n'est pas en JSON ; rien pour une page HTML.
    private static func fallbackMessage(_ body: Data) -> String {
        let text = String(decoding: body.prefix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.hasPrefix("<") ? "" : text
    }

    /// Retire la clé (et tout ce qui ressemble à une clé « sk-… ») d'un message destiné à l'interface.
    static func redact(_ message: String, apiKey: String) -> String {
        var text = message
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.count >= 4 {
            text = text.replacingOccurrences(of: key, with: "•••")
        }
        return text.replacing(/sk-[A-Za-z0-9_\-\*\.]{3,}/, with: "sk-•••")
    }

    /// Attente demandée par le service : `retry-after-ms`, ou `retry-after` en secondes ou en date HTTP.
    static func retryAfter(_ response: HTTPURLResponse) -> TimeInterval? {
        if let milliseconds = response.value(forHTTPHeaderField: "retry-after-ms").flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }) {
            return max(milliseconds / 1000, 0)
        }
        guard let value = response.value(forHTTPHeaderField: "retry-after")?.trimmingCharacters(in: .whitespaces) else {
            return nil
        }
        if let seconds = Double(value) { return max(seconds, 0) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { max($0.timeIntervalSinceNow, 0) }
    }

    // MARK: - Corps

    /// Le schéma JSON de la demande, en objet à placer dans le corps.
    static func schemaObject(_ schema: String) throws -> Any {
        guard let object = try? JSONSerialization.jsonObject(with: Data(schema.utf8)),
              object is [String: Any]
        else {
            throw LLMError.invalidResponse(String(localized: "schéma JSON de la demande invalide"))
        }
        return object
    }

    /// Lit tout le corps d'une réponse en flux (corps d'erreur), 1 Mo au plus.
    static func collect(_ bytes: URLSession.AsyncBytes) async throws -> Data {
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count >= 1_000_000 { break }
        }
        return data
    }
}
