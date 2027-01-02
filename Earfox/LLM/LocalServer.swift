import Foundation

/// Serveur local au format OpenAI (llama-server, LM Studio, Ollama, MLX…) : l'utilisateur le lance lui-même sur son
/// Mac avec le modèle de son choix, et Earfox lui parle par Chat Completions, sans clé.
///
/// Seule une adresse de ce Mac est acceptée (`localhost`, `127.0.0.1`, `::1`), sans redirection ni proxy : Earfox
/// n'envoie le texte nulle part ailleurs, même après une faute de frappe. Ce que le serveur en fait ensuite dépend de
/// lui (Ollama, par exemple, peut relayer à un modèle en ligne).
nonisolated struct LocalServer: Equatable, Sendable {
    /// Racine de l'API, « /v1 » compris.
    var baseURL: URL
    /// Nom du modèle envoyé au serveur ; nil pour prendre le seul qu'il annonce.
    var modelName: String?

    /// Adresse de llama-server par défaut.
    static let defaultAddress = "http://127.0.0.1:8080/v1"
    static let addressKey = "localServer.address"
    static let modelNameKey = "localServer.modelName"

    /// Mots de transcription par demande. Mesuré avec Gemma 4 12B sur des dialogues inventés : des blocs de 500 mots
    /// trouvent plus d'erreurs que de plus grands, et tiennent dans une fenêtre de 8 192 jetons.
    static let wordsPerRequest = 500
    /// Plafond de la réponse. Un petit modèle peut se répéter sans fin : la réponse est coupée et le bloc redécoupé
    /// au lieu de tourner jusqu'au délai. Un bloc de 500 mots ponctué en demande ~1 200.
    static let maxOutputTokens = 3_000

    /// Session des demandes au serveur local : ni proxy, ni redirection, qui enverraient le texte hors du Mac.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = LLMHTTP.timeout
        configuration.timeoutIntervalForResource = LLMHTTP.resourceTimeout
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration, delegate: RedirectRefuser(), delegateQueue: nil)
    }()

    private final class RedirectRefuser: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    /// Le serveur des réglages ; nil si l'adresse n'est pas celle d'un serveur sur ce Mac.
    init?(address: String, modelName: String = "") {
        var address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if address.isEmpty { address = Self.defaultAddress }
        if !address.contains("://") { address = "http://" + address }
        guard var components = URLComponents(string: address),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host?.lowercased(), Self.isLoopback(host),
              components.user == nil, components.password == nil
        else { return nil }
        components.query = nil
        components.fragment = nil
        // Adresse collée depuis une doc : racine du serveur, ou route complète.
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        for route in ["/chat/completions", "/models"] where path.hasSuffix(route) { path.removeLast(route.count) }
        components.path = path.isEmpty ? "/v1" : path
        guard let url = components.url else { return nil }
        baseURL = url
        let name = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.modelName = name.isEmpty ? nil : name
    }

    static func current(in defaults: UserDefaults = .standard) -> LocalServer? {
        LocalServer(
            address: defaults.string(forKey: addressKey) ?? "",
            modelName: defaults.string(forKey: modelNameKey) ?? ""
        )
    }

    private static func isLoopback(_ host: String) -> Bool {
        ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
    }

    var chatCompletionsURL: URL { baseURL.appending(path: "chat/completions") }
    var modelsURL: URL { baseURL.appending(path: "models") }

    /// « 127.0.0.1:8080 », pour les messages.
    var displayAddress: String {
        let name = baseURL.host() ?? ""
        let host = name.contains(":") ? "[\(name)]" : name
        return baseURL.port.map { "\(host):\($0)" } ?? host
    }

    // MARK: - Modèles annoncés

    /// Modèles annoncés par le serveur (`GET /v1/models`), dans son ordre. Sert aussi à tester la connexion.
    @concurrent
    func models(session: URLSession = LocalServer.session) async throws -> [String] {
        var request = URLRequest(url: modelsURL)
        request.timeoutInterval = 5
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            if Task.isCancelled { throw CancellationError() }
            // Une liste qui n'arrive pas n'a rien à voir avec le poids du modèle.
            throw networkFailure(error.code == .timedOut ? URLError(.cannotConnectToHost) : error).error
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw LLMHTTP.failure(provider: .localServer, status: status, body: data, retryAfter: nil, apiKey: "").error
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = object["data"] as? [[String: Any]]
        else {
            throw LLMError.invalidResponse(String(localized: "pas de liste de modèles"))
        }
        return entries.compactMap { $0["id"] as? String }
    }

    /// Le modèle à demander : celui des réglages, sinon le seul annoncé. Certains serveurs (LM Studio, MLX) annoncent
    /// aussi les modèles téléchargés : en prendre un au hasard pourrait en charger un autre.
    func resolvedModelName(session: URLSession) async throws -> String {
        if let modelName { return modelName }
        let models = try await models(session: session)
        guard let first = models.first else {
            throw LLMError.modelUnavailable(String(localized: "Le serveur local n'a aucun modèle. Charge un modèle, puis réessaie."))
        }
        guard models.count == 1 else {
            throw LLMError.modelUnavailable(String(localized: "Le serveur local propose plusieurs modèles. Indique lequel utiliser dans Réglages › Relecture."))
        }
        return first
    }

    // MARK: - Erreurs

    /// Serveur éteint ou trop lent : rien à voir avec la connexion Internet, et réessayer tout de suite n'y change rien
    /// (`.modelUnavailable`, que la mise en forme ne réessaie pas non plus).
    func networkFailure(_ error: URLError) -> LLMAttemptFailure {
        let message = switch error.code {
        case .timedOut:
            String(localized: "Le serveur local n'a pas répondu à temps. Essaie un modèle plus léger.")
        case .networkConnectionLost:
            String(localized: "Le serveur local s'est arrêté pendant la réponse. Relance-le, puis réessaie.")
        default:
            String(localized: "Aucun serveur local ne répond sur \(displayAddress). Lance-le, puis réessaie.")
        }
        return LLMAttemptFailure(error: .modelUnavailable(message), isRetryable: false)
    }
}
