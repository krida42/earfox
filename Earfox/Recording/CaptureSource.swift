import Darwin
import Foundation
import Synchronization

/// Une source de son (micro ou son du Mac). Elle livre des blocs mono Float32 horodatés dans un `CaptureRing`,
/// à sa fréquence d'origine (qui peut changer en cours de route : nouveau périphérique).
/// Les implémentations réelles sont `MicrophoneSource` et `SystemAudioTapSource` ; les tests en utilisent de factices.
nonisolated protocol CaptureSource: AnyObject, Sendable {
    var track: RecordingTrack { get }

    /// Démarre la capture. Lève une `RecordingError` claire si la source ne peut pas démarrer.
    /// Ensuite, la source se débrouille seule (changement de périphérique, reconstruction) et signale
    /// ce qui se passe par `events`, depuis n'importe quel thread.
    func start(into ring: CaptureRing, events: @escaping @Sendable (CaptureSourceEvent) -> Void) async throws

    /// Arrête la capture et libère tout. Aucun bloc n'est livré après le retour.
    func stop() async
}

/// Ce qu'une source signale pendant l'enregistrement. Rien de tout cela n'arrête l'enregistrement :
/// les trous sont comblés par du silence (voir `TrackWriter`).
nonisolated enum CaptureSourceEvent: Equatable, Sendable {
    /// La source a redémarré (changement de périphérique d'entrée ou de sortie…).
    case restarted(RecordingTrack)
    /// La source est momentanément muette ; elle réessaie seule.
    case interrupted(RecordingTrack, String)
    /// L'app choisie ne joue pas de son pour l'instant : elle sera enregistrée dès qu'elle en jouera.
    case waitingForApp(String)
    /// L'app attendue joue enfin du son : sa capture a démarré.
    case appPlaying(String)
}

/// Fabrique des sources : réelle par défaut, factice dans les tests.
nonisolated struct CaptureSourceFactory: Sendable {
    var microphone: @Sendable (_ echoCancellation: Bool) -> any CaptureSource
    var systemAudio: @Sendable (_ selection: SystemAudioSelection) -> any CaptureSource
    /// Vrai si un processus capté joue du son en ce moment (pour détecter une autorisation refusée :
    /// le son du Mac reste alors muet, sans erreur).
    var isSystemAudioPlaying: @Sendable (_ selection: SystemAudioSelection) -> Bool

    init(
        microphone: @escaping @Sendable (_ echoCancellation: Bool) -> any CaptureSource,
        systemAudio: @escaping @Sendable (_ selection: SystemAudioSelection) -> any CaptureSource,
        isSystemAudioPlaying: @escaping @Sendable (_ selection: SystemAudioSelection) -> Bool = { _ in false }
    ) {
        self.microphone = microphone
        self.systemAudio = systemAudio
        self.isSystemAudioPlaying = isSystemAudioPlaying
    }

    static let live = CaptureSourceFactory(
        microphone: { MicrophoneSource(echoCancellation: $0) },
        systemAudio: { SystemAudioTapSource(selection: $0) },
        isSystemAudioPlaying: { AudioProcessCatalog.isPlaying($0) }
    )
}

// MARK: - Horloge hôte

/// Heure hôte (`mach_absolute_time`), l'horloge commune aux horodatages du micro et du son du Mac.
nonisolated enum HostClock {
    static let ticksPerSecond: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return 1e9 * Double(info.denom) / Double(info.numer)
    }()

    static func now() -> UInt64 { mach_absolute_time() }

    static func seconds(_ ticks: UInt64) -> Double { Double(ticks) / ticksPerSecond }

    /// `to - from` en secondes, négatif si `to` précède `from`.
    static func seconds(from: UInt64, to: UInt64) -> Double {
        to >= from ? seconds(to - from) : -seconds(from - to)
    }

    static func ticks(_ seconds: Double) -> UInt64 {
        seconds > 0 ? UInt64(seconds * ticksPerSecond) : 0
    }
}

// MARK: - Tampon circulaire

/// Tampon circulaire sans verrou entre un producteur unique (callback audio temps réel) et un consommateur
/// unique (file d'écriture). Mémoire allouée une fois pour toutes : écrire n'alloue rien et ne bloque jamais.
///
/// Deux anneaux : les échantillons, à la suite les uns des autres, et un petit en-tête par bloc (position,
/// longueur, heure hôte, fréquence). Un bloc de 128 échantillons ne prend donc que 128 places. Par défaut :
/// 1 440 000 échantillons (5,8 Mo, 30 s à 48 kHz) et 16 384 en-têtes (43 s avec des blocs de 128 à 48 kHz) :
/// au moins 30 s d'avance possible pour des blocs de 128 à 4 800 échantillons à 48 kHz.
/// Si le consommateur prend trop de retard, le bloc qui ne tient plus est jeté entier et compté ; le trou est
/// ensuite comblé par du silence grâce aux horodatages.
nonisolated final class CaptureRing: @unchecked Sendable {
    /// Un bloc lu par le consommateur. `samples` n'est valable que pendant l'appel à `drain`.
    struct Chunk {
        let hostTime: UInt64
        let sampleRate: Double
        let samples: UnsafeBufferPointer<Float>
    }

    let sampleCapacity: Int
    let recordCapacity: Int

    private let storage: UnsafeMutablePointer<Float>
    private let starts: UnsafeMutablePointer<Int>
    private let counts: UnsafeMutablePointer<Int>
    /// Total cumulé d'échantillons écrits à la fin de chaque bloc (pour libérer la place à la lecture).
    private let ends: UnsafeMutablePointer<Int>
    private let hostTimes: UnsafeMutablePointer<UInt64>
    private let rates: UnsafeMutablePointer<Double>
    /// Blocs publiés (écrit par le producteur seul).
    private let writtenRecords = Atomic<Int>(0)
    /// Échantillons écrits au total (producteur seul).
    private let writtenSamples = Atomic<Int>(0)
    /// Blocs lus et échantillons libérés (écrits par le consommateur seul).
    private let consumedRecords = Atomic<Int>(0)
    private let consumedSamples = Atomic<Int>(0)
    private let dropped = Atomic<Int>(0)

    init(sampleCapacity: Int = 1_440_000, recordCapacity: Int = 16_384) {
        precondition(sampleCapacity > 0 && recordCapacity > 1)
        self.sampleCapacity = sampleCapacity
        self.recordCapacity = recordCapacity
        storage = .allocate(capacity: sampleCapacity)
        storage.initialize(repeating: 0, count: sampleCapacity)
        starts = .allocate(capacity: recordCapacity)
        starts.initialize(repeating: 0, count: recordCapacity)
        counts = .allocate(capacity: recordCapacity)
        counts.initialize(repeating: 0, count: recordCapacity)
        ends = .allocate(capacity: recordCapacity)
        ends.initialize(repeating: 0, count: recordCapacity)
        hostTimes = .allocate(capacity: recordCapacity)
        hostTimes.initialize(repeating: 0, count: recordCapacity)
        rates = .allocate(capacity: recordCapacity)
        rates.initialize(repeating: 0, count: recordCapacity)
        _ = HostClock.ticksPerSecond   // initialisé ici, jamais dans le callback temps réel
    }

    deinit {
        storage.deallocate()
        starts.deallocate()
        counts.deallocate()
        ends.deallocate()
        hostTimes.deallocate()
        rates.deallocate()
    }

    /// Échantillons jetés faute de place depuis la création.
    var droppedFrames: Int { dropped.load(ordering: .relaxed) }

    /// Producteur (un seul à la fois, temps réel possible). `fill(destination, offset, count)` doit écrire
    /// `count` échantillons mono à partir de l'échantillon `offset` du bloc ; il est appelé une ou deux fois
    /// (deux si le bloc passe la fin de l'anneau). Ni allocation ni verrou. Un bloc qui ne tient pas est jeté entier.
    func write(
        frames: Int, sampleRate: Double, hostTime: UInt64,
        fill: (_ destination: UnsafeMutablePointer<Float>, _ offset: Int, _ count: Int) -> Void
    ) {
        guard frames > 0, sampleRate > 0 else { return }
        guard frames <= sampleCapacity else {
            dropped.add(frames, ordering: .relaxed)
            return
        }
        let record = writtenRecords.load(ordering: .relaxed)
        let total = writtenSamples.load(ordering: .relaxed)
        let position = total % sampleCapacity
        let firstPart = min(frames, sampleCapacity - position)
        let neededRecords = firstPart < frames ? 2 : 1
        let freeSamples = sampleCapacity - (total - consumedSamples.load(ordering: .acquiring))
        let freeRecords = recordCapacity - (record - consumedRecords.load(ordering: .acquiring))
        guard frames <= freeSamples, neededRecords <= freeRecords else {
            dropped.add(frames, ordering: .relaxed)
            return
        }
        fill(storage + position, 0, firstPart)
        publish(record: record, start: position, count: firstPart, end: total + firstPart, hostTime: hostTime, sampleRate: sampleRate)
        if firstPart < frames {
            let rest = frames - firstPart
            fill(storage, firstPart, rest)
            publish(
                record: record + 1, start: 0, count: rest, end: total + frames,
                hostTime: hostTime &+ HostClock.ticks(Double(firstPart) / sampleRate), sampleRate: sampleRate
            )
        }
        writtenSamples.store(total + frames, ordering: .relaxed)
    }

    private func publish(record: Int, start: Int, count: Int, end: Int, hostTime: UInt64, sampleRate: Double) {
        let slot = record % recordCapacity
        starts[slot] = start
        counts[slot] = count
        ends[slot] = end
        hostTimes[slot] = hostTime
        rates[slot] = sampleRate
        writtenRecords.store(record + 1, ordering: .releasing)
    }

    /// Producteur : copie un bloc mono déjà prêt.
    func write(_ samples: UnsafeBufferPointer<Float>, sampleRate: Double, hostTime: UInt64) {
        guard let base = samples.baseAddress else { return }
        write(frames: samples.count, sampleRate: sampleRate, hostTime: hostTime) { destination, offset, count in
            destination.update(from: base + offset, count: count)
        }
    }

    /// Consommateur (un seul à la fois) : passe chaque bloc disponible à `body`, dans l'ordre.
    /// Renvoie le nombre de blocs lus.
    @discardableResult
    func drain(_ body: (Chunk) -> Void) -> Int {
        let start = consumedRecords.load(ordering: .relaxed)
        let end = writtenRecords.load(ordering: .acquiring)
        guard end > start else { return 0 }
        for record in start..<end {
            let slot = record % recordCapacity
            body(Chunk(
                hostTime: hostTimes[slot],
                sampleRate: rates[slot],
                samples: UnsafeBufferPointer(start: storage + starts[slot], count: counts[slot])
            ))
        }
        consumedSamples.store(ends[(end - 1) % recordCapacity], ordering: .releasing)
        consumedRecords.store(end, ordering: .releasing)
        return end - start
    }
}
