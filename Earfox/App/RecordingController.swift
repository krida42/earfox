import Foundation
import Observation

/// Réglages de l'enregistrement, lus et écrits dans les UserDefaults.
nonisolated enum RecordingPreferences {
    /// Dernier mode choisi (`RecordingMode.rawValue`) : le raccourci global et le panneau « Enregistrer » le reprennent.
    static let lastModeKey = "recording.lastMode"
    /// Annulation d'écho proposée au démarrage d'un appel (`Bool`, désactivée si absente).
    /// Le traitement de la voix de macOS agit sur le micro lui-même : pendant l'enregistrement, il baisse ou coupe
    /// le micro dans les autres apps (Discord, Zoom…). Désactivée par défaut depuis le 2026-12-16 ; nouvelle clé pour
    /// ne pas garder l'ancien défaut (« active ») mémorisé sur les Mac qui l'avaient déjà.
    static let echoCancellationKey = "recording.echoCancellation.optIn"
    static let echoCancellationDefault = false

    static func lastMode(in defaults: UserDefaults) -> RecordingMode {
        defaults.string(forKey: lastModeKey).flatMap(RecordingMode.init(rawValue:)) ?? .call
    }

    static func echoCancellation(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: echoCancellationKey) as? Bool ?? echoCancellationDefault
    }
}

/// Un message clair après un échec, avec la page des Réglages Système à ouvrir quand une autorisation manque, et
/// le dossier à finaliser de nouveau quand l'audio brut est gardé.
struct RecordingFailure: Equatable, Identifiable {
    let id = UUID()
    var title: String
    var message: String
    /// Page des Réglages Système qui règle le problème (autorisation), sinon nil.
    var settingsURL: URL?
    /// Dossier dont l'audio brut est gardé : « Réessayer » le finalise tout de suite (sinon, au prochain lancement).
    var retryFolder: URL?

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

    /// Le démarrage a échoué : autorisation refusée, micro absent…
    static func start(_ error: Error) -> RecordingFailure {
        RecordingFailure(
            title: String(localized: "L'enregistrement n'a pas pu démarrer"),
            message: message(for: error),
            settingsURL: settingsURL(for: error)
        )
    }

    /// L'arrêt n'a pas abouti (encodage, rien d'enregistré…). `folder` : dossier de la capture.
    static func stop(_ error: Error, folder: URL) -> RecordingFailure {
        if (error as? RecordingError) == .nothingRecorded {
            return RecordingFailure(
                title: String(localized: "Rien n'a été enregistré"),
                message: message(for: error),
                settingsURL: settingsURL(for: error)
            )
        }
        let kept = hasRawAudio(in: folder)
        var text = message(for: error)
        // Le message d'un encodage raté dit déjà que les fichiers bruts sont gardés.
        if kept, !Self.mentionsKeptAudio(error) { text = sentences(text, keptAudioNote) }
        return RecordingFailure(
            title: String(localized: "L'enregistrement n'a pas pu être finalisé"),
            message: text,
            settingsURL: settingsURL(for: error),
            retryFolder: kept ? folder : nil
        )
    }

    /// L'enregistrement s'est arrêté tout seul en cours de route (disque plein…). Les fichiers bruts sont gardés.
    static func interrupted(_ message: String, folder: URL?) -> RecordingFailure {
        RecordingFailure(
            title: String(localized: "L'enregistrement s'est arrêté"),
            message: sentences(message, keptAudioNote),
            settingsURL: nil,
            retryFolder: folder.flatMap { hasRawAudio(in: $0) ? $0 : nil }
        )
    }

    /// Le nouvel essai de finalisation a échoué lui aussi. Rien d'enregistré : cas terminal, comme à l'arrêt.
    static func retry(_ error: Error, folder: URL) -> RecordingFailure {
        if (error as? RecordingError) == .nothingRecorded { return stop(error, folder: folder) }
        let kept = hasRawAudio(in: folder)
        return RecordingFailure(
            title: String(localized: "L'enregistrement n'a toujours pas pu être finalisé"),
            message: kept && !mentionsKeptAudio(error) ? sentences(message(for: error), keptAudioNote) : message(for: error),
            settingsURL: nil,
            retryFolder: kept ? folder : nil
        )
    }

    /// Deux phrases à la suite, avec un point entre elles si la première n'en a pas.
    static func sentences(_ first: String, _ second: String) -> String {
        let trimmed = first.trimmingCharacters(in: .whitespaces)
        let ends = trimmed.last.map { ".!?…»".contains($0) } ?? true
        return trimmed + (ends ? " " : ". ") + second
    }

    static var keptAudioNote: String {
        String(localized: "L'audio est gardé ; il sera repris au prochain lancement d'Earfox.")
    }

    private static func mentionsKeptAudio(_ error: Error) -> Bool {
        if case .encodingFailed? = error as? RecordingError { return true }
        return false
    }

    /// Vrai si les pistes brutes (CAF) sont encore dans le dossier.
    nonisolated static func hasRawAudio(in folder: URL) -> Bool {
        RecordingTrack.allCases.contains {
            FileManager.default.fileExists(atPath: folder.appending(path: $0.captureFileName).path)
        }
    }

    private static func message(for error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    static func settingsURL(for error: Error) -> URL? {
        switch error as? RecordingError {
        case .microphoneDenied: RecordingPermissions.microphoneSettingsURL
        case .systemAudioDenied: RecordingPermissions.systemAudioSettingsURL
        default: nil
        }
    }
}

/// Après l'arrêt, une piste n'a reçu que du silence numérique : on le dit, sans bloquer.
struct RecordingSilenceWarning: Equatable, Identifiable {
    let id = UUID()
    var recordingID: UUID
    var title: String
    var message: String
    var settingsURL: URL?

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

    /// Nil si chaque piste enregistrée a du signal.
    static func make(for tracks: RecordedTracks, recordingID: UUID) -> RecordingSilenceWarning? {
        let micSilent = tracks.microphone.map { !$0.hasSignal } ?? true
        // En Présentiel, il n'y a que le micro : s'il est muet, rien n'a été entendu.
        let systemSilent = tracks.mode == .call ? (tracks.system.map { !$0.hasSignal } ?? true) : micSilent
        switch (micSilent, systemSilent) {
        case (true, true):
            return RecordingSilenceWarning(
                recordingID: recordingID,
                title: String(localized: "Rien n'a été entendu"),
                message: tracks.mode == .call
                    ? String(localized: "Le micro et le son du Mac sont restés muets pendant tout l'enregistrement. Vérifie que ton micro n'est pas coupé et qu'Earfox a accès au micro et à l'audio du système.")
                    : String(localized: "Le micro est resté muet pendant tout l'enregistrement. Vérifie qu'il n'est pas coupé et qu'Earfox y a accès."),
                settingsURL: RecordingPermissions.microphoneSettingsURL
            )
        case (true, false):
            return RecordingSilenceWarning(
                recordingID: recordingID,
                title: String(localized: "Ton micro est resté muet"),
                message: String(localized: "Seul le son de l'appel a été enregistré. Vérifie que ton micro n'est pas coupé et qu'Earfox y a accès."),
                settingsURL: RecordingPermissions.microphoneSettingsURL
            )
        case (false, true):
            return RecordingSilenceWarning(
                recordingID: recordingID,
                title: String(localized: "Le son de l'appel est resté muet"),
                message: String(localized: "Seule ta voix a été enregistrée. Si l'appel avait du son, Earfox n'a peut-être pas accès à l'audio du système."),
                settingsURL: RecordingPermissions.systemAudioSettingsURL
            )
        case (false, false):
            return nil
        }
    }

    /// Vrai si au moins une piste a du signal : il y a quelque chose à transcrire.
    static func hasAnySignal(_ tracks: RecordedTracks) -> Bool {
        [tracks.microphone, tracks.system].contains { $0?.hasSignal == true }
    }
}

/// Pilote l'enregistrement pour toute l'app : la fenêtre, la barre des menus et le raccourci global (⌃⌥⌘R par
/// défaut, au choix dans Réglages › Enregistrement) partagent la même instance.
///
/// Démarrer crée l'identifiant de l'enregistrement et capture directement dans son dossier de la bibliothèque.
/// À l'arrêt, l'enregistrement entre dans la bibliothèque, il est sélectionné, et sa transcription part toute
/// seule avec le moteur par défaut s'il est prêt (sinon la carte « Transcrire » habituelle attend).
@Observable
final class RecordingController {
    /// Où en est l'enregistrement, pour l'interface.
    enum Phase: Equatable {
        case idle
        /// Démarrage des sources (et éventuelles demandes d'autorisation du système).
        case starting
        case recording
        /// Arrêt demandé : vidage, encodage, mixage (« Finalisation… »).
        case stopping
    }

    /// D'où vient la demande, pour savoir s'il faut montrer la fenêtre en cas d'échec, et s'il faut un retour
    /// visible et sonore (raccourci global : Earfox est sans doute en arrière-plan).
    enum Trigger {
        case window, menuBar, shortcut
    }

    /// Ce que le raccourci global a fait, pour le petit panneau flottant et le son.
    enum Feedback: Equatable {
        case started(RecordingMode)
        /// Arrêt demandé, avec la durée enregistrée.
        case stopped(TimeInterval)
        /// Finalisation en cours : le prochain enregistrement démarrera juste après.
        case queued
        /// Démarrage abandonné (pendant la préparation), ou démarrage en attente annulé.
        case cancelled
        /// Le démarrage a échoué : le message est dans la fenêtre.
        case failed
    }

    let session: RecordingSession
    /// Dernier échec, affiché dans la zone principale jusqu'à ce qu'on le ferme.
    private(set) var failure: RecordingFailure?
    /// Piste muette après le dernier arrêt, signalée une fois.
    private(set) var silenceWarning: RecordingSilenceWarning?
    /// Dernier mode choisi, mémorisé.
    private(set) var lastMode: RecordingMode
    /// Identifiant (et dossier) de l'enregistrement en cours.
    private(set) var currentID: UUID?
    /// Dernier enregistrement ajouté à la bibliothèque.
    private(set) var lastSavedID: UUID?
    /// Démarrage demandé par le raccourci pendant la finalisation : lancé dès qu'elle se termine.
    private(set) var pendingStart: RecordingMode?
    /// Nouvel essai de finalisation en cours (« Réessayer »).
    private(set) var isRetrying = false

    /// Montre la fenêtre principale (posé par l'interface, qui seule peut l'ouvrir).
    @ObservationIgnored var showMainWindow: (() -> Void)?
    /// Retour du raccourci global (panneau flottant et son), posé par l'app.
    @ObservationIgnored var onFeedback: ((Feedback) -> Void)?

    @ObservationIgnored private let store: LibraryStore
    @ObservationIgnored private let coordinator: TranscriptionCoordinator
    @ObservationIgnored private let appState: AppState
    @ObservationIgnored private let defaults: UserDefaults
    /// Moteur avec lequel transcrire tout de suite après l'arrêt, ou nil s'il n'est pas prêt.
    @ObservationIgnored private let readyEngine: () -> String?
    /// Sélection d'avant le démarrage, rendue si l'enregistrement échoue ou est abandonné.
    @ObservationIgnored private var selectionBeforeStart: UUID?
    /// L'app va quitter : l'enregistrement est gardé, mais rien n'est transcrit.
    @ObservationIgnored private var isQuitting = false

    init(
        store: LibraryStore,
        coordinator: TranscriptionCoordinator,
        appState: AppState,
        session: RecordingSession = RecordingSession(),
        defaults: UserDefaults = .standard,
        readyEngine: @escaping () -> String?
    ) {
        self.store = store
        self.coordinator = coordinator
        self.appState = appState
        self.session = session
        self.defaults = defaults
        self.readyEngine = readyEngine
        lastMode = RecordingPreferences.lastMode(in: defaults)
        observeSession()
    }

    /// Moteur par défaut s'il est prêt (clé présente, modèle installé), sinon nil.
    static func readyDefaultEngine(_ engines: EngineRegistry) -> String? {
        let id = engines.defaultEngineID
        return engines.descriptor(id)?.isAvailable == true ? id : nil
    }

    var phase: Phase {
        switch session.state {
        case .preparing: .starting
        case .recording: .recording
        case .stopping: .stopping
        case .idle, .finished, .failed: .idle
        }
    }

    var isActive: Bool { phase != .idle }

    /// Annulation d'écho proposée par défaut (Réglages › Enregistrement).
    var echoCancellationDefault: Bool { RecordingPreferences.echoCancellation(in: defaults) }

    // MARK: - Démarrage

    /// Démarre un enregistrement avec ces réglages. Sans effet si un enregistrement est déjà en cours.
    func start(_ configuration: RecordingConfiguration, from trigger: Trigger = .window) async {
        guard !isActive else { return }
        // Un échec dont l'audio est gardé reste affiché (« Réessayer ») ; les autres sont dépassés.
        if failure?.retryFolder == nil { failure = nil }
        silenceWarning = nil
        isQuitting = false
        lastMode = configuration.mode
        defaults.set(configuration.mode.rawValue, forKey: RecordingPreferences.lastModeKey)

        let id = UUID()
        currentID = id
        // La vue d'enregistrement prend la zone principale.
        selectionBeforeStart = appState.selection
        appState.selection = nil
        do {
            try await session.start(configuration: configuration, into: store.folderURL(for: id))
            if trigger == .shortcut { onFeedback?(.started(configuration.mode)) }
        } catch is CancellationError {
            // Abandonné pendant le démarrage : `discard()` a tout rangé.
        } catch {
            guard currentID == id else { return }
            currentID = nil
            restoreSelection()
            failure = .start(error)
            if trigger == .shortcut { onFeedback?(.failed) }
            if trigger != .window { showMainWindow?() }
        }
    }

    /// Démarre dans ce mode avec les réglages par défaut : tout le son du Mac, annulation d'écho des Réglages.
    func start(mode: RecordingMode, from trigger: Trigger) async {
        await start(
            RecordingConfiguration(mode: mode, systemAudio: .allApps, echoCancellation: echoCancellationDefault),
            from: trigger
        )
    }

    /// Raccourci global : démarre avec le dernier mode, ou arrête. Pendant la préparation, abandonne ; pendant la
    /// finalisation, retient la demande et démarre dès la fin (un second appui annule cette demande).
    func toggle(from trigger: Trigger = .shortcut) {
        switch phase {
        case .idle:
            Task { await start(mode: lastMode, from: trigger) }
        case .recording:
            Task { await stop(from: trigger) }
        case .starting:
            if trigger == .shortcut { onFeedback?(.cancelled) }
            Task { await discard() }
        case .stopping:
            if pendingStart == nil {
                pendingStart = lastMode
                if trigger == .shortcut { onFeedback?(.queued) }
            } else {
                pendingStart = nil
                if trigger == .shortcut { onFeedback?(.cancelled) }
            }
        }
    }

    // MARK: - Arrêt

    /// Arrête, range l'enregistrement dans la bibliothèque, le sélectionne et lance sa transcription si le moteur
    /// par défaut est prêt. `transcribe: false` pour quitter l'app juste après. Un démarrage retenu pendant la
    /// finalisation part ensuite.
    func stop(transcribe: Bool = true, from trigger: Trigger = .window) async {
        guard phase == .recording, let id = currentID else { return }
        if trigger == .shortcut { onFeedback?(.stopped(session.elapsed)) }
        let folder = store.folderURL(for: id)
        do {
            let tracks = try await session.stop()
            currentID = nil
            save(tracks, transcribe: transcribe, trigger: trigger)
        } catch {
            if currentID == id { currentID = nil }
            restoreSelection()
            failure = .stop(error, folder: folder)
            // Rien ne doit passer inaperçu, même fenêtre fermée.
            if trigger != .window { showMainWindow?() }
        }
        if let mode = pendingStart {
            pendingStart = nil
            if !isQuitting { await start(mode: mode, from: .shortcut) }
        }
    }

    /// Range une capture finalisée dans la bibliothèque, la sélectionne et lance sa transcription si possible.
    private func save(_ tracks: RecordedTracks, transcribe: Bool, trigger: Trigger) {
        do {
            let recording = try store.addCapturedRecording(tracks)
            lastSavedID = recording.id
            // Un nouvel enregistrement a pu démarrer entre-temps : sa vue garde la zone principale.
            if !isActive { appState.selection = recording.id }
            silenceWarning = RecordingSilenceWarning.make(for: tracks, recordingID: recording.id)
            if silenceWarning != nil, trigger != .window { showMainWindow?() }
            if transcribe, !isQuitting, RecordingSilenceWarning.hasAnySignal(tracks), let engineID = readyEngine() {
                coordinator.start(recording.id, engineID: engineID, options: automaticOptions)
            }
        } catch {
            failure = .stop(error, folder: tracks.folder)
            if trigger != .window { showMainWindow?() }
        }
    }

    /// « Réessayer » : finalise de nouveau l'audio brut gardé après un échec, puis range l'enregistrement.
    func retryFailure() async {
        guard let folder = failure?.retryFolder, !isRetrying else { return }
        isRetrying = true
        defer { isRetrying = false }
        do {
            let tracks = try await Task.detached(priority: .userInitiated) {
                try RecordingRecovery.recover(folder: folder)
            }.value
            failure = nil
            save(tracks, transcribe: true, trigger: .window)
        } catch {
            // Rien à finaliser, ni maintenant ni plus tard : la capture est rangée, le dossier part s'il est vide.
            if (error as? RecordingError) == .nothingRecorded { RecordingRecovery.removeIfEmpty(folder) }
            failure = .retry(error, folder: folder)
        }
    }

    /// Options de la transcription lancée toute seule : celles par défaut des Réglages.
    private var automaticOptions: TranscriptionOptions {
        let language = defaults.string(forKey: "transcription.languageCode") ?? ""
        return TranscriptionOptions(languageCode: language.isEmpty ? nil : language)
    }

    // MARK: - Abandon

    /// Arrête et jette tout ce qui a été enregistré (ou annule un démarrage en cours).
    func discard() async {
        guard phase == .starting || phase == .recording else { return }
        currentID = nil
        await session.cancel()
        restoreSelection()
    }

    /// Pour les captures d'écran : affiche un échec donné.
    func showFailureForSnapshot(_ failure: RecordingFailure) {
        self.failure = failure
    }

    func dismissFailure() {
        failure = nil
    }

    func dismissSilenceWarning() {
        silenceWarning = nil
    }

    // MARK: - Quitter

    /// Avant de quitter : l'enregistrement en cours est finalisé et gardé, sans lancer de transcription.
    /// Un démarrage en cours est abandonné ; une finalisation en cours est attendue.
    func finishBeforeQuitting() async {
        isQuitting = true
        switch phase {
        case .idle: break
        case .starting: await discard()
        case .recording: await stop(transcribe: false)
        case .stopping:
            pendingStart = nil
            while phase == .stopping { try? await Task.sleep(for: .milliseconds(100)) }
        }
    }

    // MARK: - Interne

    private func restoreSelection() {
        let previous = selectionBeforeStart
        selectionBeforeStart = nil
        // Une sélection faite pendant l'enregistrement est gardée.
        guard appState.selection == nil, let previous, store.recording(previous) != nil else { return }
        appState.selection = previous
    }

    /// Suit l'état de la session pour repérer un arrêt imprévu en cours d'enregistrement (écriture impossible…).
    private func observeSession() {
        withObservationTracking {
            _ = session.state
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.sessionStateDidChange()
                self.observeSession()
            }
        }
    }

    private func sessionStateDidChange() {
        // Les échecs du démarrage et de l'arrêt sont traités là où ils sont levés (`currentID` est alors nil).
        guard case .failed(let message) = session.state, let id = currentID else { return }
        currentID = nil
        restoreSelection()
        failure = .interrupted(message, folder: store.folderURL(for: id))
        showMainWindow?()
    }
}
