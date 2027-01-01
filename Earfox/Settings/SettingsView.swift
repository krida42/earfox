import SwiftUI

/// Fenêtre Réglages (⌘,) : Transcription, Enregistrement, Relecture (et mise en forme), Modèles, Clés API.
struct SettingsView: View {
    enum Pane: String, Hashable {
        case transcription
        case recording
        case review
        case models
        case apiKeys
    }

    /// Onglet affiché, gardé d'une ouverture à l'autre (et réglable avant d'ouvrir la fenêtre).
    static let paneKey = "settings.pane"

    @AppStorage(SettingsView.paneKey) private var pane: Pane = .transcription

    var body: some View {
        TabView(selection: $pane) {
            Tab("Transcription", systemImage: "waveform", value: Pane.transcription) {
                TranscriptionSettingsView(openPane: { pane = $0 })
                    .frame(width: 600, height: 440)
            }
            Tab("Enregistrement", systemImage: "record.circle", value: Pane.recording) {
                RecordingSettingsView()
                    .frame(width: 600, height: 440)
            }
            Tab("Relecture", systemImage: "text.badge.checkmark", value: Pane.review) {
                ReviewSettingsView(openPane: { pane = $0 })
                    .frame(width: 600, height: 640)
            }
            Tab("Modèles", systemImage: "square.and.arrow.down.on.square", value: Pane.models) {
                ModelsSettingsView(openPane: { pane = $0 })
                    .frame(width: 620, height: 640)
            }
            Tab("Clés API", systemImage: "key", value: Pane.apiKeys) {
                APIKeysSettingsView()
                    .frame(width: 600, height: 560)
            }
        }
    }

    /// Ouvre les Réglages sur un onglet donné.
    static func open(_ pane: Pane, with openSettings: OpenSettingsAction) {
        UserDefaults.standard.set(pane.rawValue, forKey: paneKey)
        openSettings()
    }
}
