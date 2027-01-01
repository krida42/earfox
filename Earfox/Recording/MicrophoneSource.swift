import AVFoundation
import CoreAudio
import Foundation

/// Le micro, par AVAudioEngine (entrée par défaut du système).
///
/// Avec l'annulation d'écho, le traitement de la voix d'Apple (`setVoiceProcessingEnabled`) retire du micro ce que
/// le Mac joue au même moment : sur haut-parleurs, la voix de l'appel n'est pas enregistrée deux fois. Ce
/// traitement baisse d'ordinaire le volume des autres apps pendant qu'on parle : on le règle au minimum
/// (`voiceProcessingOtherAudioDuckingConfiguration`, niveau `.min`, sans atténuation « avancée ») pour ne pas
/// gêner l'écoute de l'appel.
///
/// Changement de périphérique en cours (casque branché ou débranché, autre entrée par défaut) : le moteur
/// s'arrête et prévient (`AVAudioEngineConfigurationChange`) ; on le recrée entièrement et on continue dans le
/// même fichier (le trou est comblé par du silence). Toutes les opérations sur le moteur passent par `queue`.
nonisolated final class MicrophoneSource: CaptureSource, @unchecked Sendable {
    let track = RecordingTrack.microphone
    let echoCancellation: Bool
    private let queue = DispatchQueue(label: "app.earfox.recording.microphone", qos: .userInitiated)

    // Confiné à `queue`.
    private var running = false
    private var ring: CaptureRing?
    private var events: (@Sendable (CaptureSourceEvent) -> Void)?
    private var engine: AVAudioEngine?
    private var engineObserver: NSObjectProtocol?
    private var deviceListeners: [AudioPropertyListener] = []
    private var pendingWork: DispatchWorkItem?
    private var forceRestart = false
    private var scheduler = RestartScheduler()
    private var interrupted = false

    init(echoCancellation: Bool) {
        self.echoCancellation = echoCancellation
    }

    func start(into ring: CaptureRing, events: @escaping @Sendable (CaptureSourceEvent) -> Void) async throws {
        try await RecordingPermissions.ensureMicrophoneAccess()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                self.ring = ring
                self.events = events
                do {
                    try self.startEngine()
                    self.running = true
                    self.installDeviceListeners()
                    continuation.resume()
                } catch {
                    self.teardownEngine()
                    self.ring = nil
                    self.events = nil
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func stop() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.running = false
                self.pendingWork?.cancel()
                self.pendingWork = nil
                self.scheduler.fire()
                for listener in self.deviceListeners { listener.remove() }
                self.deviceListeners = []
                self.teardownEngine()
                self.ring = nil
                self.events = nil
                continuation.resume()
            }
        }
    }

    // MARK: - Moteur

    private func startEngine() throws {
        guard let ring else { return }
        // Mac sans micro (Mac mini, Mac Studio sans casque) : on le dit clairement, sans même créer le moteur
        // ni activer le traitement de la voix. Simple lecture d'une propriété, aucune autorisation en jeu.
        try Self.requireInputDevice(Self.defaultInputDeviceID())
        let engine = AVAudioEngine()
        let input = engine.inputNode
        if echoCancellation {
            do {
                try input.setVoiceProcessingEnabled(true)
            } catch {
                throw RecordingError.microphoneFailed(String(localized: "annulation d'écho indisponible (\(error.localizedDescription))"))
            }
            input.voiceProcessingOtherAudioDuckingConfiguration = AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                enableAdvancedDucking: false, duckingLevel: .min
            )
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw RecordingError.noMicrophone }

        // Avec le traitement de la voix, le canal 0 porte la voix traitée ; sans, on moyenne les canaux.
        let firstChannelOnly = echoCancellation
        input.installTap(onBus: 0, bufferSize: 2048, format: nil) { buffer, when in
            MicrophoneSource.deliver(buffer, at: when, firstChannelOnly: firstChannelOnly, to: ring)
        }
        if echoCancellation {
            // Le traitement de la voix fait tourner entrée et sortie ensemble : la sortie doit être reliée
            // (le mixeur principal, vide, joue du silence).
            _ = engine.mainMixerNode
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw RecordingError.microphoneFailed(error.localizedDescription)
        }
        self.engine = engine
        engineObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.schedule(force: false) }
        }
    }

    private func teardownEngine() {
        if let engineObserver { NotificationCenter.default.removeObserver(engineObserver) }
        engineObserver = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
    }

    // MARK: - Changements de périphérique

    private func installDeviceListeners() {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var selectors = [kAudioHardwarePropertyDefaultInputDevice]
        // L'annulation d'écho s'appuie sur la sortie : un changement de sortie la concerne aussi.
        if echoCancellation { selectors.append(kAudioHardwarePropertyDefaultOutputDevice) }
        deviceListeners = selectors.compactMap { selector in
            AudioPropertyListener(objectID: system, selector: selector, queue: queue) { [weak self] in
                self?.schedule(force: true)
            }
        }
    }

    /// `force` : changement de périphérique par défaut, on recrée le moteur même s'il tourne encore.
    /// Sinon (notification du moteur), seulement s'il s'est arrêté. L'échéance vient de `RestartScheduler` :
    /// jamais avancée, freinée si les redémarrages s'enchaînent, espacée après un échec.
    private func schedule(force: Bool) {
        guard running else { return }
        forceRestart = forceRestart || force
        let now = RestartScheduler.now
        let deadline = scheduler.schedule(now: now)
        pendingWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.restart() }
        pendingWork = work
        queue.asyncAfter(deadline: .now() + RestartScheduler.delay(until: deadline, now: now), execute: work)
    }

    private func restart() {
        guard running else { return }
        pendingWork = nil
        scheduler.fire()
        let force = forceRestart
        forceRestart = false
        if !force, let engine, engine.isRunning { return }   // notification sans conséquence
        teardownEngine()
        do {
            try startEngine()
            scheduler.recordRestart(now: RestartScheduler.now)
            interrupted = false
            events?(.restarted(.microphone))
        } catch {
            scheduler.recordFailure()
            if !interrupted {
                interrupted = true
                events?(.interrupted(.microphone, error.localizedDescription))
            }
            schedule(force: true)
        }
    }

    // MARK: - Périphérique d'entrée

    /// Entrée par défaut du système (lecture seule), nil s'il n'y en a pas.
    static func defaultInputDeviceID() -> AudioObjectID? {
        guard let device = try? AudioHardwareSystem.shared.defaultInputDevice else { return nil }
        return device.id == AudioObjectID(kAudioObjectUnknown) ? nil : device.id
    }

    static func requireInputDevice(_ device: AudioObjectID?) throws {
        guard let device, device != AudioObjectID(kAudioObjectUnknown) else { throw RecordingError.noMicrophone }
    }

    // MARK: - Tampons

    /// Appelé par AVAudioEngine sur son propre thread : recopie en mono dans le tampon circulaire.
    static func deliver(_ buffer: AVAudioPCMBuffer, at when: AVAudioTime, firstChannelOnly: Bool, to ring: CaptureRing) {
        guard let channels = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        let sampleRate = buffer.format.sampleRate
        guard frames > 0, channelCount > 0, sampleRate > 0 else { return }
        let hostTime = when.isHostTimeValid
            ? when.hostTime
            : HostClock.now() &- HostClock.ticks(Double(frames) / sampleRate)
        let stride = buffer.stride
        let interleaved = buffer.format.isInterleaved
        let used = firstChannelOnly ? 1 : channelCount
        let scale = 1 / Float(used)
        ring.write(frames: frames, sampleRate: sampleRate, hostTime: hostTime) { destination, offset, count in
            if used == 1 && stride == 1 {
                destination.update(from: channels[0] + offset, count: count)
                return
            }
            for frame in 0..<count {
                var sum: Float = 0
                for channel in 0..<used {
                    // Désentrelacé : un pointeur par canal. Entrelacé : un seul pointeur, pas de `stride`.
                    sum += interleaved
                        ? channels[0][(offset + frame) * stride + channel]
                        : channels[channel][(offset + frame) * stride]
                }
                destination[frame] = sum * scale
            }
        }
    }
}
