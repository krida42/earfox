import Carbon.HIToolbox
import Foundation
import Observation

/// Raccourcis proposés pour démarrer ou arrêter l'enregistrement de n'importe où. ⌥⌘R seul est pris par des
/// outils courants (« Reveal in Finder » dans VS Code et Cursor, « Recharger » dans Safari) : le défaut est ⌃⌥⌘R.
nonisolated enum RecordingShortcut: String, CaseIterable, Identifiable, Sendable {
    case controlOptionCommandR
    case shiftOptionCommandR
    case controlOptionR
    case optionCommandR
    case none

    static let defaultValue = RecordingShortcut.controlOptionCommandR
    /// Choix mémorisé (`rawValue`).
    static let defaultsKey = "recording.shortcut"

    var id: String { rawValue }

    /// « ⌃⌥⌘R », nil pour « Aucun ».
    var display: String? {
        switch self {
        case .controlOptionCommandR: "⌃⌥⌘R"
        case .shiftOptionCommandR: "⇧⌥⌘R"
        case .controlOptionR: "⌃⌥R"
        case .optionCommandR: "⌥⌘R"
        case .none: nil
        }
    }

    var keyCode: UInt32 { UInt32(kVK_ANSI_R) }

    /// Modificateurs Carbon.
    var modifiers: UInt32 {
        switch self {
        case .controlOptionCommandR: UInt32(controlKey | optionKey | cmdKey)
        case .shiftOptionCommandR: UInt32(shiftKey | optionKey | cmdKey)
        case .controlOptionR: UInt32(controlKey | optionKey)
        case .optionCommandR: UInt32(optionKey | cmdKey)
        case .none: 0
        }
    }

    static func stored(in defaults: UserDefaults) -> RecordingShortcut {
        defaults.string(forKey: defaultsKey).flatMap(RecordingShortcut.init(rawValue:)) ?? defaultValue
    }
}

/// Un raccourci inscrit auprès du système, à libérer.
protocol HotKeyRegistration: AnyObject {
    func unregister()
}

/// Le raccourci global de l'enregistrement : choix (mémorisé), inscription auprès du système, état affiché dans
/// les Réglages. Le raccourci n'est montré ailleurs (barre des menus, bulles d'aide) que s'il est bien inscrit.
@Observable
final class RecordingShortcutCenter {
    enum Status: Equatable {
        /// Pas encore activé (app hôte des tests, ou avant la fin du lancement).
        case inactive
        /// « Aucun » est choisi.
        case off
        case registered
        /// Le système refuse : une autre app a déjà pris ce raccourci.
        case unavailable
    }

    /// Inscrit un raccourci et renvoie de quoi le libérer, ou nil si le système refuse.
    typealias Registrar = @MainActor (RecordingShortcut, @escaping () -> Void) -> (any HotKeyRegistration)?

    private(set) var choice: RecordingShortcut
    private(set) var status: Status = .inactive

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let registrar: Registrar
    @ObservationIgnored private let action: () -> Void
    @ObservationIgnored private var registration: (any HotKeyRegistration)?
    @ObservationIgnored private var isActive = false

    init(defaults: UserDefaults = .standard, registrar: @escaping Registrar = RecordingShortcutCenter.carbon, action: @escaping () -> Void) {
        self.defaults = defaults
        self.registrar = registrar
        self.action = action
        choice = RecordingShortcut.stored(in: defaults)
    }

    /// Le raccourci tel qu'affiché, seulement s'il marche.
    var activeDisplay: String? { status == .registered ? choice.display : nil }

    /// Inscrit le raccourci choisi (au lancement de l'app, jamais dans l'app hôte des tests).
    func activate() {
        isActive = true
        apply()
    }

    /// Libère le raccourci (à la fermeture de l'app).
    func deactivate() {
        isActive = false
        registration?.unregister()
        registration = nil
        status = .inactive
    }

    /// Change de raccourci (Réglages) : mémorisé, et inscrit tout de suite si le centre est actif.
    func select(_ shortcut: RecordingShortcut) {
        guard shortcut != choice else { return }
        choice = shortcut
        defaults.set(shortcut.rawValue, forKey: RecordingShortcut.defaultsKey)
        if isActive { apply() }
    }

    private func apply() {
        registration?.unregister()
        registration = nil
        guard choice != .none else {
            status = .off
            return
        }
        registration = registrar(choice, action)
        status = registration == nil ? .unavailable : .registered
    }

    /// Inscription réelle, par Carbon.
    static func carbon(_ shortcut: RecordingShortcut, _ action: @escaping () -> Void) -> (any HotKeyRegistration)? {
        GlobalHotKey(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers, action: action)
    }
}
