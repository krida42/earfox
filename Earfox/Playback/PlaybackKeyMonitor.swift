import AppKit
import SwiftUI

/// Raccourcis du lecteur : espace = lecture/pause, ← / → = ±5 s.
/// Ignorés pendant une saisie de texte et dans les autres fenêtres (Réglages, popovers).
final class PlaybackKeyMonitor {
    weak var window: NSWindow?
    private var monitor: Any?

    func install(player: PlayerModel) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak player] event in
            let keyCode = event.keyCode
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let windowNumber = event.windowNumber
            let isRepeat = event.isARepeat
            let handled: Bool = MainActor.assumeIsolated {
                guard let self, let player else { return false }
                return self.handle(
                    keyCode: keyCode, modifiers: modifiers, isRepeat: isRepeat,
                    windowNumber: windowNumber, player: player
                )
            }
            return handled ? nil : event
        }
    }

    func uninstall() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func handle(
        keyCode: UInt16, modifiers: NSEvent.ModifierFlags, isRepeat: Bool,
        windowNumber: Int, player: PlayerModel
    ) -> Bool {
        guard modifiers.isEmpty, let window, window.windowNumber == windowNumber else { return false }
        guard [49, 123, 124].contains(keyCode) else { return false }
        // Jamais pendant une saisie de texte (champ, renommage en place, éditeur).
        // Les listes (barre latérale) n'utilisent pas ces touches : le lecteur les prend.
        // Les autres contrôles qui ont le focus clavier (bouton, curseur, menu) gardent leur comportement.
        switch window.firstResponder {
        case let textView as NSTextView where textView.isEditable:
            return false
        case is NSTableView:
            break
        case is NSControl:
            return false
        default:
            break
        }
        switch keyCode {
        case 49:
            // Espace maintenue : une seule bascule, les répétitions sont avalées (pas de bip).
            if !isRepeat { player.togglePlayPause() }
        case 123:
            player.skip(by: -5)
        case 124:
            player.skip(by: 5)
        default:
            return false
        }
        return true
    }
}

/// Donne accès à la fenêtre AppKit qui contient une vue SwiftUI.
struct WindowReader: NSViewRepresentable {
    var onChange: (NSWindow?) -> Void

    func makeNSView(context: Context) -> WindowTrackingView {
        let view = WindowTrackingView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: WindowTrackingView, context: Context) {
        view.onChange = onChange
    }

    final class WindowTrackingView: NSView {
        var onChange: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onChange?(window)
        }
    }
}
