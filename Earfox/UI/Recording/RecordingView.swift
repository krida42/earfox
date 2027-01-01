import AppKit
import SwiftUI

/// Zone principale pendant la capture : la mascotte qui écoute, la durée, les niveaux, Arrêter.
struct RecordingView: View {
    @Environment(RecordingController.self) private var recorder
    @Environment(RecordingShortcutCenter.self) private var shortcuts
    @State private var confirmsDiscard = false

    var body: some View {
        let session = recorder.session
        RecordingStage(
            phase: recorder.phase,
            configuration: session.configuration ?? RecordingConfiguration(mode: recorder.lastMode),
            elapsed: session.elapsed,
            microphoneLevel: session.microphoneLevel,
            systemLevel: session.systemLevel,
            notice: session.notice,
            shortcutDisplay: shortcuts.activeDisplay,
            onStop: { Task { await recorder.stop(from: .window) } },
            onDiscard: {
                if recorder.phase == .starting {
                    Task { await recorder.discard() }
                } else {
                    confirmsDiscard = true
                }
            }
        )
        .navigationTitle("Enregistrement")
        .confirmationDialog("Abandonner cet enregistrement ?", isPresented: $confirmsDiscard, titleVisibility: .visible) {
            Button("Abandonner", role: .destructive) {
                Task { await recorder.discard() }
            }
            Button("Continuer l'enregistrement", role: .cancel) {}
        } message: {
            Text("Rien ne sera gardé : le son enregistré jusqu'ici sera effacé.")
        }
    }
}

/// Le contenu de la vue d'enregistrement, piloté par des valeurs (réutilisable dans les captures d'écran).
struct RecordingStage: View {
    var phase: RecordingController.Phase
    var configuration: RecordingConfiguration
    var elapsed: TimeInterval
    var microphoneLevel: Float
    var systemLevel: Float
    var notice: String?
    /// Raccourci global, s'il est inscrit.
    var shortcutDisplay: String?
    var onStop: () -> Void = {}
    var onDiscard: () -> Void = {}

    @State private var summary = ""

    private var isCall: Bool { configuration.mode == .call }

    var body: some View {
        CenteredScroll {
            VStack(spacing: 26) {
                ListeningFox(
                    level: max(microphoneLevel, isCall ? systemLevel : 0),
                    isListening: phase == .recording
                )

                VStack(spacing: 4) {
                    HStack(spacing: 7) {
                        RecordingDot(size: 8, isPulsing: phase == .recording)
                        Text(verbatim: summary)
                    }
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)

                    Text(verbatim: TimeFormat.clock(elapsed))
                        .font(.system(size: 60, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .animation(.snappy, value: Int(elapsed))
                        .accessibilityLabel(Text("Durée : \(TimeFormat.clock(elapsed))"))
                }

                VStack(spacing: 10) {
                    LevelRow(
                        title: isCall ? String(localized: "Toi") : String(localized: "Micro"),
                        systemImage: isCall ? "person.fill" : "mic.fill",
                        level: microphoneLevel, tick: elapsed, color: Theme.microphoneColor
                    )
                    if isCall {
                        LevelRow(
                            title: String(localized: "L'appel"),
                            systemImage: "speaker.wave.2.fill",
                            level: systemLevel, tick: elapsed, color: Theme.callColor
                        )
                    }
                }
                .frame(maxWidth: 440)
                .opacity(phase == .stopping ? 0.5 : 1)

                if let notice {
                    NoticeBanner(text: notice)
                        .frame(maxWidth: 440)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                controls
                    .frame(minHeight: 44)
            }
            .frame(maxWidth: .infinity)
        }
        .background {
            RadialGradient(
                colors: [Theme.peach.opacity(0.32), .clear],
                center: UnitPoint(x: 0.5, y: 0.3), startRadius: 30, endRadius: 520
            )
            .ignoresSafeArea()
        }
        .animation(Theme.spring, value: phase)
        .animation(Theme.spring, value: notice)
        .task(id: configuration) { summary = configuration.summary }
    }

    @ViewBuilder
    private var controls: some View {
        switch phase {
        case .recording:
            HStack(spacing: 12) {
                Button(action: onDiscard) {
                    Label("Abandonner", systemImage: "xmark")
                        .padding(.horizontal, 4)
                }
                .buttonStyle(.glass)
                Button(action: onStop) {
                    Label("Arrêter", systemImage: "stop.fill")
                        .padding(.horizontal, 10)
                }
                .buttonStyle(.glassProminent)
                .tint(Theme.recordingRed)
                .help(shortcutDisplay.map { String(localized: "Arrêter et garder l'enregistrement (\($0))") }
                    ?? String(localized: "Arrêter et garder l'enregistrement"))
            }
            .controlSize(.extraLarge)
            .transition(.opacity)
        case .starting:
            HStack(spacing: 14) {
                ProgressLabel(text: String(localized: "Préparation…"))
                Button("Annuler", action: onDiscard)
                    .buttonStyle(.glass)
            }
            .transition(.opacity)
        case .stopping:
            ProgressLabel(text: String(localized: "Finalisation…"))
                .transition(.opacity)
        case .idle:
            EmptyView()
        }
    }
}

/// Une source : son nom et son niveau.
private struct LevelRow: View {
    let title: String
    let systemImage: String
    let level: Float
    let tick: TimeInterval
    let color: Color

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 28, height: 28)
                .background(Circle().fill(color.opacity(0.15)))
            Text(title)
                .font(.callout.weight(.medium))
                .frame(width: 58, alignment: .leading)
            LevelBars(level: level, tick: tick, color: color)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Theme.cardFill.opacity(0.85))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(.separator.opacity(0.5))
                }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ProgressLabel: View {
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(verbatim: text)
                .foregroundStyle(.secondary)
        }
    }
}

/// Avertissement non bloquant pendant la capture (micro reconnecté, son du Mac muet…).
private struct NoticeBanner: View {
    let text: String

    /// Le doute sur l'accès à l'audio du système mérite un raccourci vers la bonne page des Réglages Système.
    private var settingsURL: URL? {
        text == RecordingSession.silentSystemAudioNotice ? RecordingPermissions.systemAudioSettingsURL : nil
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: text)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                if let settingsURL {
                    Button("Ouvrir les Réglages Système") {
                        NSWorkspace.shared.open(settingsURL)
                    }
                    .buttonStyle(.link)
                    .font(.callout)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.25))
        }
    }
}

/// Un échec de l'enregistrement, en bandeau au-dessus de la zone principale (qui reste utilisable) : le message,
/// la page des Réglages Système si une autorisation manque, « Réessayer » si l'audio brut est gardé.
struct RecordingFailureBanner: View {
    let failure: RecordingFailure
    var isRetrying = false
    var onRetry: () -> Void = {}
    var onDismiss: () -> Void = {}

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title3)
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: failure.title)
                    .font(.headline)
                Text(verbatim: failure.message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if failure.retryFolder != nil || failure.settingsURL != nil {
                    HStack(spacing: 10) {
                        if failure.retryFolder != nil {
                            Button(action: onRetry) {
                                if isRetrying {
                                    HStack(spacing: 6) {
                                        ProgressView().controlSize(.mini)
                                        Text("Nouvel essai…")
                                    }
                                } else {
                                    Label("Réessayer", systemImage: "arrow.clockwise")
                                }
                            }
                            .disabled(isRetrying)
                        }
                        if let url = failure.settingsURL {
                            Button("Ouvrir les Réglages Système") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .padding(.top, 6)
                }
            }
            Spacer(minLength: 0)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Fermer")
            .disabled(isRetrying)
        }
        .padding(14)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Theme.cardFill)
                .shadow(color: .black.opacity(0.08), radius: 12, y: 4)
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.3))
                }
        }
        .frame(maxWidth: 640)
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 4)
    }
}

/// Captures interrompues que le lancement n'a pas pu récupérer : un bandeau discret, avec de quoi les retrouver.
struct FailedRecoveriesBanner: View {
    let folders: [URL]
    var onDismiss: () -> Void = {}

    private var title: String {
        folders.count == 1
            ? String(localized: "1 enregistrement n'a pas pu être récupéré")
            : String(localized: "\(folders.count) enregistrements n'ont pas pu être récupérés")
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: title)
                    .font(.callout.weight(.medium))
                Text("Leurs fichiers sont gardés tels quels.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Afficher dans le Finder") {
                NSWorkspace.shared.activateFileViewerSelecting(folders)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Masquer")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Theme.cardFill)
                .shadow(color: .black.opacity(0.06), radius: 10, y: 3)
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(.separator.opacity(0.6))
                }
        }
        .frame(maxWidth: 640)
        .padding(.horizontal, 20)
        .padding(.top, 10)
    }
}
