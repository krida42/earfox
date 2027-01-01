import SwiftUI

/// Onglet « Enregistrement » : ton prénom, l'annulation d'écho par défaut, le raccourci global.
struct RecordingSettingsView: View {
    @Environment(RecordingShortcutCenter.self) private var shortcuts
    @AppStorage(UserSettings.firstNameKey) private var firstName = ""
    @AppStorage(RecordingPreferences.echoCancellationKey) private var echoCancellation = RecordingPreferences.echoCancellationDefault

    var body: some View {
        Form {
            Section {
                TextField("Ton prénom", text: $firstName, prompt: Text("Facultatif"))
            } header: {
                Text("Toi")
            } footer: {
                Text("En appel, ta voix reçoit ce prénom dans la transcription. Tu peux toujours le changer ensuite.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle(isOn: $echoCancellation) {
                    Text("Annulation d'écho")
                    Text("Retire de ton micro le son qui sort des haut-parleurs, pour ne pas enregistrer l'appel deux fois.")
                }
                if echoCancellation {
                    Label("Elle active le traitement de la voix de macOS (comme FaceTime) pour tout le Mac, pas seulement pour Earfox. Si tu enregistres pendant un appel (Discord, Zoom, Meet…), rejoins l'appel à nouveau après le démarrage ; ton micro peut y être plus faible ou moins bien détecté.", systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
            } header: {
                Text("Appel")
            } footer: {
                Text("Laisse-la désactivée au casque, et en général aussi sur haut-parleurs : l'écho éventuel est retiré à la transcription.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker("Démarrer ou arrêter", selection: Binding(get: { shortcuts.choice }, set: { shortcuts.select($0) })) {
                    ForEach(RecordingShortcut.allCases) { shortcut in
                        if let display = shortcut.display {
                            Text(verbatim: display).tag(shortcut)
                        } else {
                            Text("Aucun").tag(shortcut)
                        }
                    }
                }
                if shortcuts.status == .unavailable {
                    Label("Ce raccourci est déjà pris par une autre app. Choisis-en un autre.", systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
            } header: {
                Text("Raccourci")
            } footer: {
                Text("Marche partout, même quand Earfox est en arrière-plan, et reprend le dernier mode choisi : Appel ou Présentiel. Pendant la finalisation, il démarre le suivant juste après.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
