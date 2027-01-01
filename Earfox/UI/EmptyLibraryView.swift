import SwiftUI

/// Premier lancement : la bibliothèque est vide.
struct EmptyLibraryView: View {
    var onImport: () -> Void

    @State private var showsRecordPanel = false

    var body: some View {
        VStack(spacing: 22) {
            MascotView(size: 150, mood: .idle)
            VStack(spacing: 8) {
                Text("Bienvenue dans Earfox")
                    .font(.largeTitle.weight(.bold))
                Text("Donne-moi un enregistrement, je te le rends en texte,\navec le nom de chaque personne qui parle.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            HStack(spacing: 12) {
                Button {
                    showsRecordPanel = true
                } label: {
                    Label {
                        Text("Enregistrer")
                    } icon: {
                        RecordingDot(size: 10)
                    }
                    .padding(.horizontal, 6)
                }
                .buttonStyle(.glass)
                .popover(isPresented: $showsRecordPanel, arrowEdge: .bottom) {
                    RecordPanel(onStart: { showsRecordPanel = false })
                }

                Button(action: onImport) {
                    Label("Importer un fichier", systemImage: "square.and.arrow.down")
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
            }
            .controlSize(.extraLarge)

            Label("ou glisse un fichier audio ou vidéo n'importe où dans la fenêtre", systemImage: "hand.point.up.left")
                .font(.callout)
                .foregroundStyle(.tertiary)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RadialGradient(
                colors: [Theme.peach.opacity(0.35), .clear],
                center: .center, startRadius: 40, endRadius: 520
            )
            .ignoresSafeArea()
        }
    }
}
