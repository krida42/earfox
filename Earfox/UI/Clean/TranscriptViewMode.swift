import Foundation

/// La version de la transcription affichée : brute (moteur), relue (marques de relecture) ou propre (mise en forme).
nonisolated enum TranscriptViewMode: String, CaseIterable, Identifiable, Sendable {
    case raw
    case reviewed
    case clean

    /// Clé du choix gardé d'un lancement à l'autre.
    static let storageKey = "transcript.viewMode"
    /// Vue à la première ouverture : celle avec les marques de relecture.
    static let defaultMode = TranscriptViewMode.reviewed

    var id: String { rawValue }

    /// Nom court du sélecteur.
    var title: String {
        switch self {
        case .raw: String(localized: "Brut")
        case .reviewed: String(localized: "Relu")
        case .clean: String(localized: "Propre")
        }
    }

    /// Bulle d'aide du sélecteur.
    var help: String {
        switch self {
        case .raw: String(localized: "Tel que sorti du moteur, sans relecture")
        case .reviewed: String(localized: "Avec les corrections et les questions de la relecture")
        case .clean: String(localized: "Ponctué, en paragraphes, sans les « euh » (⌥ pour voir ce qui est retiré)")
        }
    }

    /// Message après ⇧⌘C.
    var copiedMessage: String {
        switch self {
        case .raw: String(localized: "Texte brut copié")
        case .reviewed: String(localized: "Texte relu copié")
        case .clean: String(localized: "Texte propre copié")
        }
    }

    /// Version exportée ou copiée quand cette vue est affichée.
    var exportVersion: ExportVersion {
        switch self {
        case .raw: .raw
        case .reviewed: .reviewed
        case .clean: .clean
        }
    }

    static func stored(in defaults: UserDefaults) -> TranscriptViewMode {
        defaults.string(forKey: storageKey).flatMap(TranscriptViewMode.init(rawValue:)) ?? defaultMode
    }

    func store(in defaults: UserDefaults) {
        defaults.set(rawValue, forKey: Self.storageKey)
    }
}
