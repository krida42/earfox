import SwiftUI

/// Onglet « Clés API » : une section par fournisseur pris en charge (transcription et relecture).
struct APIKeysSettingsView: View {
    var body: some View {
        Form {
            ForEach(APIProvider.supported) { provider in
                APIKeySection(provider: provider)
            }

            Section {
                Label {
                    Text("Tes clés sont stockées dans le Trousseau de ton Mac. Elles ne sont envoyées qu'au service concerné.")
                } icon: {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(.secondary)
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct APIKeySection: View {
    let provider: APIProvider

    @Environment(EngineRegistry.self) private var engines
    @Environment(ReviewCoordinator.self) private var reviewer
    @Environment(FormattingCoordinator.self) private var formatter
    @State private var savedKeySuffix: String?
    @State private var draft = ""
    @State private var isEditing = false
    @State private var confirmDelete = false
    @State private var errorMessage: String?
    /// Change à chaque enregistrement ou suppression : une lecture du Trousseau partie avant ne l'écrase pas.
    @State private var keyRevision = 0
    @FocusState private var fieldFocused: Bool

    private var hasKey: Bool { savedKeySuffix != nil }

    var body: some View {
        Section {
            if hasKey && !isEditing {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.title3)
                        .foregroundStyle(.green)
                        .symbolEffect(.bounce, value: savedKeySuffix)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Clé enregistrée")
                            .fontWeight(.medium)
                        Text(verbatim: "•••• \(savedKeySuffix ?? "")")
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Remplacer") {
                        errorMessage = nil
                        withAnimation(Theme.snappy) { isEditing = true }
                        // Le champ n'existe qu'au prochain tour : on donne le focus après son apparition.
                        Task { fieldFocused = true }
                    }
                    Button("Supprimer", role: .destructive) { confirmDelete = true }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            } else {
                HStack(spacing: 8) {
                    SecureField("Colle ta clé ici", text: $draft)
                        .textFieldStyle(.roundedBorder)
                        .focused($fieldFocused)
                        .onSubmit(save)
                    if isEditing {
                        Button("Annuler") {
                            draft = ""
                            errorMessage = nil
                            withAnimation(Theme.snappy) { isEditing = false }
                        }
                    }
                    Button(String(localized: "action.save", defaultValue: "Enregistrer", comment: "Bouton : enregistrer (sauvegarder), pas « enregistrer un son »"), action: save)
                        .buttonStyle(.borderedProminent)
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
            }
        } header: {
            HStack {
                Text(provider.displayName)
                Spacer()
                Link(destination: provider.keyPageURL) {
                    Label("Obtenir une clé", systemImage: "arrow.up.right")
                        .labelStyle(.titleAndIcon)
                }
                .font(.callout)
            }
        } footer: {
            Text(provider.usage)
                .foregroundStyle(.secondary)
        }
        .animation(Theme.spring, value: hasKey)
        .animation(Theme.spring, value: isEditing)
        .task { await reloadKey() }
        .confirmationDialog(
            "Supprimer la clé \(provider.displayName) ?",
            isPresented: $confirmDelete
        ) {
            Button("Supprimer la clé", role: .destructive, action: delete)
        } message: {
            Text("Tu ne pourras plus utiliser \(provider.displayName) tant que tu n'auras pas remis une clé.")
        }
    }

    /// Lit la clé hors du fil principal : macOS peut demander l'autorisation d'accéder au Trousseau.
    private func reloadKey() async {
        let revision = keyRevision
        let result: Result<String?, Error>
        do {
            result = .success(try await APIKeyStore.loadKey(for: provider))
        } catch {
            result = .failure(error)
        }
        guard revision == keyRevision else { return }
        switch result {
        case .success(let key):
            savedKeySuffix = key.map { String($0.suffix(4)) }
        case .failure(let error):
            savedKeySuffix = nil
            errorMessage = error.localizedDescription
        }
    }

    private func save() {
        let key = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        do {
            try APIKeyStore.setKey(key, for: provider)
            keyRevision += 1
            errorMessage = nil
            draft = ""
            isEditing = false
            savedKeySuffix = String(key.suffix(4))
            engines.keysRevision += 1
            reviewer.keysRevision += 1
            formatter.keysRevision += 1
        } catch {
            errorMessage = String(localized: "Impossible d'enregistrer la clé dans le Trousseau.")
        }
    }

    private func delete() {
        do {
            try APIKeyStore.setKey(nil, for: provider)
            keyRevision += 1
            errorMessage = nil
            savedKeySuffix = nil
            engines.keysRevision += 1
            reviewer.keysRevision += 1
            formatter.keysRevision += 1
        } catch {
            errorMessage = String(localized: "Impossible de supprimer la clé du Trousseau.")
        }
    }
}
