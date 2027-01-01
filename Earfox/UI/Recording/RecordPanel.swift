import AppKit
import SwiftUI

/// En haut de la barre latérale : « Enregistrer » ouvre le panneau des réglages ; pendant la capture, le bouton
/// montre la durée et ramène à la vue d'enregistrement.
struct SidebarRecordButton: View {
    @Environment(RecordingController.self) private var recorder
    @Environment(AppState.self) private var appState
    @Environment(RecordingShortcutCenter.self) private var shortcuts
    @State private var showsPanel = false

    var body: some View {
        Group {
            if recorder.isActive {
                Button {
                    withAnimation(Theme.spring) { appState.selection = nil }
                } label: {
                    HStack(spacing: 8) {
                        RecordingDot(isPulsing: recorder.phase == .recording)
                        (recorder.phase == .stopping ? Text("Finalisation…") : Text("Enregistrement"))
                            .fontWeight(.medium)
                        Spacer(minLength: 4)
                        Text(verbatim: TimeFormat.clock(recorder.session.elapsed))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                }
                .tint(Theme.recordingRed.opacity(0.35))
                .help("Revenir à l'enregistrement en cours")
            } else {
                Button {
                    showsPanel = true
                } label: {
                    HStack(spacing: 8) {
                        RecordingDot()
                        Text("Enregistrer")
                            .fontWeight(.medium)
                    }
                    .frame(maxWidth: .infinity)
                }
                .help(shortcuts.activeDisplay.map { String(localized: "Enregistrer un appel ou une réunion (\($0))") }
                    ?? String(localized: "Enregistrer un appel ou une réunion"))
            }
        }
        .buttonStyle(.glass)
        .controlSize(.large)
        .animation(Theme.snappy, value: recorder.phase)
        .popover(isPresented: $showsPanel, arrowEdge: .bottom) {
            RecordPanel(onStart: { showsPanel = false })
        }
    }
}

/// Panneau « Enregistrer » : Appel ou Présentiel, le son capté en Appel, l'annulation d'écho, puis Démarrer.
struct RecordPanel: View {
    /// Apps qui jouent du son (remplacé dans les captures d'écran).
    var audibleApps: @MainActor () -> [AudibleApp] = AudibleApps.current
    /// Appelé quand l'enregistrement est lancé (le panneau se ferme).
    var onStart: () -> Void = {}

    @Environment(RecordingController.self) private var recorder
    @Environment(RecordingShortcutCenter.self) private var shortcuts

    @State private var mode: RecordingMode = .call
    /// Identifiant de l'app choisie ; vide pour « Tout le Mac ».
    @State private var appID = ""
    @State private var echoCancellation = RecordingPreferences.echoCancellationDefault
    @State private var apps: [AudibleApp] = []
    @State private var didLoad = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                ModeTile(
                    title: String(localized: "Appel"),
                    detail: String(localized: "Micro + son du Mac"),
                    systemImage: "phone.fill",
                    isSelected: mode == .call
                ) { select(.call) }
                ModeTile(
                    title: String(localized: "Présentiel"),
                    detail: String(localized: "Micro seul"),
                    systemImage: "person.2.fill",
                    isSelected: mode == .inPerson
                ) { select(.inPerson) }
            }

            if mode == .call {
                VStack(alignment: .leading, spacing: 12) {
                    Picker(selection: $appID) {
                        Label("Tout le Mac", systemImage: "macbook").tag("")
                        Divider()
                        if apps.isEmpty {
                            Text("Aucune app ne joue de son pour l'instant")
                                .tag("-")
                                .selectionDisabled()
                        }
                        ForEach(apps) { app in
                            Label {
                                Text(app.name)
                            } icon: {
                                if let icon = app.menuIcon { Image(nsImage: icon) }
                            }
                            .tag(app.bundleID)
                        }
                    } label: {
                        Text("Son de l'appel")
                    }
                    .pickerStyle(.menu)

                    Toggle(isOn: $echoCancellation) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Annulation d'écho")
                            Text("Active le traitement de la voix de macOS (comme FaceTime), pour tout le Mac. Si un appel est en cours, rejoins-le à nouveau ; ton micro peut y être plus faible ou moins bien détecté.")
                                .font(.caption)
                                .foregroundStyle(echoCancellation ? Color.orange : Color.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .toggleStyle(.switch)
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            Button(action: start) {
                Label("Démarrer", systemImage: "circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .tint(Theme.recordingRed)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .help(shortcuts.activeDisplay.map { String(localized: "\($0) démarre ou arrête aussi l'enregistrement, depuis n'importe quelle app.") } ?? "")
        }
        .padding(18)
        .frame(width: 330)
        .animation(Theme.spring, value: mode)
        .onAppear {
            guard !didLoad else { return }
            didLoad = true
            mode = recorder.lastMode
            echoCancellation = recorder.echoCancellationDefault
        }
        .task {
            // Les apps qui jouent changent pendant que le panneau est ouvert (l'appel vient de commencer…).
            while !Task.isCancelled {
                refreshApps()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func select(_ newMode: RecordingMode) {
        withAnimation(Theme.spring) { mode = newMode }
    }

    private func refreshApps() {
        var current = audibleApps()
        // L'app choisie reste dans la liste même si elle se tait un instant.
        if !appID.isEmpty, !current.contains(where: { $0.bundleID == appID }) {
            if let chosen = apps.first(where: { $0.bundleID == appID }) ?? AudibleApps.app(bundleID: appID) {
                current.append(chosen)
            } else {
                appID = ""
            }
        }
        if current.map(\.bundleID) != apps.map(\.bundleID) { apps = current }
    }

    private func start() {
        let configuration = RecordingConfiguration(
            mode: mode,
            systemAudio: appID.isEmpty || appID == "-" ? .allApps : .app(bundleID: appID),
            echoCancellation: echoCancellation
        )
        Task { await recorder.start(configuration, from: .window) }
        onStart()
    }
}

/// Une tuile de mode : icône, nom, ce qui est enregistré.
private struct ModeTile: View {
    let title: String
    let detail: String
    let systemImage: String
    let isSelected: Bool
    var onSelect: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onSelect) {
            VStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(isSelected ? Color.white : Color.accentColor)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(isSelected ? Color.accentColor : Color.accentColor.opacity(0.14)))
                VStack(spacing: 2) {
                    Text(title)
                        .font(.headline)
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.10) : Color.primary.opacity(isHovered ? 0.06 : 0.035))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(isSelected ? Color.accentColor.opacity(0.55) : .clear, lineWidth: 1.5)
            }
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(Theme.snappy, value: isHovered)
        .animation(Theme.snappy, value: isSelected)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

extension AudibleApp {
    /// Icône à la taille d'un menu (les icônes d'app sont bien plus grandes).
    var menuIcon: NSImage? {
        guard let copy = icon?.copy() as? NSImage else { return nil }
        copy.size = NSSize(width: 16, height: 16)
        return copy
    }
}
