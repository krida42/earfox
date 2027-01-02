import Foundation
import Security

/// Fournisseurs de modèles : en ligne avec une clé API, ou sur le Mac sans clé (Apple Intelligence, serveur local).
nonisolated enum APIProvider: String, CaseIterable, Identifiable, Sendable {
    case elevenLabs
    case openAI
    case anthropic
    case deepSeek
    /// Le modèle d'Apple Intelligence, sur le Mac (framework FoundationModels) : ni clé, ni téléchargement.
    /// Absent de `supported` : il n'a rien à faire dans Réglages › Clés API.
    case appleIntelligence
    /// Un serveur au format OpenAI lancé par l'utilisateur sur son Mac (`LocalServer`), sans clé. Absent de `supported`.
    case localServer

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .elevenLabs: "ElevenLabs"
        case .openAI: "OpenAI"
        case .anthropic: "Anthropic"
        case .deepSeek: "DeepSeek"
        case .appleIntelligence: "Apple Intelligence"
        case .localServer: String(localized: "Serveur local")
        }
    }

    /// Faux pour un modèle qui tourne sur le Mac : il est prêt quand le système l'est, sans clé
    /// (voir `LLMCatalog.readiness`).
    var requiresKey: Bool { self != .appleIntelligence && self != .localServer }

    /// À quoi sert la clé, en une ligne.
    var usage: String {
        switch self {
        case .elevenLabs: String(localized: "Transcription avec Scribe")
        case .openAI: String(localized: "Transcription avec gpt-4o-transcribe-diarize et relecture avec GPT")
        case .anthropic: String(localized: "Relecture avec Claude")
        case .deepSeek: String(localized: "Relecture avec DeepSeek")
        case .appleIntelligence: String(localized: "Relecture et mise en forme sur ton Mac, sans clé")
        case .localServer: String(localized: "Relecture et mise en forme sur ton Mac, sans clé")
        }
    }

    /// Page où créer une clé ; pour Apple Intelligence, ses réglages dans Réglages Système ;
    /// pour un serveur local, la page de llama.cpp.
    var keyPageURL: URL {
        switch self {
        case .elevenLabs: URL(string: "https://elevenlabs.io/app/settings/api-keys")!
        case .openAI: URL(string: "https://platform.openai.com/api-keys")!
        case .anthropic: URL(string: "https://platform.claude.com/settings/keys")!
        case .deepSeek: URL(string: "https://platform.deepseek.com/api_keys")!
        case .appleIntelligence: URL(string: "x-apple.systempreferences:com.apple.Siri-Settings.extension")!
        case .localServer: URL(string: "https://github.com/ggml-org/llama.cpp")!
        }
    }

    /// Fournisseurs à clé utilisés par l'app dans cette version, dans l'ordre des Réglages › Clés API.
    static let supported: [APIProvider] = [.elevenLabs, .openAI, .anthropic, .deepSeek]
}

/// Une clé enregistrée que le Trousseau refuse de donner (accès refusé, Trousseau verrouillé…).
nonisolated enum APIKeyError: LocalizedError, Equatable {
    case unreadable(APIProvider, OSStatus)

    var errorDescription: String? {
        switch self {
        case .unreadable(let provider, errSecUserCanceled), .unreadable(let provider, errSecAuthFailed):
            String(localized: "Accès à ta clé \(provider.displayName) refusé par le Trousseau. Réessaie et choisis « Autoriser ».")
        case .unreadable(_, errSecInteractionNotAllowed):
            String(localized: "Le Trousseau est verrouillé. Déverrouille ta session, puis réessaie.")
        case .unreadable(let provider, let status):
            String(localized: "Impossible de lire ta clé \(provider.displayName) dans le Trousseau (erreur \(status)).")
        }
    }
}

/// Lecture et écriture des clés API dans le Trousseau macOS.
nonisolated enum APIKeyStore {
    private static let service = "app.earfox.api-keys"

    /// La clé, ou nil si elle est absente ou illisible (pour l'affichage dans les réglages).
    static func key(for provider: APIProvider) -> String? {
        try? readKey(for: provider)
    }

    /// Lit la clé : nil si aucune n'est enregistrée, erreur si le Trousseau refuse l'accès.
    /// Peut bloquer le temps que macOS demande l'autorisation : depuis l'interface, passer par `loadKey`.
    static func readKey(for provider: APIProvider) throws -> String? {
        var query = baseQuery(provider)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        return try keyValue(status: status, data: item as? Data, provider: provider)
    }

    /// `readKey` hors du thread principal.
    @concurrent
    static func loadKey(for provider: APIProvider) async throws -> String? {
        try readKey(for: provider)
    }

    /// Interprète la réponse du Trousseau : seule `errSecItemNotFound` veut dire « pas de clé ».
    static func keyValue(status: OSStatus, data: Data?, provider: APIProvider) throws -> String? {
        switch status {
        case errSecSuccess:
            guard let data, let key = String(data: data, encoding: .utf8), !key.isEmpty else { return nil }
            return key
        case errSecItemNotFound:
            return nil
        default:
            throw APIKeyError.unreadable(provider, status)
        }
    }

    /// Présence d'une clé, sans lire sa valeur.
    static func hasKey(for provider: APIProvider) -> Bool {
        var query = baseQuery(provider)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    /// Enregistre la clé ; une valeur nil ou vide la supprime.
    static func setKey(_ key: String?, for provider: APIProvider) throws {
        let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else {
            SecItemDelete(baseQuery(provider) as CFDictionary)
            return
        }
        // Mise à jour en place : l'ancienne clé n'est jamais perdue si l'écriture échoue.
        let update: [String: Any] = [kSecValueData as String: Data(trimmed.utf8)]
        var status = SecItemUpdate(baseQuery(provider) as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = baseQuery(provider)
            attributes[kSecValueData as String] = Data(trimmed.utf8)
            attributes[kSecAttrLabel as String] = "Earfox – \(provider.displayName)"
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    private static func baseQuery(_ provider: APIProvider) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider.rawValue,
        ]
    }
}
