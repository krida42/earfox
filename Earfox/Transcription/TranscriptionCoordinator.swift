import AVFoundation
import Foundation
import Observation

/// Lance et suit les transcriptions. Fait le lien entre la bibliothèque et les moteurs.
/// Les transcriptions locales passent une par une (16 Go de RAM) ; celles en ligne restent en parallèle.
///
/// Un appel enregistré (micro + son du Mac, `Recording.Origin.call`) est transcrit piste par piste avec le même
/// moteur : l'une après l'autre en local, en même temps en ligne. Les deux résultats sont fusionnés par
/// `CallTranscriptMerger` (voix jamais mélangées, écho retiré). Un import ou une réunion en présentiel se
/// transcrit d'un bloc, sur `audio.*`.
@Observable
final class TranscriptionCoordinator {
    /// Avancement des transcriptions en cours, par enregistrement. Pour un appel, avancement d'ensemble :
    /// la piste 1 sur 2 occupe la première moitié (voir `MultiTrackProgress`).
    private(set) var progress: [UUID: TranscriptionProgress] = [:]

    private let store: LibraryStore
    private let engines: EngineRegistry
    /// Termes envoyés au moteur (mots clés) avec ceux choisis pour la transcription.
    private let glossary: GlossaryStore?
    /// Relance la relecture quand une nouvelle transcription est enregistrée.
    private let reviewer: ReviewCoordinator?
    /// Met de côté la mise en forme quand une nouvelle transcription est enregistrée (branché par l'app).
    @ObservationIgnored weak var formatter: FormattingCoordinator?
    /// Fabrique les moteurs (remplacée dans les tests).
    @ObservationIgnored private let makeEngine: (String) async throws -> any TranscriptionEngine
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var tokens: [UUID: UUID] = [:]
    @ObservationIgnored private var engineIDs: [UUID: String] = [:]
    /// Avancement de chaque piste des appels en cours de transcription.
    @ObservationIgnored private var trackProgress: [UUID: MultiTrackProgress] = [:]
    /// Prénom de l'utilisateur (SPEC « Toi »), lu à la fin de chaque transcription d'appel.
    @ObservationIgnored private let userFirstName: () -> String?
    /// Secondes de parole estimées d'une piste (ordre des pistes quand la langue est en Auto). Remplacée dans les tests.
    @ObservationIgnored private let speechEstimate: @Sendable (URL) async -> TimeInterval?
    /// Transcriptions locales lancées (en cours ou en attente) ; bloque la suppression des modèles.
    private var localRuns = 0 {
        didSet { engines.models.isInUse = localRuns > 0 }
    }

    // File des transcriptions locales : une seule à la fois.
    @ObservationIgnored private var localSlotBusy = false
    @ObservationIgnored private var localSlotHolder: UUID?
    @ObservationIgnored private var localWaiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(
        store: LibraryStore,
        engines: EngineRegistry,
        glossary: GlossaryStore? = nil,
        reviewer: ReviewCoordinator? = nil,
        engineFactory: ((String) async throws -> any TranscriptionEngine)? = nil,
        userFirstName: (() -> String?)? = nil,
        speechEstimate: (@Sendable (URL) async -> TimeInterval?)? = nil
    ) {
        self.store = store
        self.engines = engines
        self.glossary = glossary
        self.reviewer = reviewer
        makeEngine = engineFactory ?? { [engines] id in try await engines.makeEngine(id) }
        self.userFirstName = userFirstName ?? { UserSettings.firstName(in: .standard) }
        self.speechEstimate = speechEstimate ?? { url in
            await Task.detached(priority: .utility) { TrackSpeechEstimate.activeSeconds(in: url) }.value
        }
        // Jamais depuis l'app hôte des tests ni à côté d'une autre instance : leurs envois en cours passent
        // aussi par le dossier temporaire.
        if AppRuntime.mayCleanSharedFolders { MultipartBody.purgeLeftovers() }
    }

    func isRunning(_ recordingID: UUID) -> Bool { tasks[recordingID] != nil }

    /// Transcriptions en cours (ou en attente de leur tour), pour prévenir avant de quitter.
    var runningRecordingIDs: [UUID] { Array(tasks.keys) }

    /// Vrai si la transcription en cours de cet enregistrement passe par un service en ligne (payant) :
    /// la perdre, c'est peut-être perdre un résultat déjà facturé.
    func isRunningOnline(_ recordingID: UUID) -> Bool {
        guard tasks[recordingID] != nil, let engineID = engineIDs[recordingID] else { return false }
        return engineID != EngineRegistry.localWhisperID && engineID != Self.resumeEngineID
    }

    func start(_ recordingID: UUID, engineID: String, options: TranscriptionOptions = .init()) {
        launch(recordingID, engineID: engineID, options: options, resumingOrphan: false)
    }

    /// « Reprendre » : enregistre la transcription retrouvée (`LibraryStore.loadOrphanTranscript`), terminée et
    /// peut-être payée mais jamais mise en place (plantage, disque plein), sans rien envoyer à un moteur.
    func resumeOrphan(_ recordingID: UUID) {
        launch(recordingID, engineID: Self.resumeEngineID, options: .init(), resumingOrphan: true)
    }

    /// Pseudo-moteur d'une reprise (`resumeOrphan`) : ni local, ni en ligne.
    nonisolated static let resumeEngineID = "earfox.resume"

    private func launch(_ recordingID: UUID, engineID: String, options: TranscriptionOptions, resumingOrphan: Bool) {
        guard tasks[recordingID] == nil, let recording = store.recording(recordingID) else { return }
        // Le glossaire part au moteur avec les mots clés. Le contexte de l'enregistrement, lui, ne va qu'au LLM
        // de relecture : aucun moteur n'a de champ pour ça.
        var options = options
        options.keyterms = Self.engineKeyterms(
            options.keyterms,
            glossary: glossary?.entriesByRecency.map(\.term) ?? [],
            engineID: engineID
        )
        let source = transcriptionSource(for: recording)
        let isCall: Bool = if case .tracks = source { true } else { false }
        let token = UUID()
        let isLocal = engineID == EngineRegistry.localWhisperID
        tokens[recordingID] = token
        engineIDs[recordingID] = engineID

        store.modify(recordingID) {
            $0.status = .transcribing
            $0.lastError = nil
        }
        progress[recordingID] = TranscriptionProgress(.preparing)
        if isLocal { localRuns += 1 }

        tasks[recordingID] = Task { [weak self] in
            guard let self else { return }
            // 1. Une transcription déjà faite (et peut-être payée) qui n'a pas pu être enregistrée est reprise au
            // lieu de repayer : demandée (« Reprendre »), ou retrouvée par un nouvel essai avec le même moteur.
            let orphan = await store.loadOrphanTranscript(for: recordingID)
            var adopted: LibraryStore.OrphanTranscript?
            if let orphan {
                if resumingOrphan {
                    adopted = orphan
                } else if Self.canReuse(orphan.transcript, engineID: engineID, options: options) {
                    // Appel : des pistes gardées par l'essai précédent se refusionnent exactement et sans frais.
                    let tracksKept = isCall ? await hasReusableTracks(recordingID, source: source, engineID: engineID, options: options) : false
                    if !tracksKept { adopted = orphan }
                }
            }
            if resumingOrphan, adopted == nil {
                finish(recordingID, token: token, error: TranscriptionError.nothingToResume)
                return
            }

            var transcript: Transcript?
            /// Voix de chaque piste, pour un appel.
            var call: CallTranscriptMerger.Merged?
            if let adopted {
                transcript = adopted.transcript
            } else {
                if isLocal {
                    guard await acquireLocalSlot(for: recordingID) else {
                        finish(recordingID, token: token, error: CancellationError())
                        return
                    }
                    progress[recordingID] = TranscriptionProgress(.preparing)
                }
                do {
                    // La clé d'un moteur en ligne est lue ici, hors du fil principal.
                    let engine = try await makeEngine(engineID)
                    switch source {
                    case .single(let audioURL):
                        transcript = try await engine.transcribe(audioURL: audioURL, options: options) { [weak self] update in
                            Task { @MainActor in
                                guard let self, self.tokens[recordingID] == token else { return }
                                // Les mises à jour arrivent de plusieurs threads : on ne fait jamais reculer l'affichage.
                                guard update.canReplace(self.progress[recordingID]) else { return }
                                self.progress[recordingID] = update
                            }
                        }
                    case .tracks(let tracks):
                        let result = try await transcribeCall(
                            recordingID, token: token, engine: engine,
                            tracks: tracks, options: options, isLocal: isLocal
                        )
                        transcript = result.transcript
                        call = result.merged
                    }
                } catch {
                    finish(recordingID, token: token, error: error)
                    return
                }
            }
            // Résultat reçu (et peut-être facturé) : on le garde même si l'annulation arrive maintenant.
            guard let transcript else {
                finish(recordingID, token: token, error: TranscriptionError.emptyTranscript)
                return
            }
            do {
                // Une transcription faite seulement de passages non transcrits est gardée, avec ses repères.
                guard transcript.hasContent else { throw TranscriptionError.emptyTranscript }
                // Enregistrement mis à la Corbeille pendant la transcription : rien à écrire.
                guard let current = store.recording(recordingID) else {
                    finish(recordingID, token: token, error: nil)
                    return
                }
                // Appel : voix du micro d'abord, puis celles de l'appel, dans l'ordre des numéros.
                var speakers = call.map(CallTranscriptMerger.makeSpeakers)
                    ?? (isCall ? Self.callSpeakers(for: transcript) : TranscriptBuilder.makeSpeakers(for: transcript))
                // Retranscription : l'ancienne version, pour reporter les noms des speakers et les décisions de
                // relecture.
                let previous = store.hasRawTranscript(recordingID) ? await store.loadRawTranscript(for: recordingID) : nil
                if previous != nil { _ = await store.loadReview(for: recordingID) }
                // Les noms donnés aux speakers sont reportés quand les voix correspondent.
                if current.speakers.contains(where: \.isNamed), let previous {
                    speakers = TranscriptBuilder.carryOverNames(
                        from: previous,
                        previousSpeakers: current.speakers,
                        to: transcript,
                        speakers: speakers
                    )
                }
                // « Toi » : la seule voix du micro reçoit le prénom, sans écraser un nom repris.
                if let call {
                    speakers = CallTranscriptMerger.suggestingUserName(
                        userFirstName(),
                        microphoneSpeakerIDs: call.microphoneSpeakerIDs,
                        in: speakers
                    )
                }
                // L'enregistrement a pu partir à la Corbeille pendant le chargement de l'ancien brut.
                guard store.recording(recordingID) != nil else {
                    finish(recordingID, token: token, error: nil)
                    return
                }
                // Décisions de relecture reprises là où le même texte revient au même moment (relecture en mémoire,
                // la plus à jour : l'utilisateur a pu décider pendant la transcription).
                let carried = previous.flatMap { previous in
                    store.cachedReview(for: recordingID).flatMap { review in
                        review.matches(previous)
                            ? ReviewDecisionCarryOver.review(from: review, previous: previous, to: transcript)
                            : nil
                    }
                }
                // Une transcription retrouvée qui n'est pas reprise est archivée avant d'être remplacée.
                if adopted?.source != .pending { store.setAsidePendingTranscript(for: recordingID) }
                // Archive l'ancien brut et les anciens speakers, puis écrit le nouveau.
                try store.saveRawTranscript(transcript, for: recordingID)
                if adopted?.source == .rescue { store.removeRescueCopy(for: recordingID) }
                // La relecture visait les mots de l'ancienne version : mise de côté (gardée dans le dossier). Les
                // décisions reprises forment une relecture à relancer (tous les tours non relus).
                store.archiveReview(for: recordingID)
                if let carried { try? store.saveReview(carried, for: recordingID) }
                formatter?.transcriptDidChange(recordingID)
                store.modify(recordingID) {
                    $0.status = .transcribed
                    $0.engineID = transcript.engineID
                    $0.engineName = transcript.engineName
                    $0.languageCode = transcript.languageCode
                    $0.speakers = speakers
                    $0.echoRemoval = call?.echoRemoval
                }
                finish(recordingID, token: token, error: nil)
                transcriptDidChange(recordingID, transcript: transcript)
            } catch {
                finish(recordingID, token: token, error: error)
            }
        }
    }

    /// Speakers d'un appel dont on n'a plus que la fusion (transcription retrouvée) : dans l'ordre des numéros,
    /// comme `CallTranscriptMerger.makeSpeakers` (micro d'abord, puis l'appel).
    nonisolated static func callSpeakers(for transcript: Transcript) -> [Speaker] {
        transcript.speakerIDs
            .sorted { (Int($0.dropFirst()) ?? .max, $0) < (Int($1.dropFirst()) ?? .max, $1) }
            .enumerated()
            .map { Speaker(id: $1, colorIndex: $0) }
    }

    /// Vrai si une piste de l'appel, gardée par un essai précédent, resert avec ce moteur.
    private func hasReusableTracks(_ recordingID: UUID, source: Source, engineID: String, options: TranscriptionOptions) async -> Bool {
        guard case .tracks(let tracks) = source else { return false }
        for item in tracks {
            if let stored = await store.loadUnmergedTrackTranscript(item.track, for: recordingID),
               Self.canReuse(stored, engineID: engineID, options: options) {
                return true
            }
        }
        return false
    }

    // MARK: - Appels (pistes séparées)

    /// Ce que l'on transcrit pour un enregistrement.
    nonisolated enum Source: Equatable, Sendable {
        /// Un seul fichier, `audio.*` : import, réunion en présentiel, appel sans aucune piste utilisable.
        case single(URL)
        /// Appel : chaque piste qui a du signal, transcrite à part (micro d'abord dans la liste), puis fusionnée.
        /// Une seule piste si l'autre est muette ou absente : ses voix restent celles du micro (ou de l'appel).
        case tracks([CallTrack])
    }

    nonisolated struct CallTrack: Equatable, Sendable {
        var track: RecordingTrack
        var url: URL
    }

    /// Un appel est transcrit piste par piste, sans les pistes absentes ou muettes (`Recording.silentTracks`) :
    /// une piste muette n'est jamais envoyée (ni facturée). Tout le reste se transcrit d'un bloc.
    func transcriptionSource(for recording: Recording) -> Source {
        guard recording.resolvedOrigin == .call else { return .single(store.audioURL(for: recording)) }
        let silent = Set(recording.silentTracks ?? [])
        let tracks = store.availableTracks(for: recording.id).filter { !silent.contains($0) }
        guard !tracks.isEmpty else { return .single(store.audioURL(for: recording)) }
        return .tracks(tracks.map { CallTrack(track: $0, url: store.trackURL($0, for: recording.id)) })
    }

    /// Options d'une piste, d'après les pistes déjà transcrites :
    /// - langue : celle imposée, sinon celle de la première piste transcrite qui a de la parole ;
    /// - nombre de voix : Auto pour le micro ; si l'utilisateur en a imposé N, l'appel en reçoit N − k (au moins 1),
    ///   k étant le nombre de voix trouvées au micro (0 si le micro n'est pas transcrit).
    nonisolated static func trackOptions(
        for track: RecordingTrack,
        base options: TranscriptionOptions,
        done: [(track: RecordingTrack, transcript: Transcript)]
    ) -> TranscriptionOptions {
        var result = options
        if result.languageCode == nil {
            result.languageCode = done.first { $0.transcript.wordCount > 0 }?.transcript.languageCode
        }
        switch track {
        case .microphone:
            result.expectedSpeakers = nil
        case .system:
            let micVoices = done.first { $0.track == .microphone }.map { Set($0.transcript.segments.map(\.speakerID)).count } ?? 0
            result.expectedSpeakers = options.expectedSpeakers.map { max($0 - micVoices, 1) }
        }
        return result
    }

    /// Ordre et mode de transcription des pistes restantes :
    /// - nombre de voix imposé : le micro d'abord (pour compter ses voix), l'une après l'autre ;
    /// - langue en Auto : la piste qui parle le plus d'abord (sa langue est ensuite imposée à l'autre), l'une après
    ///   l'autre ;
    /// - sinon (langue imposée, voix en Auto) : en même temps en ligne, l'une après l'autre en local.
    nonisolated static func plan(
        _ pending: [CallTrack],
        options: TranscriptionOptions,
        isLocal: Bool,
        speech: [RecordingTrack: TimeInterval]
    ) -> (order: [CallTrack], oneAtATime: Bool) {
        let micFirst = pending.sorted { $0.track == .microphone && $1.track != .microphone }
        if options.expectedSpeakers != nil { return (micFirst, true) }
        if options.languageCode == nil {
            // Sans estimation, l'appel d'abord : c'est en général lui qui parle le plus.
            let ordered = pending.sorted { lhs, rhs in
                let left = speech[lhs.track] ?? (lhs.track == .system ? 1 : 0)
                let right = speech[rhs.track] ?? (rhs.track == .system ? 1 : 0)
                return left > right
            }
            return (ordered, true)
        }
        return (micFirst, isLocal)
    }

    /// Transcrit les pistes d'un appel avec le même moteur, puis les fusionne.
    /// - Chaque piste est gardée dès qu'elle arrive (`tracks/<piste>.transcript.json`) ; une piste déjà obtenue par
    ///   un essai qui n'a pas abouti n'est pas retranscrite.
    /// - Une piste silencieuse ne fait pas échouer l'autre ; une piste en erreur fait échouer l'ensemble
    ///   (`CallTrackError`, qui dit laquelle), mais ce qui a réussi reste sur le disque. En parallèle, l'autre
    ///   piste va jusqu'au bout.
    private func transcribeCall(
        _ recordingID: UUID,
        token: UUID,
        engine: any TranscriptionEngine,
        tracks: [CallTrack],
        options: TranscriptionOptions,
        isLocal: Bool
    ) async throws -> (transcript: Transcript, merged: CallTranscriptMerger.Merged) {
        // 1. Pistes déjà transcrites par un essai précédent qui n'a pas abouti (même moteur, même langue imposée).
        var done: [(track: RecordingTrack, transcript: Transcript)] = []
        var pending: [CallTrack] = []
        for item in tracks {
            if let stored = await store.loadUnmergedTrackTranscript(item.track, for: recordingID),
               Self.canReuse(stored, engineID: engine.id, options: options) {
                done.append((item.track, stored))
            } else {
                pending.append(item)
            }
        }
        // Toutes les pistes déjà là et toutes vides : la fusion précédente a échoué parce qu'elle était vide. Elles
        // ne resservent pas, sinon ce nouvel essai échouerait pareil, sans même demander au moteur.
        if pending.isEmpty, Self.allEmpty(done.map(\.transcript)) {
            done = []
            pending = tracks
        }

        // 2. Ordre et mode.
        var speech: [RecordingTrack: TimeInterval] = [:]
        if pending.count > 1, options.languageCode == nil, options.expectedSpeakers == nil {
            for item in pending { speech[item.track] = await speechEstimate(item.url) }
        }
        let plan = Self.plan(pending, options: options, isLocal: isLocal, speech: speech)
        var tracker = MultiTrackProgress(trackCount: tracks.count, oneAtATime: plan.oneAtATime)
        for index in done.indices { tracker.finish(index) }
        trackProgress[recordingID] = tracker
        progress[recordingID] = tracker.combined
        defer { if tokens[recordingID] == token { trackProgress[recordingID] = nil } }

        // Mises à jour d'une piste : elles arrivent de plusieurs threads, ramenées ici sur le fil principal.
        let reporter: (Int) -> @Sendable (TranscriptionProgress) -> Void = { [weak self] index in
            { [weak self] update in
                Task { @MainActor in self?.updateTrackProgress(recordingID, token: token, track: index, update) }
            }
        }
        let firstSlot = done.count
        func keep(_ track: RecordingTrack, _ transcript: Transcript, slot: Int) {
            done.append((track, transcript))
            // Gardée telle quelle dès son arrivée, même si l'autre piste échoue ensuite.
            if store.recording(recordingID) != nil {
                try? store.saveTrackTranscript(transcript, track: track, for: recordingID)
            }
            finishTrackProgress(recordingID, token: token, track: slot)
        }

        // 3. Transcription.
        if plan.oneAtATime {
            for (offset, item) in plan.order.enumerated() {
                try Task.checkCancellation()
                let trackOptions = Self.trackOptions(for: item.track, base: options, done: done)
                let transcript = try await Self.transcribeTrack(
                    item.track, url: item.url, engine: engine, options: trackOptions, progress: reporter(firstSlot + offset)
                )
                keep(item.track, transcript, slot: firstSlot + offset)
            }
        } else {
            let jobs = plan.order.enumerated().map { offset, item in
                (slot: firstSlot + offset, item: item, options: Self.trackOptions(for: item.track, base: options, done: done))
            }
            var firstFailure: (any Error)?
            await withTaskGroup(of: (Int, Result<Transcript, any Error>).self) { group in
                for job in jobs {
                    let progress = reporter(job.slot)
                    group.addTask {
                        do {
                            let transcript = try await Self.transcribeTrack(
                                job.item.track, url: job.item.url, engine: engine, options: job.options, progress: progress
                            )
                            return (job.slot, .success(transcript))
                        } catch {
                            return (job.slot, .failure(error))
                        }
                    }
                }
                // Une piste en échec n'arrête pas l'autre : son résultat (peut-être déjà facturé) est gardé.
                for await (slot, result) in group {
                    guard let job = jobs.first(where: { $0.slot == slot }) else { continue }
                    switch result {
                    case .success(let transcript): keep(job.item.track, transcript, slot: slot)
                    case .failure(let error): if firstFailure == nil { firstFailure = error }
                    }
                }
            }
            if let firstFailure { throw firstFailure }
        }
        return try Self.mergeCall(
            microphone: done.first { $0.track == .microphone }?.transcript,
            system: done.first { $0.track == .system }?.transcript
        )
    }

    /// Vrai si ces pistes, fusionnées, ne donneraient rien : aucune n'a de mot, de son ni de repère.
    nonisolated static func allEmpty(_ transcripts: [Transcript]) -> Bool {
        !transcripts.isEmpty && !transcripts.contains(where: \.hasContent)
    }

    /// Une piste gardée par un essai précédent (ou une transcription retrouvée) resert si elle vient du même moteur
    /// et, si la langue est imposée, dans cette langue. Une piste vide resert aussi (piste sans parole), sauf quand
    /// toutes le sont (`allEmpty`).
    nonisolated static func canReuse(_ stored: Transcript, engineID: String, options: TranscriptionOptions) -> Bool {
        guard stored.engineID == engineID else { return false }
        guard let language = options.languageCode, stored.wordCount > 0 else { return true }
        return stored.languageCode == nil || stored.languageCode == language
    }

    /// Transcrit une piste. Silencieuse (le moteur n'y trouve aucune parole) : transcription vide, gardée comme
    /// telle pour ne pas la refaire.
    nonisolated static func transcribeTrack(
        _ track: RecordingTrack,
        url: URL,
        engine: any TranscriptionEngine,
        options: TranscriptionOptions,
        progress: @escaping @Sendable (TranscriptionProgress) -> Void
    ) async throws -> Transcript {
        do {
            return try await engine.transcribe(audioURL: url, options: options, progress: progress)
        } catch {
            if isCancellation(error) { throw error }
            if case .emptyTranscript? = error as? TranscriptionError {
                return Transcript(engineID: engine.id, engineName: engine.displayName, languageCode: options.languageCode, segments: [])
            }
            throw CallTrackError(track: track, message: error.localizedDescription)
        }
    }

    /// Fusionne les transcriptions des pistes (nil = piste non transcrite). Échoue si aucune n'est là.
    nonisolated static func mergeCall(microphone: Transcript?, system: Transcript?) throws -> (transcript: Transcript, merged: CallTranscriptMerger.Merged) {
        guard let reference = microphone ?? system else { throw TranscriptionError.emptyTranscript }
        let merged = CallTranscriptMerger.merge(
            microphone: microphone?.segments ?? [],
            system: system?.segments ?? []
        )
        // Langue : celle de la piste qui parle le plus (les deux sont identiques si elle est imposée).
        let language = [microphone, system].compactMap { $0 }
            .max { $0.wordCount < $1.wordCount }?.languageCode ?? reference.languageCode
        let transcript = Transcript(
            engineID: reference.engineID,
            engineName: reference.engineName,
            languageCode: language,
            segments: merged.segments
        )
        return (transcript, merged)
    }

    private func updateTrackProgress(_ recordingID: UUID, token: UUID, track: Int, _ update: TranscriptionProgress) {
        guard tokens[recordingID] == token, var tracks = trackProgress[recordingID] else { return }
        guard tracks.update(track, update) else { return }
        trackProgress[recordingID] = tracks
        progress[recordingID] = tracks.combined
    }

    private func finishTrackProgress(_ recordingID: UUID, token: UUID, track: Int) {
        guard tokens[recordingID] == token, var tracks = trackProgress[recordingID] else { return }
        tracks.finish(track)
        trackProgress[recordingID] = tracks
        progress[recordingID] = tracks.combined
    }

    private func finish(_ recordingID: UUID, token: UUID, error: Error?) {
        guard tokens[recordingID] == token else { return }
        if engineIDs[recordingID] == EngineRegistry.localWhisperID { localRuns -= 1 }
        engineIDs[recordingID] = nil
        if localSlotHolder == recordingID { releaseLocalSlot() }
        if let error {
            let keepsPrevious = store.hasRawTranscript(recordingID)
            if Self.isCancellation(error) {
                store.modify(recordingID) { $0.status = keepsPrevious ? .transcribed : .ready }
            } else {
                // Une transcription précédente reste affichée ; l'erreur s'affiche en bandeau.
                // Jamais de clé dans un message affiché et écrit dans recording.json.
                let message = TranscriptionError.redact(error.localizedDescription, apiKey: "")
                store.modify(recordingID) {
                    $0.status = keepsPrevious ? .transcribed : .failed
                    $0.lastError = message
                }
            }
        }
        progress[recordingID] = nil
        trackProgress[recordingID] = nil
        tasks[recordingID] = nil
        tokens[recordingID] = nil
    }

    /// Nouvelle transcription enregistrée : relecture relancée si elle est automatique, sinon une relecture
    /// encore en cours sur l'ancienne version est arrêtée (son résultat serait ignoré). Rien à relire dans une
    /// transcription sans aucun mot (seulement des passages non transcrits).
    private func transcriptDidChange(_ recordingID: UUID, transcript: Transcript) {
        guard let reviewer else { return }
        if reviewer.runsAutomatically, transcript.wordCount > 0 {
            reviewer.start(recordingID)
        } else {
            reviewer.cancel(recordingID)
        }
    }

    // MARK: - Mots clés

    /// Nombre de mots clés que chaque moteur utilise (voir les moteurs) ; au-delà, ils sont ignorés.
    nonisolated static func keytermLimit(_ engineID: String) -> Int {
        switch engineID {
        case EngineRegistry.scribeID: 1000          // limite du service
        case EngineRegistry.localWhisperID: 25      // invite de Whisper (voir `whisperPromptTerms`)
        default: 100
        }
    }

    /// Mots clés tels que le moteur les reçoit : ceux choisis pour cette transcription, puis le glossaire
    /// (`mergedKeyterms`), dans la limite du moteur. Pour Whisper, rangés pour son invite (`whisperPromptTerms`).
    nonisolated static func engineKeyterms(_ chosen: [String], glossary: [String], engineID: String) -> [String] {
        let merged = mergedKeyterms(chosen, glossary: glossary, limit: keytermLimit(engineID))
        return engineID == EngineRegistry.localWhisperID ? whisperPromptTerms(merged) : merged
    }

    /// Jetons d'invite que Whisper garde à coup sûr. WhisperKit ne conserve que la fin de l'invite
    /// (`maxTokenContext / 2 − 1`, 111 jetons) : on reste en dessous, avec une marge pour l'estimation.
    nonisolated static let whisperPromptTokenBudget = 100

    /// Termes pour l'invite de Whisper, à partir d'une liste du plus prioritaire au moins prioritaire :
    /// au plus `keytermLimit` termes, sous `whisperPromptTokenBudget` jetons estimés (un terme trop long est
    /// sauté), et **les plus prioritaires à la fin**, car c'est le début de l'invite que WhisperKit coupe.
    nonisolated static func whisperPromptTerms(_ prioritized: [String]) -> [String] {
        var kept: [String] = []
        var tokens = 0
        for term in prioritized.prefix(keytermLimit(EngineRegistry.localWhisperID)) {
            let cost = estimatedWhisperTokens(term)
            guard tokens + cost <= whisperPromptTokenBudget else { continue }
            kept.append(term)
            tokens += cost
        }
        return kept.reversed()
    }

    /// Estimation prudente des jetons d'un terme dans l'invite de Whisper (BPE sur les octets) : environ un jeton
    /// pour 3 octets UTF-8 (une lettre accentuée en prend 2), plus un pour le séparateur « , ».
    nonisolated static func estimatedWhisperTokens(_ term: String) -> Int {
        (term.utf8.count + 2) / 3 + 1
    }

    /// Mots clés choisis pour cette transcription, puis ceux du glossaire (les plus récents d'abord),
    /// sans doublon (casse et accents ignorés) et sans dépasser `limit`.
    nonisolated static func mergedKeyterms(_ chosen: [String], glossary: [String], limit: Int) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for term in chosen + glossary {
            let clean = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, result.count < limit, seen.insert(GlossaryStore.key(clean)).inserted else { continue }
            result.append(clean)
        }
        return result
    }

    nonisolated static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError || Task.isCancelled { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return (error as NSError).domain == NSURLErrorDomain && (error as NSError).code == NSURLErrorCancelled
    }

    func cancel(_ recordingID: UUID) {
        tasks[recordingID]?.cancel()
    }

    // MARK: - File des transcriptions locales

    /// Attend que les modèles locaux soient libres. Renvoie false si la tâche est annulée pendant l'attente
    /// (elle ne détient alors pas la place). Si elle renvoie true, `finish` libère la place.
    private func acquireLocalSlot(for recordingID: UUID) async -> Bool {
        if Task.isCancelled { return false }
        if !localSlotBusy {
            localSlotBusy = true
            localSlotHolder = recordingID
            return true
        }
        progress[recordingID] = TranscriptionProgress(.waiting)
        let granted = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                localWaiters.append((recordingID, continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.removeLocalWaiter(recordingID) }
        }
        if granted { localSlotHolder = recordingID }
        return granted
    }

    /// Passe la place au suivant de la file, ou la libère.
    private func releaseLocalSlot() {
        localSlotHolder = nil
        if localWaiters.isEmpty {
            localSlotBusy = false
        } else {
            let next = localWaiters.removeFirst()
            localSlotHolder = next.id
            next.continuation.resume(returning: true)
        }
    }

    /// Une tâche annulée pendant son attente quitte la file sans prendre la place.
    private func removeLocalWaiter(_ recordingID: UUID) {
        guard let index = localWaiters.firstIndex(where: { $0.id == recordingID }) else { return }
        localWaiters.remove(at: index).continuation.resume(returning: false)
    }
}

/// Échec de la transcription d'une des pistes d'un appel : le message dit laquelle.
nonisolated struct CallTrackError: LocalizedError, Equatable {
    var track: RecordingTrack
    var message: String

    var errorDescription: String? {
        switch track {
        case .microphone: String(localized: "La transcription de ton micro a échoué : \(message)")
        case .system: String(localized: "La transcription du son de l'appel a échoué : \(message)")
        }
    }
}

/// Avancement d'une transcription en plusieurs pistes, ramené à un seul `TranscriptionProgress` pour l'affichage.
/// - L'une après l'autre : la piste i sur n occupe la tranche [i/n, (i+1)/n] ; la phase affichée est celle de
///   la piste en cours.
/// - En même temps : la phase affichée est celle de la piste la moins avancée ; la fraction est la moyenne des
///   pistes, une piste déjà au-delà de cette phase comptant pour 1.
/// Chaque piste ne recule jamais (`TranscriptionProgress.canReplace`) ; une piste terminée ignore les mises à
/// jour en retard.
nonisolated struct MultiTrackProgress: Equatable, Sendable {
    let trackCount: Int
    let oneAtATime: Bool
    private(set) var tracks: [TranscriptionProgress?]
    private(set) var finished: [Bool]

    init(trackCount: Int, oneAtATime: Bool) {
        self.trackCount = max(trackCount, 1)
        self.oneAtATime = oneAtATime
        tracks = Array(repeating: nil, count: self.trackCount)
        finished = Array(repeating: false, count: self.trackCount)
    }

    /// Applique la mise à jour d'une piste. False si elle est ignorée (en retard, ou piste terminée).
    @discardableResult
    mutating func update(_ track: Int, _ update: TranscriptionProgress) -> Bool {
        guard tracks.indices.contains(track), !finished[track], update.canReplace(tracks[track]) else { return false }
        tracks[track] = update
        return true
    }

    mutating func finish(_ track: Int) {
        guard finished.indices.contains(track) else { return }
        finished[track] = true
    }

    var combined: TranscriptionProgress {
        let pending = finished.indices.filter { !finished[$0] }
        guard let first = pending.first else { return TranscriptionProgress(.finishing) }
        if oneAtATime {
            guard let current = tracks[first] else { return TranscriptionProgress(.preparing) }
            let fraction = current.fraction.map { (Double(first) + min(max($0, 0), 1)) / Double(trackCount) }
            return TranscriptionProgress(current.phase, fraction: fraction)
        }
        let phase = pending.map { tracks[$0]?.phase ?? .preparing }.min { $0.rank < $1.rank } ?? .preparing
        var total = 0.0
        for index in tracks.indices {
            let track = tracks[index]
            if finished[index] || (track?.phase.rank ?? TranscriptionProgress.Phase.preparing.rank) > phase.rank {
                total += 1
            } else if let fraction = track?.fraction {
                total += min(max(fraction, 0), 1)
            } else {
                return TranscriptionProgress(phase)
            }
        }
        return TranscriptionProgress(phase, fraction: total / Double(trackCount))
    }
}

/// Estimation rapide de la parole d'une piste, sans la transcrire : durée des tranches de 30 ms assez fortes.
/// Sert seulement à choisir quelle piste transcrire d'abord.
nonisolated enum TrackSpeechEstimate {
    /// Niveau RMS au-dessus duquel une tranche compte comme parlée (environ −36 dBFS).
    static let threshold: Float = 0.016

    static func activeSeconds(in url: URL) -> TimeInterval? {
        guard let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false) else { return nil }
        let rate = file.processingFormat.sampleRate
        let frame = max(1, Int(rate * 0.03))
        let capacity = AVAudioFrameCount(frame * 200)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity) else { return nil }
        var active = 0
        while file.framePosition < file.length {
            guard (try? file.read(into: buffer, frameCount: capacity)) != nil, buffer.frameLength > 0,
                  let samples = buffer.floatChannelData?[0]
            else { break }
            var offset = 0
            while offset + frame <= Int(buffer.frameLength) {
                var sum: Float = 0
                for index in offset..<(offset + frame) { sum += samples[index] * samples[index] }
                if (sum / Float(frame)).squareRoot() > threshold { active += 1 }
                offset += frame
            }
        }
        return Double(active) * Double(frame) / rate
    }
}
