import SwiftUI

/// Onglet « Transcription » : moteur et langue par défaut.
struct TranscriptionSettingsView: View {
    /// Ouvre un autre onglet des Réglages (clé manquante → Clés API, modèle manquant → Modèles).
    var openPane: (SettingsView.Pane) -> Void

    @Environment(EngineRegistry.self) private var engines
    @AppStorage("transcription.languageCode") private var defaultLanguage = ""

    var body: some View {
        Form {
            Section {
                ForEach(engines.descriptors) { descriptor in
                    EngineRow(
                        descriptor: descriptor,
                        isSelected: engines.defaultEngineID == descriptor.id,
                        select: {
                            withAnimation(Theme.snappy) { engines.defaultEngineID = descriptor.id }
                        },
                        fix: { openPane(descriptor.isLocal ? .models : .apiKeys) }
                    )
                }
            } header: {
                Text("Moteur par défaut")
            } footer: {
                Text("Tu pourras toujours en choisir un autre au moment de transcrire.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker("Langue de l'audio", selection: $defaultLanguage) {
                    ForEach(TranscriptionLanguages.all, id: \.code) { language in
                        Text(language.name).tag(language.code)
                    }
                }
            } header: {
                Text("Langue")
            } footer: {
                Text("En automatique, Earfox reconnaît la langue tout seul. Choisis-en une si l'audio est très court ou si la détection se trompe.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

/// Une ligne de choix de moteur : icône, nom, description, raison d'indisponibilité.
private struct EngineRow: View {
    let descriptor: EngineDescriptor
    let isSelected: Bool
    let select: () -> Void
    let fix: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: descriptor.isLocal ? "laptopcomputer" : "cloud")
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(descriptor.name)
                    .fontWeight(.medium)
                Text(descriptor.subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let reason = descriptor.unavailableReason {
                    HStack(spacing: 6) {
                        Label(reason, systemImage: "exclamationmark.circle.fill")
                            .foregroundStyle(.orange)
                        Button(descriptor.isLocal ? "Télécharger un modèle" : "Ajouter la clé", action: fix)
                            .buttonStyle(.link)
                    }
                    .font(.callout)
                }
            }

            Spacer(minLength: 8)

            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.title2)
                .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                .contentTransition(.symbolEffect(.replace))
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: "Choisir", select)
    }
}
