import SwiftUI

/// Transcription en cours : la mascotte travaille, la barre avance.
struct TranscribingView: View {
    let recording: Recording

    @Environment(TranscriptionCoordinator.self) private var coordinator

    var body: some View {
        let progress = coordinator.progress[recording.id]

        VStack(spacing: 22) {
            MascotView(size: 120, mood: .working)

            VStack(spacing: 8) {
                Text(progress?.label ?? String(localized: "Transcription…"))
                    .font(.title3.weight(.semibold))
                    .contentTransition(.opacity)
                    .animation(Theme.snappy, value: progress?.phase)

                Group {
                    if let fraction = progress?.fraction {
                        ProgressView(value: min(max(fraction, 0), 1))
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                    }
                }
                .frame(width: 280)
                .tint(Color.accentColor)

                if let fraction = progress?.fraction {
                    Text(fraction, format: .percent.precision(.fractionLength(0)))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText(value: fraction))
                        .animation(Theme.snappy, value: fraction)
                }
            }

            Text("Tu peux continuer à utiliser Earfox pendant ce temps.")
                .font(.callout)
                .foregroundStyle(.tertiary)

            Button("Annuler", role: .cancel) {
                coordinator.cancel(recording.id)
            }
            .buttonStyle(.glass)
            .controlSize(.large)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
