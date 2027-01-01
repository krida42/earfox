import AppKit
import SwiftUI

/// Retour du raccourci global : un petit son système discret et un panneau flottant façon HUD d'Apple, en haut de
/// l'écran, qui s'efface tout seul. Pas de notification système (elle demanderait une autorisation).
final class RecordingHUD {
    static let shared = RecordingHUD()

    /// Durée d'affichage avant l'effacement.
    static let visibleDuration: Duration = .milliseconds(1700)

    private var panel: NSPanel?
    private var hosting: NSHostingView<RecordingHUDView>?
    private var hideTask: Task<Void, Never>?

    func show(_ feedback: RecordingController.Feedback) {
        // Jamais pendant les tests : ni panneau ni son devant l'utilisateur.
        guard !AppRuntime.isTestHost else { return }
        Self.play(feedback)
        let content = RecordingHUDView(feedback: feedback)
        let panel = panel ?? makePanel()
        if let hosting {
            hosting.rootView = content
        } else {
            let hosting = NSHostingView(rootView: content)
            panel.contentView = hosting
            self.hosting = hosting
        }
        guard let hosting else { return }
        let size = hosting.fittingSize
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            panel.setFrame(
                NSRect(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 12, width: size.width, height: size.height),
                display: true
            )
        }
        if !panel.isVisible { panel.alphaValue = 0 }
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            panel.animator().alphaValue = 1
        }
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: Self.visibleDuration)
            guard !Task.isCancelled, let panel = self?.panel else { return }
            await NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.35
                panel.animator().alphaValue = 0
            }
            guard !Task.isCancelled else { return }
            panel.orderOut(nil)
        }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 48),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: true
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        self.panel = panel
        return panel
    }

    /// Sons système discrets, à volume réduit.
    private static func play(_ feedback: RecordingController.Feedback) {
        let name: String? = switch feedback {
        case .started: "Tink"
        case .stopped, .cancelled: "Pop"
        case .failed: "Funk"
        case .queued: nil
        }
        guard let name, let sound = NSSound(named: NSSound.Name(name))?.copy() as? NSSound else { return }
        sound.volume = 0.5
        sound.play()
    }
}

/// Contenu du HUD : une icône et une ligne de texte, dans une capsule de verre.
struct RecordingHUDView: View {
    let feedback: RecordingController.Feedback

    var body: some View {
        HStack(spacing: 10) {
            icon
                .frame(width: 18, height: 18)
            HStack(spacing: 5) {
                Text(verbatim: title)
                    .fontWeight(.semibold)
                if let detail {
                    Text(verbatim: "·")
                        .foregroundStyle(.tertiary)
                    Text(verbatim: detail)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .font(.system(size: 13))
            .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background {
            Capsule()
                .fill(.regularMaterial)
                .overlay { Capsule().strokeBorder(Color.primary.opacity(0.08)) }
                .shadow(color: .black.opacity(0.18), radius: 14, y: 5)
        }
        .padding(18)
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var icon: some View {
        switch feedback {
        case .started:
            RecordingDot(size: 11, isPulsing: true)
        case .stopped:
            Image(systemName: "stop.fill")
                .foregroundStyle(Theme.recordingRed)
        case .queued:
            Image(systemName: "hourglass")
                .foregroundStyle(.secondary)
        case .cancelled:
            Image(systemName: "xmark")
                .foregroundStyle(.secondary)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        }
    }

    private var title: String {
        switch feedback {
        case .started: String(localized: "Enregistrement démarré")
        case .stopped: String(localized: "Enregistrement arrêté")
        case .queued: String(localized: "Finalisation en cours")
        case .cancelled: String(localized: "Démarrage annulé")
        case .failed: String(localized: "Enregistrement impossible")
        }
    }

    private var detail: String? {
        switch feedback {
        case .started(.call): String(localized: "Appel")
        case .started(.inPerson): String(localized: "Présentiel")
        case .stopped(let duration): TimeFormat.clock(duration)
        case .queued: String(localized: "le suivant démarre juste après")
        case .cancelled: nil
        case .failed: String(localized: "détails dans Earfox")
        }
    }
}
