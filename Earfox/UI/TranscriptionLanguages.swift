import SwiftUI

/// Langues proposées pour la transcription (carte « Transcrire » et Réglages).
enum TranscriptionLanguages {
    /// Code ISO 639-1 ("" = détection automatique) et nom affiché.
    static let all: [(code: String, name: LocalizedStringKey)] = [
        ("", "Détection automatique"),
        ("fr", "Français"),
        ("en", "Anglais"),
        ("es", "Espagnol"),
        ("de", "Allemand"),
        ("it", "Italien"),
        ("pt", "Portugais"),
        ("nl", "Néerlandais"),
    ]
}
