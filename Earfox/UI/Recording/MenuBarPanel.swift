import AppKit
import SwiftUI

/// Icône d'Earfox dans la barre des menus : pastille rouge pendant l'enregistrement, anneau pendant la
/// préparation et la finalisation. L'état est lu ici, pas dans le `body` de l'App.
struct MenuBarIcon: View {
    let recorder: RecordingController

    var body: some View {
        Image(nsImage: FoxGlyph.image(for: recorder.phase))
    }
}

/// Panneau de la barre des menus. Au repos : enregistrer un appel ou une réunion, ouvrir Earfox. Pendant
/// l'enregistrement : la durée, les niveaux, Arrêter.
struct MenuBarPanel: View {
    @Environment(RecordingController.self) private var recorder
    @Environment(AppState.self) private var appState
    @Environment(RecordingShortcutCenter.self) private var shortcuts
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            switch recorder.phase {
            case .idle:
                if let failure = recorder.failure {
                    MenuBarRow(title: failure.title, systemImage: "exclamationmark.triangle.fill", iconColor: .orange) {
                        openEarfox()
                    }
                    Divider().padding(.vertical, 4)
                }
                MenuBarRow(
                    title: String(localized: "Enregistrer un appel"),
                    systemImage: "phone.fill",
                    shortcut: recorder.lastMode == .call ? shortcuts.activeDisplay : nil
                ) {
                    Task { await recorder.start(mode: .call, from: .menuBar) }
                }
                MenuBarRow(
                    title: String(localized: "Enregistrer une réunion"),
                    systemImage: "person.2.fill",
                    shortcut: recorder.lastMode == .inPerson ? shortcuts.activeDisplay : nil
                ) {
                    Task { await recorder.start(mode: .inPerson, from: .menuBar) }
                }
            case .starting, .recording, .stopping:
                LiveSummary(recorder: recorder)
                    .padding(.horizontal, 8)
                    .padding(.top, 6)
                    .padding(.bottom, 8)
                switch recorder.phase {
                case .recording:
                    MenuBarRow(
                        title: String(localized: "Arrêter"),
                        systemImage: "stop.fill",
                        iconColor: Theme.recordingRed,
                        shortcut: shortcuts.activeDisplay
                    ) {
                        Task { await recorder.stop(from: .menuBar) }
                    }
                case .starting:
                    MenuBarStatusRow(text: String(localized: "Préparation…"))
                default:
                    MenuBarStatusRow(text: String(localized: "Finalisation…"))
                    if recorder.pendingStart != nil {
                        MenuBarStatusRow(text: String(localized: "Le suivant démarre juste après"), showsProgress: false)
                    }
                }
            }

            Divider().padding(.vertical, 4)

            MenuBarRow(title: String(localized: "Ouvrir Earfox"), systemImage: "macwindow") {
                openEarfox()
            }
        }
        .padding(6)
        .frame(width: 270)
        .animation(Theme.snappy, value: recorder.phase)
    }

    private func openEarfox() {
        // Le panneau se ferme de lui-même quand la fenêtre passe au premier plan.
        MainWindow.show(appState: appState, openWindow: openWindow)
    }
}

/// Mode, durée et niveaux de l'enregistrement en cours.
private struct LiveSummary: View {
    let recorder: RecordingController

    var body: some View {
        let session = recorder.session
        let isCall = (session.configuration?.mode ?? recorder.lastMode) == .call
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                RecordingDot(size: 8, isPulsing: recorder.phase == .recording)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                (isCall ? Text("Appel") : Text("Réunion"))
                    .font(.callout.weight(.medium))
                Spacer(minLength: 8)
                Text(verbatim: TimeFormat.clock(session.elapsed))
                    .font(.title3.weight(.semibold))
                    .monospacedDigit()
            }
            HStack(spacing: 10) {
                LevelBars(level: session.microphoneLevel, tick: session.elapsed, color: Theme.microphoneColor,
                          barCount: isCall ? 16 : 34, height: 14, spacing: 2)
                if isCall {
                    LevelBars(level: session.systemLevel, tick: session.elapsed, color: Theme.callColor,
                              barCount: 16, height: 14, spacing: 2)
                }
            }
            .opacity(recorder.phase == .recording ? 1 : 0.5)
        }
    }
}

/// Une ligne cliquable, comme un élément de menu.
private struct MenuBarRow: View {
    let title: String
    let systemImage: String
    var iconColor: Color = .secondary
    var shortcut: String?
    var action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(iconColor)
                    .frame(width: 18)
                Text(verbatim: title)
                Spacer(minLength: 8)
                if let shortcut {
                    Text(verbatim: shortcut)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(isHovered ? 0.09 : 0))
            }
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

/// Une ligne d'état non cliquable (« Finalisation… »).
private struct MenuBarStatusRow: View {
    let text: String
    var showsProgress = true

    var body: some View {
        HStack(spacing: 9) {
            Group {
                if showsProgress {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "hourglass")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 18)
            Text(verbatim: text)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }
}
