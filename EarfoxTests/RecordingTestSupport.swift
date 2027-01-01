import AVFoundation
import Foundation
import Synchronization
@testable import Earfox

// Outils des tests d'enregistrement : sources factices (jamais de vrai micro, jamais de tap, jamais de demande
// d'autorisation), dossiers temporaires uniques, lecture et analyse des fichiers produits.

/// Un morceau de signal livré par une source factice.
nonisolated struct FakeSegment: Sendable {
    /// Début, en secondes d'horloge hôte après la base commune.
    var start: TimeInterval
    var duration: TimeInterval
    var sampleRate: Double
    /// Nil : silence parfait (zéros).
    var frequency: Double?
    var amplitude: Float = 0.5
    /// Dérive simulée de l'horloge du périphérique, en millionièmes : positive, il livre plus d'échantillons
    /// par seconde réelle que sa fréquence nominale.
    var clockPPM: Double = 0

    static func sine(_ frequency: Double, from start: TimeInterval, duration: TimeInterval, rate: Double = 48_000, amplitude: Float = 0.5) -> FakeSegment {
        FakeSegment(start: start, duration: duration, sampleRate: rate, frequency: frequency, amplitude: amplitude)
    }

    static func silence(from start: TimeInterval, duration: TimeInterval, rate: Double = 48_000) -> FakeSegment {
        FakeSegment(start: start, duration: duration, sampleRate: rate, frequency: nil)
    }

    var frameCount: Int { Int((duration * sampleRate).rounded()) }

    func sample(_ index: Int) -> Float {
        guard let frequency else { return 0 }
        return amplitude * Float(sin(2 * Double.pi * frequency * Double(index) / sampleRate))
    }

    /// Heure hôte de l'échantillon `index`.
    func hostTime(_ index: Int, base: UInt64) -> UInt64 {
        base &+ HostClock.ticks(start + Double(index) / (sampleRate * (1 + clockPPM / 1_000_000)))
    }
}

/// Source factice : livre ses segments dans le tampon circulaire, d'un coup (`instant`) ou au rythme réel.
nonisolated final class FakeSource: CaptureSource, @unchecked Sendable {
    enum Pacing: Sendable { case instant, realtime }

    let track: RecordingTrack
    let segments: [FakeSegment]
    let pacing: Pacing
    let base: UInt64
    let startError: RecordingError?
    let eventsAfterDelivery: [CaptureSourceEvent]
    /// Démarrage et arrêt lents, comme un vrai périphérique qui prend son temps.
    let startDelay: Duration
    let stopDelay: Duration
    private let eventSink = Mutex<(@Sendable (CaptureSourceEvent) -> Void)?>(nil)

    private let starts = Atomic<Int>(0)
    private let stops = Atomic<Int>(0)
    var startCount: Int { starts.load(ordering: .relaxed) }
    var stopCount: Int { stops.load(ordering: .relaxed) }
    private let running = Atomic<Bool>(false)
    private let threadDone = DispatchSemaphore(value: 0)
    private let hasThread = Atomic<Bool>(false)

    init(
        _ track: RecordingTrack, segments: [FakeSegment], pacing: Pacing = .instant, base: UInt64,
        startError: RecordingError? = nil, events: [CaptureSourceEvent] = [],
        startDelay: Duration = .zero, stopDelay: Duration = .zero
    ) {
        self.track = track
        self.segments = segments
        self.pacing = pacing
        self.base = base
        self.startError = startError
        eventsAfterDelivery = events
        self.startDelay = startDelay
        self.stopDelay = stopDelay
    }

    /// Signale un événement comme le ferait la vraie source, à la demande du test.
    func emit(_ event: CaptureSourceEvent) {
        eventSink.withLock { $0 }?(event)
    }

    func start(into ring: CaptureRing, events: @escaping @Sendable (CaptureSourceEvent) -> Void) async throws {
        starts.add(1, ordering: .relaxed)
        eventSink.withLock { $0 = events }
        if startDelay > .zero { try? await Task.sleep(for: startDelay) }
        if let startError { throw startError }
        running.store(true, ordering: .releasing)
        switch pacing {
        case .instant:
            for segment in segments { deliver(segment, into: ring, paced: false) }
            for event in eventsAfterDelivery { events(event) }
        case .realtime:
            hasThread.store(true, ordering: .releasing)
            let thread = Thread { [self] in
                for segment in segments where running.load(ordering: .acquiring) {
                    deliver(segment, into: ring, paced: true)
                }
                for event in eventsAfterDelivery { events(event) }
                threadDone.signal()
            }
            thread.start()
        }
    }

    func stop() async {
        stops.add(1, ordering: .relaxed)
        running.store(false, ordering: .releasing)
        eventSink.withLock { $0 = nil }
        if stopDelay > .zero { try? await Task.sleep(for: stopDelay) }
        if hasThread.exchange(false, ordering: .acquiringAndReleasing) {
            let done = threadDone
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async {
                    done.wait()
                    continuation.resume()
                }
            }
        }
    }

    /// Blocs de 10 ms, comme un vrai périphérique.
    private func deliver(_ segment: FakeSegment, into ring: CaptureRing, paced: Bool) {
        let block = max(1, Int(segment.sampleRate / 100))
        var index = 0
        var samples = [Float](repeating: 0, count: block)
        while index < segment.frameCount {
            if paced, !running.load(ordering: .acquiring) { return }
            let count = min(block, segment.frameCount - index)
            for offset in 0..<count { samples[offset] = segment.sample(index + offset) }
            samples.withUnsafeBufferPointer { buffer in
                ring.write(UnsafeBufferPointer(rebasing: buffer[0..<count]), sampleRate: segment.sampleRate, hostTime: segment.hostTime(index, base: base))
            }
            index += count
            if paced { Thread.sleep(forTimeInterval: Double(count) / segment.sampleRate) }
        }
    }
}

/// Retient l'annulation d'écho demandée au micro par la session.
nonisolated final class EchoProbe: Sendable {
    private let value = Mutex<Bool?>(nil)
    func record(_ echo: Bool) { value.withLock { $0 = echo } }
    var requested: Bool? { value.withLock { $0 } }
}

nonisolated enum RecordingTestSupport {
    /// Dossier temporaire unique, jamais dans ~/Library/Application Support/Earfox.
    static func makeTemporaryRoot() -> URL {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "earfox-recording-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        precondition(!root.path.contains("Application Support/Earfox"))
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// `echo` reçoit l'annulation d'écho demandée au micro (0 : non, 1 : oui).
    static func factory(microphone: FakeSource, system: FakeSource? = nil, playing: Bool = false, echo: EchoProbe? = nil) -> CaptureSourceFactory {
        CaptureSourceFactory(
            microphone: { echoCancellation in
                echo?.record(echoCancellation)
                return microphone
            },
            systemAudio: { _ in system ?? FakeSource(.system, segments: [], base: 0) },
            isSystemAudioPlaying: { _ in playing }
        )
    }

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// Lit un fichier audio en mono Float32.
    static func readMono(_ url: URL) throws -> (samples: [Float], rate: Double) {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(max(1, file.length)))!
        try file.read(into: buffer)
        let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        return (samples, file.processingFormat.sampleRate)
    }

    static func duration(_ url: URL) throws -> TimeInterval {
        let file = try AVAudioFile(forReading: url)
        return Double(file.length) / file.fileFormat.sampleRate
    }

    /// RMS entre `from` et `to` secondes.
    static func rms(_ audio: (samples: [Float], rate: Double), from: TimeInterval, to: TimeInterval) -> Float {
        let start = max(0, Int(from * audio.rate))
        let end = min(audio.samples.count, Int(to * audio.rate))
        guard end > start else { return 0 }
        return audio.samples[start..<end].withUnsafeBufferPointer { AudioLevel.rms($0) }
    }

    /// Instant où le son dépasse `threshold` (RMS par fenêtres de 5 ms).
    static func onset(_ audio: (samples: [Float], rate: Double), threshold: Float = 0.05) -> TimeInterval? {
        let window = max(1, Int(audio.rate * 0.005))
        var start = 0
        while start + window <= audio.samples.count {
            let level = audio.samples[start..<start + window].withUnsafeBufferPointer { AudioLevel.rms($0) }
            if level > threshold { return Double(start) / audio.rate }
            start += window
        }
        return nil
    }
}
