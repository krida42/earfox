import Foundation
import Observation

/// Délais de la session (réglables pour les tests).
nonisolated struct RecordingTiming: Equatable, Sendable {
    /// Première vérification d'un son du Mac parfaitement muet.
    var silentSystemAudioFirstCheck: TimeInterval = 6
    /// Écart minimal entre les deux vérifications positives qui déclenchent l'avertissement.
    var silentSystemAudioConfirmation: TimeInterval = 10

    static let standard = RecordingTiming()
}

/// Une session d'enregistrement : démarre les sources, écrit les pistes brutes au fur et à mesure, publie l'état
/// et les niveaux pour l'interface, puis encode et mixe à l'arrêt. Une session peut enchaîner plusieurs
/// enregistrements, l'un après l'autre.
///
/// Pistes : voir `RecordingFiles`. Les deux sources ne démarrent pas au même instant : l'heure hôte du premier
/// tampon de chacune est notée dans `capture.json`, et la piste la plus tardive reçoit du silence en tête à
/// l'encodage, si bien que les horodatages des deux pistes et du mixage coïncident. Un trou en cours de route
/// (périphérique changé, source reconstruite) est comblé par du silence sur le moment. La dérive d'horloge entre
/// micro et sortie est corrigée à l'arrêt (`DriftCorrectionPolicy`).
///
/// Pendant l'enregistrement et l'encodage, le Mac ne se met pas en veille et l'app n'est pas mise en sommeil
/// (App Nap).
@Observable
final class RecordingSession {
    private(set) var state: RecordingState = .idle
    /// Réglages de l'enregistrement en cours (ou du dernier).
    private(set) var configuration: RecordingConfiguration?
    /// Dossier de l'enregistrement en cours (ou du dernier).
    private(set) var folder: URL?
    /// Temps écoulé depuis le début de l'enregistrement, mis à jour ~15 fois par seconde.
    private(set) var elapsed: TimeInterval = 0
    /// Niveaux 0…1 (échelle en dB), ~15 fois par seconde.
    private(set) var microphoneLevel: Float = 0
    private(set) var systemLevel: Float = 0
    /// Avertissement non bloquant à afficher (micro reconnecté, son du Mac muet…) ; nil sinon.
    private(set) var notice: String?

    /// Fréquence de rafraîchissement des niveaux et du temps écoulé.
    static let meterInterval: Duration = .milliseconds(66)

    /// Message quand le son du Mac reste parfaitement muet alors qu'une app captée joue : formulé comme un doute,
    /// car un flux ouvert qui ne joue que du silence donne le même résultat.
    static var silentSystemAudioNotice: String {
        String(localized: "Le son du Mac reste muet alors qu'une app semble jouer. Si c'est inattendu, Earfox n'a peut-être pas accès à l'audio du système : vérifie dans Réglages Système › Confidentialité et sécurité › Enregistrement de l'écran et de l'audio système (rubrique « Audio du système uniquement »).")
    }

    private enum NoticeKind {
        case microphoneRestarted, systemRestarted, microphoneInterrupted, systemInterrupted
        case waitingForApp, systemAudioSilent
    }

    @ObservationIgnored private let factory: CaptureSourceFactory
    @ObservationIgnored private let driftPolicy: DriftCorrectionPolicy
    @ObservationIgnored private let timing: RecordingTiming
    @ObservationIgnored private var sources: [any CaptureSource] = []
    @ObservationIgnored private var writers: [RecordingTrack: TrackWriter] = [:]
    @ObservationIgnored private var manifestFile: CaptureManifestFile?
    @ObservationIgnored private var meterTask: Task<Void, Never>?
    @ObservationIgnored private var startInstant: ContinuousClock.Instant?
    @ObservationIgnored private var createdFolder = false
    /// Change à chaque démarrage ou abandon : un démarrage dépassé par un `cancel()` s'arrête de lui-même, et un
    /// rangement en retard ne touche pas à l'enregistrement suivant.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var noticeKind: NoticeKind?
    @ObservationIgnored private var silentCheckPending = false
    @ObservationIgnored private var nextSilentCheck: TimeInterval = 0
    /// Moment (temps écoulé) de la première vérification positive « muet alors qu'une app joue ».
    @ObservationIgnored private var firstSilentPositive: TimeInterval?
    /// Empêche la veille et App Nap pendant l'enregistrement.
    @ObservationIgnored private var activity: NSObjectProtocol?

    init(sources: CaptureSourceFactory = .live, driftPolicy: DriftCorrectionPolicy = .standard, timing: RecordingTiming = .standard) {
        factory = sources
        self.driftPolicy = driftPolicy
        self.timing = timing
    }

    var isRecording: Bool { state == .recording }

    /// Vrai tant que la session empêche la mise en veille (enregistrement ou encodage en cours).
    var isPreventingSleep: Bool { activity != nil }

    // MARK: - Démarrage

    /// Démarre un enregistrement dans `folder` (créé au besoin, vide). Demande l'autorisation du micro si elle ne
    /// l'a jamais été. Lève une `RecordingError` claire si une source ne peut pas démarrer ; rien n'est alors laissé
    /// dans le dossier.
    func start(configuration: RecordingConfiguration, into folder: URL) async throws {
        guard !state.isActive else { throw RecordingError.alreadyRecording }
        let fm = FileManager.default
        let busy = [RecordingFiles.mix, RecordingFiles.manifest] + RecordingTrack.allCases.map(\.captureFileName)
        if busy.contains(where: { fm.fileExists(atPath: folder.appending(path: $0).path) }) {
            throw RecordingError.folderNotEmpty
        }

        generation += 1
        let generation = generation
        state = .preparing
        self.configuration = configuration
        self.folder = folder
        elapsed = 0
        microphoneLevel = 0
        systemLevel = 0
        setNotice(nil)
        silentCheckPending = false
        firstSilentPositive = nil
        nextSilentCheck = timing.silentSystemAudioFirstCheck
        beginActivity()

        do {
            createdFolder = !fm.fileExists(atPath: folder.path)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let manifestFile = try CaptureManifestFile(
                url: folder.appending(path: RecordingFiles.manifest),
                manifest: CaptureManifest(startedAt: .now, configuration: configuration, processID: getpid())
            )
            self.manifestFile = manifestFile

            for track in configuration.tracks {
                let writer = TrackWriter(
                    track: track,
                    ring: CaptureRing(),
                    url: folder.appending(path: track.captureFileName),
                    onFirstSample: { manifestFile.setFirstHostTime($0, for: track) },
                    onError: { [weak self] error in
                        Task { @MainActor in self?.writerFailed(error, generation: generation) }
                    }
                )
                try writer.start()
                writers[track] = writer
            }

            // Le micro d'abord : Earfox existe alors pour Core Audio et le tap « tout le son » peut l'exclure.
            let events: @Sendable (CaptureSourceEvent) -> Void = { [weak self] event in
                Task { @MainActor in self?.handle(event, generation: generation) }
            }
            var plan: [(RecordingTrack, any CaptureSource)] = [
                (.microphone, factory.microphone(configuration.effectiveEchoCancellation)),
            ]
            if configuration.mode == .call {
                plan.append((.system, factory.systemAudio(configuration.systemAudio)))
            }
            for (track, source) in plan {
                guard let writer = writers[track] else { continue }
                sources.append(source)
                do {
                    try await source.start(into: writer.ring, events: events)
                } catch {
                    if generation != self.generation { await source.stop() }
                    throw error
                }
                // `cancel()` est passé pendant le démarrage : il a tout rangé, sauf cette source qui finissait de démarrer.
                guard generation == self.generation else {
                    await source.stop()
                    throw CancellationError()
                }
            }
        } catch {
            guard generation == self.generation else { throw CancellationError() }
            await finishTearDown(detach(), deleteFiles: true)
            guard generation == self.generation else { throw error }
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            state = .failed(message)
            throw error
        }

        startInstant = .now
        state = .recording
        startMeters(generation: generation)
    }

    // MARK: - Arrêt

    /// Arrête, vide les tampons, encode les pistes en AAC et le mixage, supprime les CAF. Renvoie les pistes.
    /// En cas d'échec de l'encodage, les CAF sont gardés (`RecordingRecovery` pourra les reprendre). Si rien n'a
    /// été enregistré, tout est rangé.
    @discardableResult
    func stop() async throws -> RecordedTracks {
        guard state == .recording, let folder, let manifestFile else { throw RecordingError.notRecording }
        state = .stopping
        meterTask?.cancel()
        meterTask = nil
        let generation = generation
        let createdFolder = createdFolder
        defer { endActivity() }

        for source in sources { await source.stop() }
        sources = []
        var summaries: [RecordingTrack: TrackSummary] = [:]
        var writeError: Error?
        for (track, writer) in writers {
            do {
                summaries[track] = try await writer.finish()
            } catch {
                writeError = writeError ?? error
            }
        }
        writers = [:]
        microphoneLevel = 0
        systemLevel = 0

        do {
            if let writeError { throw writeError }
            let manifest = manifestFile.manifest
            let policy = driftPolicy
            let tracks = try await Task.detached(priority: .userInitiated) {
                try RecordingFinalizer.finalize(folder: folder, manifest: manifest, summaries: summaries, policy: policy)
            }.value
            guard generation == self.generation else { throw CancellationError() }
            self.manifestFile = nil
            state = .finished(tracks)
            return tracks
        } catch {
            self.manifestFile = nil
            if (error as? RecordingError) == .nothingRecorded, createdFolder {
                // La capture est déjà rangée ; le dossier créé pour l'occasion part s'il est vide.
                RecordingRecovery.removeIfEmpty(folder)
            }
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            state = .failed(message)
            throw error
        }
    }

    // MARK: - Abandon

    /// Arrête et jette tout : fichiers de capture, pistes partielles, et le dossier s'il a été créé pour l'occasion
    /// et qu'il est vide. Possible aussi après un échec, pour jeter les fichiers gardés.
    func cancel() async {
        switch state {
        case .preparing, .recording, .failed: break
        case .idle, .stopping, .finished: return
        }
        generation += 1
        let generation = generation
        await finishTearDown(detach(), deleteFiles: true)
        if generation == self.generation { state = .idle }
    }

    // MARK: - Interne

    /// Ce qu'un rangement doit arrêter et supprimer, relevé d'un coup.
    private struct Detached {
        let generation: Int
        let folder: URL?
        let createdFolder: Bool
        let sources: [any CaptureSource]
        let writers: [TrackWriter]
    }

    /// Partie immédiate du rangement : relève sources, écritures et dossier, les détache de la session, coupe les
    /// niveaux et rend la veille possible. Un nouvel enregistrement peut ensuite démarrer sans rien partager.
    private func detach() -> Detached {
        meterTask?.cancel()
        meterTask = nil
        let detached = Detached(
            generation: generation, folder: folder, createdFolder: createdFolder,
            sources: sources, writers: Array(writers.values)
        )
        sources = []
        writers = [:]
        manifestFile = nil
        microphoneLevel = 0
        systemLevel = 0
        endActivity()
        return detached
    }

    /// Partie différée : arrête ce qui a été détaché puis, si demandé, supprime les fichiers de capture (CAF
    /// d'abord, puis `capture.json`) et le dossier créé pour l'occasion s'il est vide. Si un nouvel
    /// enregistrement a démarré entre-temps dans le même dossier, ses fichiers ne sont pas touchés.
    private func finishTearDown(_ detached: Detached, deleteFiles: Bool) async {
        for source in detached.sources { await source.stop() }
        for writer in detached.writers { await writer.abort() }
        guard deleteFiles, let folder = detached.folder else { return }
        if detached.generation != generation, self.folder == folder { return }
        RecordingFinalizer.discardCapture(in: folder)
        if detached.createdFolder { RecordingRecovery.removeIfEmpty(folder) }
    }

    private func beginActivity() {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: String(localized: "Enregistrement en cours")
        )
    }

    private func endActivity() {
        guard let activity else { return }
        ProcessInfo.processInfo.endActivity(activity)
        self.activity = nil
    }

    private func setNotice(_ kind: NoticeKind?, _ text: String? = nil) {
        noticeKind = kind
        notice = kind == nil ? nil : text
    }

    private func startMeters(generation: Int) {
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: RecordingSession.meterInterval)
                guard let self, self.generation == generation, self.state == .recording else { return }
                self.updateMeters()
            }
        }
    }

    private func updateMeters() {
        if let startInstant {
            let elapsed = ContinuousClock.now - startInstant
            self.elapsed = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        }
        microphoneLevel = writers[.microphone]?.currentLevel() ?? 0
        systemLevel = writers[.system]?.currentLevel() ?? 0
        if writers[.system]?.hasSignal == true {
            // Le son du Mac arrive : les avertissements qui en doutaient n'ont plus lieu d'être.
            if noticeKind == .systemAudioSilent || noticeKind == .waitingForApp { setNotice(nil) }
        } else {
            checkSilentSystemAudio()
        }
    }

    /// Autorisation « audio du système » refusée : le tap livre un silence parfait, sans erreur. Mais un flux
    /// ouvert qui ne joue que du silence donne le même résultat. On ne prévient donc qu'après deux vérifications
    /// positives (muet alors qu'une app captée joue) espacées d'au moins `silentSystemAudioConfirmation`.
    private func checkSilentSystemAudio() {
        guard noticeKind != .systemAudioSilent, !silentCheckPending,
              let configuration, configuration.mode == .call,
              let writer = writers[.system], !writer.hasSignal,
              elapsed >= nextSilentCheck
        else { return }
        silentCheckPending = true
        let factory = factory
        let selection = configuration.systemAudio
        let generation = generation
        Task { [weak self] in
            let playing = await Task.detached { factory.isSystemAudioPlaying(selection) }.value
            guard let self, self.generation == generation, self.state == .recording else { return }
            self.silentCheckPending = false
            guard let writer = self.writers[.system], !writer.hasSignal else { return }
            guard playing else {
                // Rien ne joue : rien d'anormal. On recommence à zéro un peu plus tard.
                self.firstSilentPositive = nil
                self.nextSilentCheck = self.elapsed + self.timing.silentSystemAudioFirstCheck
                return
            }
            if let first = self.firstSilentPositive, self.elapsed - first >= self.timing.silentSystemAudioConfirmation {
                self.setNotice(.systemAudioSilent, Self.silentSystemAudioNotice)
            } else {
                let first = self.firstSilentPositive ?? self.elapsed
                self.firstSilentPositive = first
                self.nextSilentCheck = first + self.timing.silentSystemAudioConfirmation
            }
        }
    }

    private func handle(_ event: CaptureSourceEvent, generation: Int) {
        guard generation == self.generation, state.isActive else { return }
        switch event {
        case .restarted(.microphone):
            setNotice(.microphoneRestarted, String(localized: "Micro reconnecté : l'enregistrement continue."))
        case .restarted(.system):
            setNotice(.systemRestarted, String(localized: "Son du Mac reconnecté : l'enregistrement continue."))
        case .interrupted(.microphone, let detail):
            setNotice(.microphoneInterrupted, String(localized: "Micro momentanément indisponible (\(detail)). Nouvelle tentative…"))
        case .interrupted(.system, let detail):
            setNotice(.systemInterrupted, String(localized: "Son du Mac momentanément indisponible (\(detail)). Nouvelle tentative…"))
        case .waitingForApp(let bundleID):
            let name = AudibleApps.app(bundleID: bundleID)?.name ?? bundleID
            setNotice(.waitingForApp, String(localized: "\(name) ne joue pas de son pour l'instant : Earfox l'enregistrera dès qu'il en jouera."))
        case .appPlaying:
            if noticeKind == .waitingForApp { setNotice(nil) }
        }
    }

    /// Écriture impossible (disque plein…) : on arrête tout et on garde ce qui est déjà sur le disque.
    private func writerFailed(_ error: Error, generation: Int) {
        guard generation == self.generation, state == .recording || state == .preparing else { return }
        self.generation += 1
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        state = .failed(message)
        let detached = detach()
        Task { await finishTearDown(detached, deleteFiles: false) }
    }
}
