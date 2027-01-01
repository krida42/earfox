import CoreAudio
import Darwin
import Foundation

/// Le son du Mac, par un « process tap » Core Audio (macOS 14.2+) :
/// 1. `CATapDescription` : tout le son sauf Earfox, ou le mixage des processus d'une app (assistants compris) ;
///    mixage mono, privé, sans couper le son de l'app ;
/// 2. `AudioHardwareCreateProcessTap` ;
/// 3. device agrégé privé qui ne contient que le tap (comme l'exemple d'Apple ; on n'y met pas la sortie :
///    avec des AirPods, ouvrir leur entrée basculerait le casque en qualité « téléphone ») ;
/// 4. IOProc temps réel sur l'agrégat, au format du tap (`kAudioTapPropertyFormat`) : il recopie dans le
///    `CaptureRing`, sans allocation ni verrou ; `TrackWriter` vide le tampon sur sa propre file.
///
/// Reconstruit tout si la sortie par défaut ou le format du tap change ; met à jour la liste des processus quand
/// l'app choisie en lance ou en ferme (Chrome démarre son processus audio au premier son). À l'arrêt, détruit
/// l'IOProc, l'agrégat puis le tap.
///
/// La première capture déclenche la demande d'autorisation « Enregistrement audio du système ». Si elle est
/// refusée, le tap livre du silence sans erreur : `RecordingSession` le détecte et prévient.
nonisolated final class SystemAudioTapSource: CaptureSource, @unchecked Sendable {
    let track = RecordingTrack.system
    let selection: SystemAudioSelection
    private let queue = DispatchQueue(label: "app.earfox.recording.system", qos: .userInitiated)

    private enum Pending: Int, Comparable {
        case refresh, rebuild
        static func < (lhs: Pending, rhs: Pending) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    // Confiné à `queue`.
    private var running = false
    private var ring: CaptureRing?
    private var events: (@Sendable (CaptureSourceEvent) -> Void)?
    private var tap: AudioHardwareTap?
    private var aggregate: AudioHardwareAggregateDevice?
    private var ioProcID: AudioDeviceIOProcID?
    private var tappedProcesses: [AudioObjectID] = []
    private var tapListener: AudioPropertyListener?
    private var systemListeners: [AudioPropertyListener] = []
    private var pendingWork: DispatchWorkItem?
    private var pendingKind: Pending?
    private var scheduler = RestartScheduler()
    private var interrupted = false
    private var announcedWaiting = false

    init(selection: SystemAudioSelection) {
        self.selection = selection
    }

    func start(into ring: CaptureRing, events: @escaping @Sendable (CaptureSourceEvent) -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                self.ring = ring
                self.events = events
                self.running = true
                do {
                    try self.refresh()
                    self.installSystemListeners()
                    continuation.resume()
                } catch {
                    self.running = false
                    self.teardownTap()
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
                self.pendingKind = nil
                self.scheduler.fire()
                for listener in self.systemListeners { listener.remove() }
                self.systemListeners = []
                self.teardownTap()
                self.ring = nil
                self.events = nil
                continuation.resume()
            }
        }
    }

    // MARK: - Construction

    private enum RefreshOutcome { case unchanged, updated, built, waiting }

    /// Met le tap en accord avec les processus à capter : rien à faire, mise à jour de la liste, construction,
    /// ou attente de l'app choisie.
    @discardableResult
    private func refresh() throws -> RefreshOutcome {
        let desired = AudioProcessCatalog.tapProcesses(for: selection)
        if case .app(let bundleID) = selection, desired.isEmpty {
            // L'app ne joue rien (ou n'est pas lancée) : pas de tap, on attend qu'elle apparaisse.
            teardownTap()
            if !announcedWaiting {
                announcedWaiting = true
                events?(.waitingForApp(bundleID))
            }
            return .waiting
        }
        if let tap {
            if desired == tappedProcesses { return .unchanged }
            do {
                let description = try tap.description
                description.processes = desired
                try tap.setDescription(description)
                tappedProcesses = desired
                return .updated
            } catch {
                // Mise à jour refusée : on reconstruit.
            }
        }
        teardownTap()
        let selection = selection
        let built = try Self.buildWithSecondChance(
            selection: selection,
            processes: desired,
            snapshot: { AudioProcessCatalog.tapProcesses(for: selection) },
            build: { try buildTap(processes: $0) }
        )
        guard built else { return try refresh() }   // l'app a disparu entre-temps : on l'attend
        if announcedWaiting, case .app(let bundleID) = selection {
            announcedWaiting = false
            events?(.appPlaying(bundleID))
        }
        return .built
    }

    /// `'nope'` à la création du tap ne veut pas forcément dire « autorisation refusée » : un processus a pu
    /// disparaître entre l'instantané et la création. Seconde chance avec un instantané neuf ; si l'échec persiste,
    /// l'erreur remonte (son message reste prudent). Renvoie faux si l'app choisie n'a plus aucun processus.
    static func buildWithSecondChance(
        selection: SystemAudioSelection,
        processes: [AudioObjectID],
        snapshot: () -> [AudioObjectID],
        build: ([AudioObjectID]) throws -> Void
    ) throws -> Bool {
        do {
            try build(processes)
            return true
        } catch RecordingError.systemAudioDenied {
            let fresh = snapshot()
            if case .app = selection, fresh.isEmpty { return false }
            try build(fresh)
            return true
        }
    }

    private func buildTap(processes: [AudioObjectID]) throws {
        guard let ring else { return }
        let description: CATapDescription
        switch selection {
        case .allApps: description = CATapDescription(monoGlobalTapButExcludeProcesses: processes)
        case .app: description = CATapDescription(monoMixdownOfProcesses: processes)
        }
        description.name = "Earfox"
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .unmuted

        do {
            guard let tap = try AudioHardwareSystem.shared.makeProcessTap(description: description) else {
                throw RecordingError.systemAudioFailed(String(localized: "le système n'a pas créé le tap"))
            }
            self.tap = tap
            tappedProcesses = processes

            let format = try tap.format
            guard format.mFormatID == kAudioFormatLinearPCM,
                  format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  format.mBitsPerChannel == 32,
                  format.mChannelsPerFrame > 0,
                  format.mSampleRate > 0
            else {
                throw RecordingError.systemAudioFailed(String(localized: "format du son du Mac non pris en charge"))
            }

            let aggregateDescription: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Earfox",
                kAudioAggregateDeviceUIDKey: "app.earfox.system-audio.\(UUID().uuidString)",
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceTapListKey: [
                    [
                        kAudioSubTapUIDKey: description.uuid.uuidString,
                        kAudioSubTapDriftCompensationKey: true,
                    ] as [String: Any],
                ],
            ]
            guard let aggregate = try AudioHardwareSystem.shared.makeAggregateDevice(description: aggregateDescription) else {
                throw RecordingError.systemAudioFailed(String(localized: "le système n'a pas créé le périphérique d'enregistrement"))
            }
            self.aggregate = aggregate

            let channels = Int(format.mChannelsPerFrame)
            let interleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
            let sampleRate = format.mSampleRate
            var procID: AudioDeviceIOProcID?
            var status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregate.id, nil) { _, inputData, inputTime, _, _ in
                SystemAudioTapSource.deliver(
                    inputData, time: inputTime, channels: channels, interleaved: interleaved, sampleRate: sampleRate, to: ring
                )
            }
            guard status == noErr, let procID else { throw RecordingPermissions.systemAudioError(status: status) }
            ioProcID = procID
            status = AudioDeviceStart(aggregate.id, procID)
            guard status == noErr else { throw RecordingPermissions.systemAudioError(status: status) }

            tapListener = AudioPropertyListener(objectID: tap.id, selector: kAudioTapPropertyFormat, queue: queue) { [weak self] in
                self?.schedule(.rebuild)
            }
        } catch let error as AudioHardwareError {
            teardownTap()
            throw RecordingPermissions.systemAudioError(status: error.error)
        } catch {
            teardownTap()
            throw error
        }
    }

    /// Détruit dans l'ordre : IOProc, agrégat, tap.
    private func teardownTap() {
        tapListener?.remove()
        tapListener = nil
        if let aggregate {
            if let ioProcID {
                AudioDeviceStop(aggregate.id, ioProcID)
                AudioDeviceDestroyIOProcID(aggregate.id, ioProcID)
            }
            try? AudioHardwareSystem.shared.destroyAggregateDevice(aggregate)
        }
        ioProcID = nil
        aggregate = nil
        if let tap {
            try? AudioHardwareSystem.shared.destroyProcessTap(tap)
        }
        tap = nil
        tappedProcesses = []
    }

    // MARK: - Changements en cours d'enregistrement

    private func installSystemListeners() {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let defaultOutput = AudioPropertyListener(objectID: system, selector: kAudioHardwarePropertyDefaultOutputDevice, queue: queue) { [weak self] in
            self?.schedule(.rebuild)
        }
        let processList = AudioPropertyListener(objectID: system, selector: kAudioHardwarePropertyProcessObjectList, queue: queue) { [weak self] in
            self?.schedule(.refresh)
        }
        systemListeners = [defaultOutput, processList].compactMap { $0 }
    }

    /// Regroupe les changements rapprochés (un branchement de casque en déclenche plusieurs). L'échéance vient de
    /// `RestartScheduler` : jamais avancée, freinée si les reconstructions s'enchaînent, espacée après un échec.
    private func schedule(_ kind: Pending) {
        guard running else { return }
        pendingKind = max(kind, pendingKind ?? kind)
        let now = RestartScheduler.now
        let deadline = scheduler.schedule(now: now)
        pendingWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.performPending() }
        pendingWork = work
        queue.asyncAfter(deadline: .now() + RestartScheduler.delay(until: deadline, now: now), execute: work)
    }

    private func performPending() {
        guard running, let kind = pendingKind else { return }
        pendingWork = nil
        pendingKind = nil
        scheduler.fire()
        let hadTap = tap != nil
        if kind == .rebuild { teardownTap() }
        do {
            let outcome = try refresh()
            // Seule une vraie reconstruction (un tap existant détruit puis recréé) compte pour le frein.
            if outcome == .built && hadTap {
                scheduler.recordRestart(now: RestartScheduler.now)
            } else {
                scheduler.recordSuccess()
            }
            if outcome == .built && (hadTap || interrupted) {
                events?(.restarted(.system))
            }
            interrupted = false
        } catch {
            scheduler.recordFailure()
            if !interrupted {
                interrupted = true
                events?(.interrupted(.system, error.localizedDescription))
            }
            schedule(.rebuild)
        }
    }

    // MARK: - Callback temps réel

    /// Recopie le tampon d'entrée de l'agrégat dans le tampon circulaire, en mono. Ni allocation ni verrou.
    /// Le flux du tap est le dernier de la liste (l'agrégat ne contient que lui en pratique).
    static func deliver(
        _ input: UnsafePointer<AudioBufferList>, time: UnsafePointer<AudioTimeStamp>,
        channels: Int, interleaved: Bool, sampleRate: Double, to ring: CaptureRing
    ) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard buffers.count > 0 else { return }
        let stamp = time.pointee
        let hostTime = stamp.mFlags.contains(.hostTimeValid) ? stamp.mHostTime : mach_absolute_time()
        if interleaved || channels == 1 {
            let buffer = buffers[buffers.count - 1]
            guard let data = buffer.mData else { return }
            let stride = max(1, Int(buffer.mNumberChannels))
            let frames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * stride)
            let samples = data.assumingMemoryBound(to: Float.self)
            ring.write(frames: frames, sampleRate: sampleRate, hostTime: hostTime) { destination, offset, count in
                if stride == 1 {
                    destination.update(from: samples + offset, count: count)
                    return
                }
                let scale = 1 / Float(stride)
                for frame in 0..<count {
                    let base = (offset + frame) * stride
                    var sum: Float = 0
                    for channel in 0..<stride { sum += samples[base + channel] }
                    destination[frame] = sum * scale
                }
            }
        } else {
            let first = max(0, buffers.count - channels)
            let frames = Int(buffers[first].mDataByteSize) / MemoryLayout<Float>.size
            for index in first..<buffers.count where buffers[index].mData == nil { return }
            let scale = 1 / Float(buffers.count - first)
            ring.write(frames: frames, sampleRate: sampleRate, hostTime: hostTime) { destination, offset, count in
                destination.update(repeating: 0, count: count)
                for index in first..<buffers.count {
                    let samples = buffers[index].mData!.assumingMemoryBound(to: Float.self)
                    for frame in 0..<count { destination[frame] += samples[offset + frame] * scale }
                }
            }
        }
    }
}
