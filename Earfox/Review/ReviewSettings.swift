import Foundation

/// Réglages de la relecture (UserDefaults, utilisables avec @AppStorage).
nonisolated enum ReviewSettings {
    /// `LLMModel.id` du modèle choisi.
    static let modelKey = "review.modelID"
    /// Relire automatiquement après chaque transcription (si le modèle est prêt).
    static let autoRunKey = "review.autoRun"
    static let autoRunDefault = true

    /// Modèle choisi (Claude Opus 5.5 si rien n'a été choisi ; il sert aussi à la mise en forme).
    ///
    /// Un modèle choisi autrefois qui n'est plus au catalogue (retiré d'une version d'Earfox) n'est **jamais**
    /// remplacé en douce par le défaut, qui peut coûter bien plus cher : il est rendu tel quel, marqué
    /// `isRetired`, et n'est jamais prêt (`LLMReadiness.retired` : « Ce modèle n'est plus proposé, choisis-en un
    /// autre »). Rien n'est envoyé tant que l'utilisateur n'a pas choisi un autre modèle.
    static var selectedModel: LLMModel { selectedModel(in: .standard) }

    static func selectedModel(in defaults: UserDefaults) -> LLMModel {
        let stored = defaults.string(forKey: modelKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !stored.isEmpty else { return LLMCatalog.model(id: LLMCatalog.defaultModelID)! }
        return LLMCatalog.model(id: stored) ?? retiredModel(id: stored)
    }

    /// Un modèle qui n'est plus au catalogue, d'après son identifiant enregistré ("<fournisseur>/<modèle>").
    static func retiredModel(id: String) -> LLMModel {
        let parts = id.split(separator: "/", maxSplits: 1).map(String.init)
        let provider = parts.count == 2 ? APIProvider(rawValue: parts[0]) : nil
        let modelID = parts.count == 2 ? parts[1] : id
        var model = LLMModel(
            provider: provider ?? .anthropic,
            modelID: modelID,
            displayName: modelID,
            detail: String(localized: "N'est plus proposé")
        )
        model.isRetired = true
        return model
    }

    static var autoRun: Bool {
        UserDefaults.standard.object(forKey: autoRunKey) as? Bool ?? autoRunDefault
    }
}
