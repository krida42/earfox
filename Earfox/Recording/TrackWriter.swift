import Foundation
import Synchronization

/// Bilan d'une piste brute à la fin de la capture.
nonisolated struct TrackSummary: Equatable, Sendable {
    var track: RecordingTrack
    /// Heure hôte du premier échantillon reçu ; nil si la source n'a rien livré.
    var firstHostTime: UInt64?
    /// Heure hôte de la fin du dernier bloc reçu.
    var endHostTime: UInt64?
    /// Échantillons écrits à 24 kHz, silences de comblement compris.
    var frames: Int
    /// Trous comblés par du silence (redémarrage de source, tampon plein…).
    var gaps: Int
    var gapDuration: TimeInterval
    /// Échantillons jetés faute de place dans le tampon circulaire.
    var droppedFrames: Int
    /// Vrai si au moins un échantillon non nul a été reçu.
    var hasSignal: Bool

    var duration: TimeInterval { Double(frames) / RecordingFiles.sampleRate }
}

/// Vide un `CaptureRing` sur sa propre file, toutes les 50 ms : comble les trous par du silence (d'après les
/// horodatages), rééchantillonne à 24 kHz, écrit le CAF 16 bits au fur et à mesure et mesure le niveau.
///
/// Toutes les variables d'état sont confinées à `queue`. Le niveau et la présence de signal sont lisibles depuis
/// n'importe quel thread (atomiques).
nonisolated final class TrackWriter: @unchecked Sendable {
    /// Un trou plus court que ça n'est pas comblé : les horodatages successifs d'une même source sont
    /// continus à quelques microsecondes près ; seuls les vrais trous (redémarrage) dépassent ce seuil.
    static let gapThreshold: TimeInterval = 0.1
    static let drainInterval: DispatchTimeInterval = .milliseconds(50)

    let track: RecordingTrack
    let ring: CaptureRing
    let url: URL
    private let queue: DispatchQueue
    private let onFirstSample: @Sendable (UInt64) -> Void
    private let onError: @Sendable (Error) -> Void

    // Confiné à `queue`.
    private var file: CAFWriter?
    private var timer: DispatchSourceTimer?
    private var resampler: StreamResampler?
    private var firstHostTime: UInt64?
    private var nextHostTime: UInt64?
    private var gaps = 0
    private var gapDuration: TimeInterval = 0
    private var pending: [Int16] = []
    private var failed = false

    // Lisibles de partout.
    private let levelBits = Atomic<UInt32>(0)
    private let levelHostTime = Atomic<UInt64>(0)
    private let signal = Atomic<Bool>(false)

    init(
        track: RecordingTrack, ring: CaptureRing, url: URL,
        onFirstSample: @escaping @Sendable (UInt64) -> Void,
        onError: @escaping @Sendable (Error) -> Void
    ) {
        self.track = track
        self.ring = ring
        self.url = url
        self.onFirstSample = onFirstSample
        self.onError = onError
        queue = DispatchQueue(label: "app.earfox.recording.writer.\(track.rawValue)", qos: .userInitiated)
        pending.reserveCapacity(8192)
    }

    /// Crée le CAF et lance le vidage périodique.
    func start() throws {
        try queue.sync {
            file = try CAFWriter(url: url, sampleRate: RecordingFiles.sampleRate)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + Self.drainInterval, repeating: Self.drainInterval, leeway: .milliseconds(10))
            timer.setEventHandler { [weak self] in self?.drain() }
            self.timer = timer
            timer.resume()
        }
    }

    /// Vide ce qui reste, inscrit la taille dans l'en-tête et ferme. Les sources doivent être arrêtées avant.
    func finish() async throws -> TrackSummary {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<TrackSummary, Error>) in
            queue.async {
                continuation.resume(with: Result { try self.finishOnQueue() })
            }
        }
    }

    /// Ferme sans finaliser (abandon ou échec).
    func abort() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.timer?.cancel()
                self.timer = nil
                self.file?.close()
                self.file = nil
                continuation.resume()
            }
        }
    }

    /// Niveau 0…1 du son reçu récemment ; 0 si rien n'est arrivé depuis 0,3 s.
    func currentLevel(now: UInt64 = HostClock.now()) -> Float {
        let updated = levelHostTime.load(ordering: .relaxed)
        guard updated != 0, HostClock.seconds(from: updated, to: now) < 0.3 else { return 0 }
        return Float(bitPattern: levelBits.load(ordering: .relaxed))
    }

    /// Vrai si au moins un échantillon non nul a été reçu.
    var hasSignal: Bool { signal.load(ordering: .relaxed) }

    // MARK: - File d'écriture

    private func finishOnQueue() throws -> TrackSummary {
        timer?.cancel()
        timer = nil
        drain()
        if !failed, let resampler {
            do {
                try resampler.finish { try self.convertAndQueue($0) }
                try flushPending()
            } catch {
                fail(error)
            }
        }
        guard let file, !failed else {
            self.file?.close()
            self.file = nil
            throw RecordingError.writeFailed(String(localized: "écriture de \(url.lastPathComponent) interrompue"))
        }
        do {
            try file.finish()
        } catch {
            throw RecordingError.writeFailed(error.localizedDescription)
        }
        self.file = nil
        return TrackSummary(
            track: track,
            firstHostTime: firstHostTime,
            endHostTime: nextHostTime,
            frames: file.frameCount,
            gaps: gaps,
            gapDuration: gapDuration,
            droppedFrames: ring.droppedFrames,
            hasSignal: hasSignal
        )
    }

    private func drain() {
        guard file != nil, !failed else {
            ring.drain { _ in }   // ne pas laisser le producteur buter sur un tampon plein
            return
        }
        var sumOfSquares: Double = 0
        var sampleCount = 0
        var sawSignal = false
        ring.drain { chunk in
            guard !failed else { return }
            for sample in chunk.samples {
                sumOfSquares += Double(sample * sample)
                if sample != 0 { sawSignal = true }
            }
            sampleCount += chunk.samples.count
            do {
                try process(chunk)
            } catch {
                fail(error)
            }
        }
        do {
            try flushPending()
        } catch {
            fail(error)
        }
        if sampleCount > 0 {
            let level = AudioLevel.normalized(rms: Float((sumOfSquares / Double(sampleCount)).squareRoot()))
            levelBits.store(level.bitPattern, ordering: .relaxed)
            levelHostTime.store(HostClock.now(), ordering: .relaxed)
        }
        if sawSignal { signal.store(true, ordering: .relaxed) }
    }

    private func process(_ chunk: CaptureRing.Chunk) throws {
        guard !chunk.samples.isEmpty else { return }
        if firstHostTime == nil {
            firstHostTime = chunk.hostTime
            onFirstSample(chunk.hostTime)
        }
        // Trou depuis le bloc précédent : on vide le filtre puis on comble par du silence.
        if let expected = nextHostTime, chunk.hostTime > expected {
            let gap = HostClock.seconds(chunk.hostTime - expected)
            if gap >= Self.gapThreshold {
                try resampler?.finish { try self.convertAndQueue($0) }
                try appendSilence(seconds: gap)
                gaps += 1
                gapDuration += gap
            }
        }
        if resampler?.inputRate != chunk.sampleRate {
            try resampler?.finish { try self.convertAndQueue($0) }
            resampler = try StreamResampler(inputRate: chunk.sampleRate, outputRate: RecordingFiles.sampleRate)
        }
        try resampler?.process(chunk.samples) { try self.convertAndQueue($0) }
        nextHostTime = chunk.hostTime &+ HostClock.ticks(Double(chunk.samples.count) / chunk.sampleRate)
    }

    /// Écrit le silence par morceaux d'une seconde : un long trou (app choisie restée muette) ne gonfle pas la mémoire.
    private func appendSilence(seconds: TimeInterval) throws {
        var remaining = Int((seconds * RecordingFiles.sampleRate).rounded())
        while remaining > 0 {
            let count = min(remaining, Int(RecordingFiles.sampleRate))
            pending.append(contentsOf: repeatElement(0, count: count))
            remaining -= count
            try flushPending()
        }
    }

    private func convertAndQueue(_ samples: UnsafeBufferPointer<Float>) throws {
        for sample in samples {
            pending.append(AudioLevel.int16(sample))
        }
        if pending.count >= 24_000 { try flushPending() }
    }

    private func flushPending() throws {
        guard !pending.isEmpty, let file else { return }
        defer { pending.removeAll(keepingCapacity: true) }
        try pending.withUnsafeBufferPointer { try file.append($0) }
    }

    private func fail(_ error: Error) {
        guard !failed else { return }
        failed = true
        pending.removeAll()
        let reported = (error as? RecordingError) ?? RecordingError.writeFailed(error.localizedDescription)
        onError(reported)
    }
}

/// Niveaux et conversions d'échantillons.
nonisolated enum AudioLevel {
    /// Plancher de l'indicateur : en dessous, 0.
    static let floorDecibels: Float = -55

    /// RMS linéaire → 0…1 sur une échelle en décibels (-55 dB → 0, 0 dB → 1).
    static func normalized(rms: Float) -> Float {
        guard rms.isFinite, rms > 0 else { return 0 }
        let decibels = 20 * log10(rms)
        return min(1, max(0, 1 - decibels / floorDecibels))
    }

    /// RMS d'un bloc.
    static func rms(_ samples: UnsafeBufferPointer<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Double = 0
        for sample in samples { sum += Double(sample * sample) }
        return Float((sum / Double(samples.count)).squareRoot())
    }

    @inline(__always)
    static func int16(_ sample: Float) -> Int16 {
        guard sample.isFinite else { return 0 }
        return Int16((min(1, max(-1, sample)) * 32767).rounded())
    }
}
