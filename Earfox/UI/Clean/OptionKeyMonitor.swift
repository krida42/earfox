import AppKit
import Observation

/// Suit la touche ⌥ tant que la vue Propre est affichée : maintenue, les mots retirés réapparaissent en gris.
///
/// Les événements de touche ne suffisent pas : relâchée pendant qu'un menu est ouvert, ou pendant que l'app est au
/// second plan, ⌥ resterait « enfoncée ». L'état réel du clavier (`NSEvent.modifierFlags`) est donc relu à
/// l'apparition de la vue (`start`), à la fermeture d'un menu, et quand l'app ou une fenêtre redevient active ;
/// il est relâché d'office quand l'app passe au second plan.
@Observable
final class OptionKeyMonitor {
    private(set) var isPressed = false

    /// Touches de modification enfoncées en ce moment (remplacé dans les tests).
    @ObservationIgnored var currentFlags: () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags }

    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    /// ⌥ seule (avec ⌘, ⌃ ou ⇧, c'est un raccourci, pas une demande de voir les mots retirés).
    nonisolated static func isOptionOnly(_ flags: NSEvent.ModifierFlags) -> Bool {
        flags.intersection([.command, .control, .option, .shift]) == .option
    }

    /// Commence le suivi (sans effet s'il est déjà en cours), et relit l'état du clavier dans tous les cas.
    func start() {
        refresh()
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let pressed = Self.isOptionOnly(event.modifierFlags)
            MainActor.assumeIsolated { self?.set(pressed) }
            return event
        }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.set(false) }
            },
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            },
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            },
            // Un menu (contextuel ou de la barre des menus) garde pour lui les événements de touche.
            center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            },
        ]
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        monitor = nil
        observers = []
        set(false)
    }

    /// Relit l'état réel du clavier.
    func refresh() {
        set(Self.isOptionOnly(currentFlags()))
    }

    isolated deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    private func set(_ pressed: Bool) {
        if isPressed != pressed { isPressed = pressed }
    }
}
