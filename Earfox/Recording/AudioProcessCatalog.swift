import CoreAudio
import Darwin
import Foundation
import Synchronization

/// Un processus connu de Core Audio (une app, un assistant, un démon), à un instant donné.
nonisolated struct AudioProcessSnapshot: Hashable, Sendable {
    let objectID: AudioObjectID
    let pid: pid_t
    let bundleID: String?
    /// Chemin de l'exécutable (nil si le système ne le donne pas, par exemple pour un démon d'un autre utilisateur).
    let executablePath: String?
    /// Vrai si le processus joue du son en ce moment.
    let isRunningOutput: Bool
}

/// Liste des processus audio (lecture seule : aucune autorisation requise) et rattachement d'un processus à
/// l'app qu'il sert, pour le choix « seulement cette app ».
nonisolated enum AudioProcessCatalog {
    /// Processus qui jouent le son d'une seule app sans être rangés dans son paquet.
    /// PROVISOIRE, à confirmer sur une vraie capture : FaceTime passerait par `avconferenced`.
    /// Le processus GPU de WebKit n'y figure pas : il sert à la fois Safari, Mail et toute app à vue web.
    static let companions: [String: String] = [
        "com.apple.avconferenced": "com.apple.FaceTime",
    ]

    // MARK: - Lecture

    /// Tous les processus connus de Core Audio, Earfox compris.
    static func snapshots() -> [AudioProcessSnapshot] {
        let processes = (try? AudioHardwareSystem.shared.processes) ?? []
        return processes.compactMap { process in
            guard let pid = try? process.pid, pid > 0 else { return nil }
            return AudioProcessSnapshot(
                objectID: process.id,
                pid: pid,
                bundleID: (try? process.bundleID).flatMap { $0.isEmpty ? nil : $0 },
                executablePath: executablePath(of: pid),
                isRunningOutput: (try? process.isRunningOutput) ?? false
            )
        }
    }

    /// Objet Core Audio d'Earfox, s'il existe déjà (il apparaît dès qu'Earfox se sert de l'audio).
    static func ownProcessObjectID() -> AudioObjectID? {
        guard let process = try? AudioHardwareSystem.shared.process(for: getpid()) else { return nil }
        return process.id == AudioObjectID(kAudioObjectUnknown) ? nil : process.id
    }

    /// Processus à inclure (app choisie) ou à exclure (tout le son du Mac : Earfox lui-même) du tap.
    static func tapProcesses(for selection: SystemAudioSelection) -> [AudioObjectID] {
        switch selection {
        case .allApps:
            return ownProcessObjectID().map { [$0] } ?? []
        case .app(let bundleID):
            let own = getpid()
            return snapshots()
                .filter { $0.pid != own && matches($0, app: bundleID) }
                .map(\.objectID)
                .sorted()
        }
    }

    /// Vrai si un processus capté joue du son en ce moment.
    static func isPlaying(_ selection: SystemAudioSelection) -> Bool {
        let own = getpid()
        let playing = snapshots().filter { $0.isRunningOutput && $0.pid != own }
        switch selection {
        case .allApps: return !playing.isEmpty
        case .app(let bundleID): return playing.contains { matches($0, app: bundleID) }
        }
    }

    // MARK: - Rattachement (logique pure, testée)

    /// Vrai si le processus fait partie de l'app `app` :
    /// - l'app elle-même (même bundle ID) ;
    /// - un compagnon connu (`companions`) ;
    /// - un exécutable rangé dans le paquet de l'app, d'après son chemin (assistants : Google Chrome Helper…).
    ///   Chrome Canary, Beta ou Dev ont leur propre paquet : ils ne sont jamais pris pour Chrome, même si leur
    ///   bundle ID commence par `com.google.Chrome.` ;
    /// - chemin inconnu seulement : un assistant au bundle ID `<app>.helper` ou `<app>.helper.…`.
    static func matches(_ process: AudioProcessSnapshot, app: String, bundleIDOfApp: (String) -> String? = bundleID(ofAppAt:)) -> Bool {
        if let bundleID = process.bundleID {
            if bundleID == app { return true }
            if companions[bundleID] == app { return true }
        }
        if let path = process.executablePath {
            guard let appPath = outermostAppPath(path) else { return false }
            return bundleIDOfApp(appPath) == app
        }
        guard let bundleID = process.bundleID else { return false }
        return bundleID == app + ".helper" || bundleID.hasPrefix(app + ".helper.")
    }

    /// App à laquelle rattacher un processus : compagnon connu, sinon l'app la plus extérieure qui contient
    /// l'exécutable, sinon le bundle ID sans son suffixe d'assistant (`.helper…`), sinon son propre bundle ID.
    static func ownerBundleID(of process: AudioProcessSnapshot, bundleIDOfApp: (String) -> String? = bundleID(ofAppAt:)) -> String? {
        if let bundleID = process.bundleID, let companion = companions[bundleID] { return companion }
        if let path = process.executablePath, let appPath = outermostAppPath(path), let owner = bundleIDOfApp(appPath) {
            return owner
        }
        if let bundleID = process.bundleID, let range = bundleID.range(of: ".helper") {
            return String(bundleID[..<range.lowerBound])
        }
        return process.bundleID
    }

    /// `/Applications/Google Chrome.app/Contents/Frameworks/…/Google Chrome Helper.app/Contents/MacOS/…`
    /// → `/Applications/Google Chrome.app`.
    static func outermostAppPath(_ path: String) -> String? {
        var components: [Substring] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: false) {
            components.append(component)
            if component.lowercased().hasSuffix(".app") {
                return components.joined(separator: "/")
            }
        }
        return nil
    }

    static func bundleID(ofAppAt path: String) -> String? {
        Bundle(url: URL(filePath: path, directoryHint: .isDirectory))?.bundleIdentifier
    }

    static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

// MARK: - Écoute d'une propriété Core Audio

/// Appelle `handler` sur `queue` quand une propriété d'un objet Core Audio change (périphérique de sortie par
/// défaut, liste des processus, format d'un tap…). Passe par la fonction C d'écoute plutôt que par la version
/// à bloc : le retrait est ainsi garanti (même fonction, même contexte).
nonisolated final class AudioPropertyListener: Sendable {
    private let objectID: AudioObjectID
    private let address: AudioObjectPropertyAddress
    private let queue: DispatchQueue
    private let handler: @Sendable () -> Void
    private let active = Atomic<Bool>(false)

    private static let proc: AudioObjectPropertyListenerProc = { _, _, _, context in
        guard let context else { return noErr }
        Unmanaged<AudioPropertyListener>.fromOpaque(context).takeUnretainedValue().fire()
        return noErr
    }

    /// Nil si l'écoute n'a pas pu être installée.
    init?(objectID: AudioObjectID, selector: AudioObjectPropertySelector, queue: DispatchQueue, handler: @escaping @Sendable () -> Void) {
        self.objectID = objectID
        address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        self.queue = queue
        self.handler = handler
        var address = address
        let status = AudioObjectAddPropertyListener(objectID, &address, Self.proc, Unmanaged.passUnretained(self).toOpaque())
        guard status == noErr else { return nil }
        active.store(true, ordering: .releasing)
    }

    deinit {
        _ = unregister()
    }

    /// Retire l'écoute ; `handler` n'est plus appelé ensuite. L'objet reste en vie encore une seconde : un appel
    /// de Core Audio déjà en route au moment du retrait ne trouve jamais de mémoire libérée.
    func remove() {
        guard unregister() else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { withExtendedLifetime(self) {} }
    }

    private func unregister() -> Bool {
        guard active.exchange(false, ordering: .acquiringAndReleasing) else { return false }
        var address = address
        AudioObjectRemovePropertyListener(objectID, &address, Self.proc, Unmanaged.passUnretained(self).toOpaque())
        return true
    }

    private func fire() {
        guard active.load(ordering: .acquiring) else { return }
        queue.async { [self] in
            guard active.load(ordering: .acquiring) else { return }
            handler()
        }
    }
}

// MARK: - Redémarrages

/// Quand relancer une source : un léger délai pour regrouper les notifications rapprochées (un branchement de
/// casque en déclenche plusieurs), une attente croissante après un échec, et un frein de 5 s si les vraies
/// reconstructions s'enchaînent (notification de changement en boucle). Une échéance déjà prévue n'est jamais
/// avancée : une simple mise à jour ne court-circuite pas l'attente qui suit un échec.
///
/// Logique pure, utilisée telle quelle par `MicrophoneSource` et `SystemAudioTapSource` (secondes d'horloge hôte).
nonisolated struct RestartScheduler: Equatable, Sendable {
    /// Échecs consécutifs depuis la dernière reconstruction réussie.
    private(set) var failures = 0
    /// Instants des dernières reconstructions réussies.
    private(set) var recentRestarts: [TimeInterval] = []
    /// Échéance de la tentative prévue, nil si rien n'est prévu.
    private(set) var deadline: TimeInterval?

    static let debounce: TimeInterval = 0.3
    static let burstWindow: TimeInterval = 20
    static let burstLimit = 6
    static let burstDelay: TimeInterval = 5
    static let maximumBackoff: TimeInterval = 5

    /// Délai minimal avant la prochaine tentative.
    func nextDelay(now: TimeInterval) -> TimeInterval {
        if failures > 0 {
            return min(Self.maximumBackoff, 0.5 * pow(2, Double(failures - 1)))
        }
        let recent = recentRestarts.filter { now - $0 < Self.burstWindow }
        return recent.count >= Self.burstLimit ? Self.burstDelay : Self.debounce
    }

    /// Prévoit une tentative et renvoie son échéance, jamais plus tôt qu'une échéance déjà prévue.
    mutating func schedule(now: TimeInterval) -> TimeInterval {
        let proposed = now + nextDelay(now: now)
        let chosen = max(deadline ?? proposed, proposed)
        deadline = chosen
        return chosen
    }

    /// La tentative prévue commence.
    mutating func fire() { deadline = nil }

    /// Une vraie reconstruction (moteur recréé, tap reconstruit) a réussi.
    mutating func recordRestart(now: TimeInterval) {
        failures = 0
        recentRestarts = recentRestarts.filter { now - $0 < Self.burstWindow } + [now]
    }

    /// Une mise à jour sans reconstruction a réussi : l'attente après échec s'arrête, sans compter de redémarrage.
    mutating func recordSuccess() { failures = 0 }

    mutating func recordFailure() { failures += 1 }

    /// Pour planifier sur une file : délai restant avant l'échéance.
    static func delay(until deadline: TimeInterval, now: TimeInterval) -> TimeInterval { max(0, deadline - now) }

    static var now: TimeInterval { HostClock.seconds(HostClock.now()) }
}
