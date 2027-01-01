import Foundation

/// Les LLM proposés pour la relecture et la mise en forme.
/// Claude Opus 5.5 est le défaut de l'app ; les autres sont au choix dans les réglages.
nonisolated enum LLMCatalog {
    static let defaultModelID = "anthropic/claude-opus-5-5"
    static let appleModelID = "appleIntelligence/on-device"
    /// Le modèle du serveur local, quel qu'il soit (voir `LocalServer` pour son adresse et son nom).
    static let localServerModelID = "localServer/default"

    /// Mots de transcription par demande pour Apple Intelligence, calculés pour sa fenêtre de 4 096 jetons
    /// (consigne, demande et réponse ensemble). Mesuré avec le compteur du modèle (`tokenCount`, AFM 3 Core,
    /// macOS 27 ; `AppleIntelligenceLiveTests.windowBudget`) : ~1,4 jeton par mot de français, ~6 par en-tête de
    /// tour (« [12] Speaker 2 », sans l'heure avec la consigne courte).
    /// - Relecture, pire cas : consigne courte ~770, schéma ~230, 30 termes de glossaire bornés et contexte borné :
    ///   ~2 060 jetons en tout. Un bloc de 508 mots en 48 tours courts en fait ~1 200 : il reste ~840 jetons pour
    ///   la réponse (une dizaine de propositions). Sans glossaire ni contexte, ~1 000 de plus.
    /// - Mise en forme : consigne ~470, puis le texte deux fois (envoyé, puis rendu ponctué) : ~1 020 jetons à
    ///   l'aller pour 508 mots, ~1 120 au retour ; il reste ~1 500 jetons.
    /// Une fenêtre dépassée quand même fait redécouper le bloc (`LLMError.truncated`).
    static let appleWordsPerRequest = 500

    // DeepSeek (doc officielle, décembre 2026) : `deepseek-chat` et `deepseek-reasoner` sont arrêtés depuis
    // le 24 juillet 2026 ; restent `deepseek-v4-pro` et `deepseek-flash` (V4.1 Flash, encore moins cher).
    static let models: [LLMModel] = [
        LLMModel(provider: .anthropic, modelID: "claude-opus-5-5", displayName: "Claude Opus 5.5",
                 detail: String(localized: "Le plus fiable")),
        LLMModel(provider: .anthropic, modelID: "claude-fable-5-2", displayName: "Claude Fable 5.2",
                 detail: String(localized: "Le plus puissant, plus cher")),
        LLMModel(provider: .anthropic, modelID: "claude-sonnet-5-5", displayName: "Claude Sonnet 5.5",
                 detail: String(localized: "Presque aussi bon, plus rapide")),
        LLMModel(provider: .anthropic, modelID: "claude-haiku-5-5", displayName: "Claude Haiku 5.5",
                 detail: String(localized: "Rapide et économique")),
        // OpenAI (liste de l'API, décembre 2026) : GPT-6.2 Astra est le haut de gamme, Sol coûte quatre fois moins.
        LLMModel(provider: .openAI, modelID: "gpt-6.2-astra", displayName: "GPT-6.2 Astra",
                 detail: String(localized: "Le plus fiable chez OpenAI")),
        LLMModel(provider: .openAI, modelID: "gpt-6.2-sol", displayName: "GPT-6.2 Sol",
                 detail: String(localized: "Bon et quatre fois moins cher")),
        LLMModel(provider: .openAI, modelID: "gpt-5-mini", displayName: "GPT-5 mini",
                 detail: String(localized: "Rapide et économique")),
        LLMModel(provider: .deepSeek, modelID: "deepseek-v4-pro", displayName: "DeepSeek V4 Pro",
                 detail: String(localized: "Très économique")),
        // Sur le Mac, sans clé : le modèle d'Apple Intelligence (FoundationModels), petite fenêtre de contexte.
        LLMModel(provider: .appleIntelligence, modelID: "on-device",
                 displayName: String(localized: "Apple Intelligence (sur ton Mac)"),
                 detail: String(localized: "Gratuit et privé, moins précis"),
                 maxWordsPerRequest: appleWordsPerRequest),
        // Sur le Mac aussi : le modèle que l'utilisateur fait tourner lui-même.
        LLMModel(provider: .localServer, modelID: "default",
                 displayName: String(localized: "Serveur local (sur ton Mac)"),
                 detail: String(localized: "Le modèle de ton choix, sur un serveur que tu lances"),
                 maxWordsPerRequest: LocalServer.wordsPerRequest,
                 maxOutputTokens: LocalServer.maxOutputTokens),
    ]

    static func model(id: String) -> LLMModel? { models.first { $0.id == id } }

    /// Le client qui parle au fournisseur du modèle. La session par défaut limite chaque essai à 15 min.
    /// `apiKey` est ignorée pour un modèle sans clé (`APIProvider.requiresKey`).
    static func makeClient(for model: LLMModel, apiKey: String, session customSession: URLSession? = nil) -> any LLMClient {
        let session = customSession ?? LLMHTTP.session
        return switch model.provider {
        case .anthropic:
            AnthropicClient(model: model, apiKey: apiKey, session: session)
        case .openAI:
            OpenAICompatibleClient(model: model, flavor: .openAI, apiKey: apiKey, session: session)
        case .deepSeek:
            OpenAICompatibleClient(model: model, flavor: .deepSeek, apiKey: apiKey, session: session)
        case .appleIntelligence:
            AppleFoundationClient(model: model)
        case .localServer:
            if let server = LocalServer.current() {
                OpenAICompatibleClient(model: model, server: server, session: customSession ?? LocalServer.session)
            } else {
                UnsupportedLLMClient(model: model, error: LLMReadiness.invalidLocalServerAddress.error)
            }
        case .elevenLabs:
            // Aucun modèle du catalogue : ElevenLabs ne sert qu'à la transcription.
            UnsupportedLLMClient(model: model)
        }
    }

    /// Ce qui manque pour que le modèle réponde : sa clé (`hasKey`, sans lire sa valeur) pour un modèle en ligne,
    /// l'état du système (`localReadiness`) pour un modèle sur le Mac.
    static func readiness(
        of model: LLMModel,
        hasKey: (APIProvider) -> Bool,
        localReadiness: (APIProvider) -> LLMReadiness = LLMCatalog.localReadiness(for:)
    ) -> LLMReadiness {
        // Un modèle retiré du catalogue ne répond jamais, clé ou pas : rien n'est dépensé sur un modèle que
        // l'utilisateur n'a pas choisi.
        if model.isRetired { return .retired }
        if model.provider.requiresKey {
            return hasKey(model.provider) ? .ready : .missingKey(model.provider)
        }
        return localReadiness(model.provider)
    }

    /// État d'un fournisseur sans clé : Apple Intelligence prête ou non sur ce Mac, adresse du serveur local valable
    /// ou non. Un serveur éteint n'est découvert qu'à la demande, qui le dit.
    static func localReadiness(for provider: APIProvider) -> LLMReadiness {
        switch provider {
        case .appleIntelligence: AppleFoundationClient.readiness()
        case .localServer: LocalServer.current() == nil ? .invalidLocalServerAddress : .ready
        default: .unavailable
        }
    }
}

/// Fournisseur sans modèle de langage, ou mal réglé : chaque demande échoue avec un message clair.
nonisolated private struct UnsupportedLLMClient: LLMClient {
    let model: LLMModel
    var error: LLMError?
    func complete(_ request: LLMRequest) async throws -> LLMResponse {
        throw error ?? LLMError.http(status: 0, message: String(localized: "\(model.provider.displayName) ne propose pas de modèle de langage."))
    }
}
