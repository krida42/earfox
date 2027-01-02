import Foundation

// Contrat commun des LLM (étape 2). Les clients concrets (Anthropic, OpenAI, DeepSeek, Apple Intelligence,
// serveur local) sont dans ce dossier ; la relecture (`Earfox/Review`) et la mise en forme (`Earfox/Formatting`)
// ne parlent qu'à ce protocole.

/// Un modèle de langage proposé dans les réglages.
nonisolated struct LLMModel: Hashable, Identifiable, Sendable {
    /// Identifiant stable, enregistré dans les réglages : "<fournisseur>/<modèle>", par exemple "anthropic/claude-opus-5-5".
    var id: String { "\(provider.rawValue)/\(modelID)" }
    var provider: APIProvider
    /// Identifiant envoyé à l'API, par exemple "claude-opus-5-5".
    var modelID: String
    /// Nom affiché, par exemple "Claude Opus 5.5".
    var displayName: String
    /// Une ligne pour aider à choisir, par exemple "Le plus fiable".
    var detail: String
    /// Mots de transcription au plus par demande, pour un modèle sur le Mac (Apple Intelligence, serveur local) ;
    /// nil pour les modèles en ligne, dont la fenêtre ne limite pas les blocs. La relecture et la mise en forme
    /// découpent en blocs plus petits que leur taille habituelle si besoin.
    var maxWordsPerRequest: Int?
    /// Plafond de la réponse, s'il est plus bas que celui de la demande ; nil pour ne rien changer.
    var maxOutputTokens: Int?
    /// Vrai pour un modèle choisi autrefois qui n'est plus au catalogue (`ReviewSettings.selectedModel`) : jamais
    /// prêt (`LLMReadiness.retired`), pour ne jamais dépenser en douce sur un autre modèle.
    var isRetired = false

    init(provider: APIProvider, modelID: String, displayName: String, detail: String, maxWordsPerRequest: Int? = nil,
         maxOutputTokens: Int? = nil) {
        self.provider = provider
        self.modelID = modelID
        self.displayName = displayName
        self.detail = detail
        self.maxWordsPerRequest = maxWordsPerRequest
        self.maxOutputTokens = maxOutputTokens
    }
}

/// Ce qui manque pour qu'un modèle réponde, ou `.ready`. Un modèle en ligne demande sa clé ; Apple Intelligence
/// demande que le système soit prêt (`SystemLanguageModel.default.availability == .available`) ; le serveur local,
/// une adresse sur ce Mac.
nonisolated enum LLMReadiness: Equatable, Sendable {
    case ready
    case missingKey(APIProvider)
    /// Apple Intelligence est désactivée dans Réglages Système.
    case appleIntelligenceDisabled
    /// Ce Mac ne peut pas faire tourner Apple Intelligence.
    case deviceNotEligible
    /// Le modèle d'Apple Intelligence n'est pas encore prêt (téléchargement en cours…).
    case modelNotReady
    /// Apple Intelligence indisponible pour une autre raison.
    case unavailable
    /// L'adresse du serveur local n'est pas celle d'un serveur sur ce Mac.
    case invalidLocalServerAddress
    /// Le modèle choisi n'est plus proposé (`LLMModel.isRetired`) : il faut en choisir un autre.
    case retired

    var isReady: Bool { self == .ready }

    /// Ce qu'il faut faire, à afficher ; nil si le modèle est prêt.
    var message: String? {
        error?.localizedDescription
    }

    /// L'erreur d'une demande faite quand même ; nil si le modèle est prêt.
    var error: LLMError? {
        switch self {
        case .ready:
            nil
        case .missingKey(let provider):
            .missingAPIKey(provider)
        case .appleIntelligenceDisabled:
            .modelUnavailable(String(localized: "Active Apple Intelligence dans Réglages Système › Apple Intelligence et Siri."))
        case .deviceNotEligible:
            .modelUnavailable(String(localized: "Ce Mac n'est pas compatible avec Apple Intelligence. Choisis un modèle en ligne."))
        case .modelNotReady:
            .modelUnavailable(String(localized: "Le modèle d'Apple Intelligence n'est pas encore prêt (téléchargement en cours). Réessaie dans un moment."))
        case .unavailable:
            .modelUnavailable(String(localized: "Apple Intelligence n'est pas disponible pour le moment."))
        case .invalidLocalServerAddress:
            .modelUnavailable(String(localized: "L'adresse du serveur local doit être sur ce Mac, par exemple \(LocalServer.defaultAddress)."))
        case .retired:
            .modelUnavailable(String(localized: "Ce modèle n'est plus proposé, choisis-en un autre dans Réglages › Relecture."))
        }
    }
}

/// Une demande à un LLM : une consigne système et un message, réponse en texte ou en JSON.
nonisolated struct LLMRequest: Sendable {
    var system: String
    var prompt: String
    /// Plafond de la réponse, réflexion comprise quand le modèle réfléchit.
    var maxOutputTokens: Int = 16_000
    /// Schéma JSON (texte d'un objet JSON Schema) que la réponse doit suivre ; nil pour du texte libre.
    /// Le client utilise la sortie structurée du fournisseur quand elle existe, sinon le mode JSON.
    ///
    /// Pour passer chez Anthropic (`output_config.format`) comme chez OpenAI (`strict: true`) :
    /// - racine de type `object` ; chaque objet a `"additionalProperties": false` et liste **toutes** ses
    ///   propriétés dans `required` (un champ facultatif s'écrit `"type": ["string", "null"]`) ;
    /// - pas de `minLength`/`maxLength`, `minimum`/`maximum`, `oneOf`, `allOf`, `not`, ni de schéma récursif ;
    ///   `minItems` vaut 0 ou 1 au plus ; `enum` de valeurs simples (la casse n'est pas garantie chez Claude) ;
    /// - Anthropic : 24 propriétés facultatives et 16 unions (`anyOf`, types multiples) au plus.
    /// DeepSeek n'a qu'un mode JSON : le schéma est recopié dans la consigne et rien ne garantit la forme
    /// de la réponse. Dans tous les cas, valider le JSON reçu.
    var jsonSchema: String?
    /// Nom du schéma, demandé par certaines API (OpenAI).
    var schemaName: String = "response"

    init(system: String, prompt: String, maxOutputTokens: Int = 16_000, jsonSchema: String? = nil, schemaName: String = "response") {
        self.system = system
        self.prompt = prompt
        self.maxOutputTokens = maxOutputTokens
        self.jsonSchema = jsonSchema
        self.schemaName = schemaName
    }
}

/// La réponse d'un LLM : le texte final (sans la réflexion) et la consommation, si l'API la donne.
nonisolated struct LLMResponse: Sendable {
    var text: String
    var inputTokens: Int?
    var outputTokens: Int?

    init(text: String, inputTokens: Int? = nil, outputTokens: Int? = nil) {
        self.text = text
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }
}

nonisolated protocol LLMClient: Sendable {
    var model: LLMModel { get }
    /// Envoie la demande et renvoie la réponse finale. Respecte l'annulation de la tâche.
    func complete(_ request: LLMRequest) async throws -> LLMResponse
}

nonisolated enum LLMError: LocalizedError, Equatable {
    case missingAPIKey(APIProvider)
    /// Clé refusée (401). Un 403 (région, droits du compte) reste une erreur `.http` avec son message.
    case invalidAPIKey(APIProvider)
    /// Crédit épuisé ou facturation (402, 400 « credit balance is too low » chez Anthropic,
    /// 429 « insufficient_quota » chez OpenAI).
    case noCredit(APIProvider)
    /// Trop de requêtes ; réessayer après `retryAfter` secondes si connu.
    case rateLimited(retryAfter: TimeInterval?)
    /// Service surchargé ou en panne (5xx, 529).
    case unavailable(APIProvider)
    /// Autre erreur HTTP, avec le message de l'API.
    case http(status: Int, message: String)
    /// Connexion perdue, serveur injoignable ou trop long à répondre ; le texte est le message à afficher.
    case network(String)
    /// Le modèle a refusé de répondre (ou ses garde-fous l'en ont empêché).
    case refused
    /// Réponse coupée avant la fin (plafond de jetons atteint).
    case truncated
    /// Réponse illisible.
    case invalidResponse(String)
    /// Modèle sur le Mac inutilisable (Apple Intelligence désactivée, serveur local éteint…) ; le texte dit
    /// pourquoi. Réessayer n'y change rien.
    case modelUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey(let provider):
            String(localized: "Ajoute ta clé \(provider.displayName) dans Réglages › Clés API.")
        case .invalidAPIKey(let provider):
            String(localized: "\(provider.displayName) refuse la clé API. Vérifie-la dans Réglages › Clés API.")
        case .noCredit(let provider):
            String(localized: "Plus de crédit chez \(provider.displayName).")
        case .rateLimited:
            String(localized: "Trop de demandes d'un coup. Réessaie dans un instant.")
        case .unavailable(let provider):
            String(localized: "\(provider.displayName) ne répond pas pour le moment. Réessaie plus tard.")
        case .http(let status, let message):
            message.isEmpty ? String(localized: "Erreur du service (\(status)).") : String(localized: "Erreur du service (\(status)) : \(message)")
        case .network(let message):
            message
        case .refused:
            String(localized: "Le modèle a refusé de relire ce passage.")
        case .truncated:
            String(localized: "La réponse du modèle a été coupée avant la fin.")
        case .invalidResponse(let detail):
            String(localized: "Réponse illisible du modèle (\(detail)).")
        case .modelUnavailable(let message):
            message
        }
    }
}
