import SwiftUI

/// Réglages du serveur local (adresse, modèle) et bouton pour vérifier qu'il répond.
struct LocalServerFields: View {
    /// Appelé quand l'adresse ou le modèle change.
    var onChange: () -> Void

    @AppStorage(LocalServer.addressKey) private var address = ""
    @AppStorage(LocalServer.modelNameKey) private var modelName = ""
    @State private var check: Check?
    @State private var checking: Task<Void, Never>?

    /// Résultat du dernier test.
    private enum Check: Equatable {
        case running
        case answered(models: [String])
        case failed(String)
    }

    var body: some View {
        TextField("Adresse du serveur", text: $address, prompt: Text(verbatim: LocalServer.defaultAddress))
            .autocorrectionDisabled()
        TextField("Nom du modèle", text: $modelName, prompt: Text("À remplir si le serveur en propose plusieurs"))
            .autocorrectionDisabled()
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            result
            Spacer(minLength: 8)
            Button("Tester", action: test)
                .disabled(check == .running || LocalServer(address: address) == nil)
        }
        .font(.callout)
        .onChange(of: [address, modelName]) {
            checking?.cancel()
            check = nil
            onChange()
        }
        .onDisappear {
            checking?.cancel()
            check = nil
        }
    }

    @ViewBuilder
    private var result: some View {
        switch check {
        case nil:
            Text("Lance toi-même un serveur compatible OpenAI sur ce Mac (llama-server, LM Studio, MLX…). Le texte lui est envoyé : choisis un modèle qui tourne sur ton Mac pour qu'il y reste.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .running:
            ProgressView()
                .controlSize(.small)
        case .answered(let models):
            let wanted = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
            if models.isEmpty {
                Label("Le serveur répond, mais n'a aucun modèle.", systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
            } else if wanted.isEmpty, models.count > 1 {
                Label("Le serveur répond, mais propose plusieurs modèles : indique lequel utiliser.", systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
                    .help(models.joined(separator: "\n"))
            } else if !wanted.isEmpty, !models.contains(wanted) {
                Label(String(localized: "Le serveur répond, mais ne propose pas « \(wanted) »."), systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
                    .help(models.joined(separator: "\n"))
            } else {
                Label(String(localized: "Le serveur répond : \(wanted.isEmpty ? models[0] : wanted)"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.circle.fill")
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func test() {
        guard let server = LocalServer(address: address, modelName: modelName) else { return }
        check = .running
        checking = Task {
            let outcome: Check
            do {
                outcome = .answered(models: try await server.models())
            } catch {
                outcome = .failed(error.localizedDescription)
            }
            // Adresse changée entre-temps : ce résultat ne vaut plus rien.
            guard !Task.isCancelled else { return }
            check = outcome
        }
    }
}
