import Carbon.HIToolbox
import Foundation
import Testing
@testable import Earfox

private typealias Support = RecordingTestSupport

/// Contrôleur d'enregistrement : démarrage, arrêt, entrée dans la bibliothèque, transcription automatique, échecs,
/// mode mémorisé. Sources factices (jamais de vrai micro, jamais de tap, jamais de demande d'autorisation),
/// bibliothèque temporaire, réglages à part.
@Suite("Enregistrement : contrôleur", .serialized)
@MainActor
struct RecordingControllerTests {
    /// Tout ce qu'il faut autour d'un contrôleur.
    final class Harness {
        let library: TestLibrary
        let suiteName: String
        let defaults: UserDefaults
        let appState = AppState()
        let engine: ControllerFakeEngine
        let echo: EchoProbe
        let coordinator: TranscriptionCoordinator
        private(set) var recorder: RecordingController!
        private let factory: CaptureSourceFactory
        private let engineReady: Bool
        /// Nombre de demandes d'affichage de la fenêtre principale.
        var windowRequests = 0
        /// Retours du raccourci (HUD et son), dans l'ordre.
        var feedback: [RecordingController.Feedback] = []

        init(microphone: FakeSource, system: FakeSource? = nil, engineReady: Bool = true, configure: (UserDefaults) -> Void = { _ in }) {
            let library = TestLibrary()
            let suiteName = "earfox-recorder-tests-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            configure(defaults)
            let engine = ControllerFakeEngine()
            let echo = EchoProbe()
            let models = LocalModelManager(
                root: library.root.appending(path: "Models", directoryHint: .isDirectory),
                defaults: defaults
            )
            self.library = library
            self.suiteName = suiteName
            self.defaults = defaults
            self.engine = engine
            self.echo = echo
            coordinator = TranscriptionCoordinator(
                store: library.store, engines: EngineRegistry(models: models),
                engineFactory: { _ in engine },
                userFirstName: { nil }
            )
            factory = Support.factory(microphone: microphone, system: system, echo: echo)
            self.engineReady = engineReady
            recorder = makeRecorder()
        }

        /// Un nouveau contrôleur sur les mêmes réglages et la même bibliothèque (comme au lancement suivant).
        func makeRecorder() -> RecordingController {
            let ready = engineReady
            let recorder = RecordingController(
                store: library.store, coordinator: coordinator, appState: appState,
                session: RecordingSession(sources: factory),
                defaults: defaults,
                readyEngine: { ready ? "test.controller" : nil }
            )
            recorder.showMainWindow = { [weak self] in self?.windowRequests += 1 }
            recorder.onFeedback = { [weak self] in self?.feedback.append($0) }
            return recorder
        }

        func cleanUp() {
            library.cleanUp()
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        /// Dossiers présents dans la bibliothèque.
        var libraryFolders: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: library.store.rootURL.path)) ?? []).sorted()
        }
    }

    static func voice(_ track: RecordingTrack, _ frequency: Double, base: UInt64 = HostClock.now()) -> FakeSource {
        FakeSource(track, segments: [.sine(frequency, from: 0, duration: 1.0)], base: base)
    }

    /// Attend qu'une condition soit vraie (au plus `timeout`).
    func waitUntil(timeout: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    // MARK: - Démarrage et arrêt

    @Test("Appel : capture dans le dossier de la bibliothèque, puis enregistrement ajouté, sélectionné et transcrit")
    func startStopAddsAndTranscribes() async throws {
        let base = HostClock.now()
        let harness = Harness(microphone: Self.voice(.microphone, 440, base: base), system: Self.voice(.system, 660, base: base))
        defer { harness.cleanUp() }
        let recorder = harness.recorder!
        #expect(recorder.lastMode == .call)

        await recorder.start(RecordingConfiguration(mode: .call))
        #expect(recorder.phase == .recording)
        let id = try #require(recorder.currentID)
        // La capture se fait dans le dossier de l'enregistrement, mais il n'entre dans la liste qu'à l'arrêt.
        #expect(recorder.session.folder?.standardizedFileURL == harness.library.store.folderURL(for: id).standardizedFileURL)
        #expect(harness.library.store.recordings.isEmpty)
        #expect(harness.appState.selection == nil)

        await recorder.stop()
        #expect(recorder.phase == .idle)
        #expect(recorder.currentID == nil)
        #expect(recorder.failure == nil)
        #expect(recorder.silenceWarning == nil)
        #expect(recorder.lastSavedID == id)
        let recording = try #require(harness.library.store.recording(id))
        #expect(recording.origin == .call)
        #expect(recording.title.hasPrefix("Appel du "))
        #expect(recording.audioFileName == RecordingFiles.mix)
        #expect(harness.library.store.availableTracks(for: id) == [.microphone, .system])
        #expect(harness.appState.selection == id)

        // Transcription lancée toute seule, piste par piste.
        #expect(await waitUntil { harness.library.store.recording(id)?.status == .transcribed })
        #expect(harness.engine.receivedFiles.sorted() == ["mic.m4a", "system.m4a"])
        #expect(harness.windowRequests == 0)
    }

    @Test("Moteur par défaut pas prêt : rien n'est lancé, la carte « Transcrire » attendra")
    func noReadyEngine() async throws {
        let harness = Harness(microphone: Self.voice(.microphone, 440), engineReady: false)
        defer { harness.cleanUp() }
        let recorder = harness.recorder!

        await recorder.start(mode: .inPerson, from: .window)
        await recorder.stop()
        let id = try #require(recorder.lastSavedID)
        let recording = try #require(harness.library.store.recording(id))
        #expect(recording.status == .ready)
        #expect(recording.origin == .inPerson)
        #expect(recording.title.hasPrefix("Réunion du "))
        #expect(!harness.coordinator.isRunning(id))
        try await Task.sleep(for: .milliseconds(100))
        #expect(harness.engine.receivedFiles.isEmpty)
    }

    @Test("Le dernier mode est mémorisé, d'un lancement à l'autre ; Présentiel sans annulation d'écho")
    func remembersLastMode() async throws {
        let harness = Harness(microphone: Self.voice(.microphone, 440), engineReady: false)
        defer { harness.cleanUp() }
        #expect(harness.recorder.lastMode == .call)

        await harness.recorder.start(mode: .inPerson, from: .menuBar)
        #expect(harness.recorder.lastMode == .inPerson)
        #expect(harness.echo.requested == false)
        await harness.recorder.stop()
        #expect(RecordingPreferences.lastMode(in: harness.defaults) == .inPerson)

        let relaunched = harness.makeRecorder()
        #expect(relaunched.lastMode == .inPerson)
    }

    @Test("Annulation d'écho : celle des Réglages, sauf choix contraire au démarrage")
    func echoCancellationDefault() async throws {
        let harness = Harness(microphone: Self.voice(.microphone, 440), system: Self.voice(.system, 660), engineReady: false) {
            $0.set(false, forKey: RecordingPreferences.echoCancellationKey)
        }
        defer { harness.cleanUp() }
        #expect(!harness.recorder.echoCancellationDefault)

        await harness.recorder.start(mode: .call, from: .menuBar)
        #expect(harness.echo.requested == false)
        await harness.recorder.discard()

        await harness.recorder.start(RecordingConfiguration(mode: .call, echoCancellation: true))
        #expect(harness.echo.requested == true)
        await harness.recorder.discard()
    }

    @Test("Raccourci : démarre avec le dernier mode, puis arrête et garde")
    func toggleUsesLastMode() async throws {
        let harness = Harness(microphone: Self.voice(.microphone, 440), engineReady: false) {
            $0.set(RecordingMode.inPerson.rawValue, forKey: RecordingPreferences.lastModeKey)
        }
        defer { harness.cleanUp() }
        let recorder = harness.recorder!

        recorder.toggle(from: .shortcut)
        #expect(await waitUntil { recorder.phase == .recording })
        #expect(recorder.session.configuration?.mode == .inPerson)

        recorder.toggle(from: .shortcut)
        #expect(await waitUntil { recorder.lastSavedID != nil && recorder.phase == .idle })
        let id = try #require(recorder.lastSavedID)
        #expect(harness.library.store.recording(id)?.origin == .inPerson)
    }

    // MARK: - Abandon et quitter

    @Test("Abandonner : rien n'est gardé, la sélection d'avant revient")
    func discardKeepsNothing() async throws {
        let harness = Harness(microphone: Self.voice(.microphone, 440), engineReady: false)
        defer { harness.cleanUp() }
        let previous = try harness.library.addRecording(transcript: nil)
        harness.appState.selection = previous
        let before = harness.libraryFolders

        await harness.recorder.start(mode: .call, from: .window)
        #expect(harness.recorder.phase == .recording)
        #expect(harness.appState.selection == nil)
        await harness.recorder.discard()

        #expect(harness.recorder.phase == .idle)
        #expect(harness.recorder.currentID == nil)
        #expect(harness.library.store.recordings.map(\.id) == [previous])
        #expect(harness.libraryFolders == before)
        #expect(harness.appState.selection == previous)
    }

    @Test("Quitter pendant l'enregistrement : il est finalisé et gardé, sans transcription")
    func quittingKeepsRecording() async throws {
        let harness = Harness(microphone: Self.voice(.microphone, 440))
        defer { harness.cleanUp() }

        await harness.recorder.start(mode: .inPerson, from: .window)
        await harness.recorder.finishBeforeQuitting()

        #expect(harness.recorder.phase == .idle)
        let id = try #require(harness.recorder.lastSavedID)
        #expect(harness.library.store.recording(id)?.status == .ready)
        #expect(!harness.coordinator.isRunning(id))
        try await Task.sleep(for: .milliseconds(100))
        #expect(harness.engine.receivedFiles.isEmpty)
    }

    // MARK: - Échecs

    @Test("Micro refusé : message clair, page Micro des Réglages Système, rien dans la bibliothèque")
    func microphoneDenied() async throws {
        let harness = Harness(
            microphone: FakeSource(.microphone, segments: [], base: 0, startError: .microphoneDenied),
            engineReady: true
        )
        defer { harness.cleanUp() }
        let previous = try harness.library.addRecording(transcript: nil)
        harness.appState.selection = previous
        let before = harness.libraryFolders

        await harness.recorder.start(mode: .call, from: .menuBar)

        let failure = try #require(harness.recorder.failure)
        #expect(failure.title == "L'enregistrement n'a pas pu démarrer")
        #expect(failure.message == RecordingError.microphoneDenied.errorDescription)
        #expect(failure.settingsURL == RecordingPermissions.microphoneSettingsURL)
        #expect(harness.recorder.phase == .idle)
        #expect(harness.recorder.currentID == nil)
        #expect(harness.libraryFolders == before)
        #expect(harness.appState.selection == previous)
        // Lancé depuis la barre des menus : la fenêtre est montrée pour lire le message.
        #expect(harness.windowRequests == 1)

        harness.recorder.dismissFailure()
        #expect(harness.recorder.failure == nil)
    }

    @Test("Son du Mac refusé : page « Enregistrement de l'écran et de l'audio système »")
    func systemAudioDenied() async throws {
        let harness = Harness(
            microphone: Self.voice(.microphone, 440),
            system: FakeSource(.system, segments: [], base: 0, startError: .systemAudioDenied),
            engineReady: false
        )
        defer { harness.cleanUp() }

        await harness.recorder.start(RecordingConfiguration(mode: .call))
        let failure = try #require(harness.recorder.failure)
        #expect(failure.settingsURL == RecordingPermissions.systemAudioSettingsURL)
        #expect(harness.libraryFolders.isEmpty)
        // Lancé depuis la fenêtre : elle affiche déjà le message.
        #expect(harness.windowRequests == 0)

        // Un nouveau démarrage efface l'échec.
        await harness.recorder.start(mode: .inPerson, from: .window)
        #expect(harness.recorder.failure == nil)
        #expect(harness.recorder.phase == .recording)
        await harness.recorder.discard()
    }

    @Test("Rien d'enregistré : message clair, rien dans la bibliothèque")
    func nothingRecorded() async throws {
        let harness = Harness(microphone: FakeSource(.microphone, segments: [], base: 0), engineReady: true)
        defer { harness.cleanUp() }

        await harness.recorder.start(mode: .inPerson, from: .window)
        await harness.recorder.stop()

        let failure = try #require(harness.recorder.failure)
        #expect(failure.title == "Rien n'a été enregistré")
        #expect(harness.recorder.lastSavedID == nil)
        #expect(harness.library.store.recordings.isEmpty)
        #expect(harness.recorder.phase == .idle)
    }

    @Test("Son de l'appel muet : signalé après l'arrêt ; la voix du micro est quand même transcrite")
    func silentCallTrackWarns() async throws {
        let base = HostClock.now()
        let harness = Harness(
            microphone: Self.voice(.microphone, 440, base: base),
            system: FakeSource(.system, segments: [.silence(from: 0, duration: 1.0)], base: base)
        )
        defer { harness.cleanUp() }

        await harness.recorder.start(mode: .call, from: .window)
        await harness.recorder.stop()

        let id = try #require(harness.recorder.lastSavedID)
        let warning = try #require(harness.recorder.silenceWarning)
        #expect(warning.recordingID == id)
        #expect(warning.title == "Le son de l'appel est resté muet")
        #expect(warning.settingsURL == RecordingPermissions.systemAudioSettingsURL)
        #expect(await waitUntil { harness.library.store.recording(id)?.status != .transcribing })
        #expect(harness.engine.receivedFiles.contains("mic.m4a"))

        harness.recorder.dismissSilenceWarning()
        #expect(harness.recorder.silenceWarning == nil)
    }

    // MARK: - Raccourci : retour, préparation, finalisation

    @Test("Raccourci : retour visible au démarrage et à l'arrêt")
    func shortcutFeedback() async throws {
        let harness = Harness(microphone: Self.voice(.microphone, 440), engineReady: false)
        defer { harness.cleanUp() }
        let recorder = harness.recorder!

        recorder.toggle(from: .shortcut)
        #expect(await waitUntil { recorder.phase == .recording })
        #expect(harness.feedback == [.started(.call)])
        recorder.toggle(from: .shortcut)
        #expect(await waitUntil { recorder.lastSavedID != nil && recorder.phase == .idle })
        #expect(harness.feedback.count == 2)
        guard case .stopped = harness.feedback.last else {
            Issue.record("arrêt sans retour")
            return
        }
        // Depuis la fenêtre ou la barre des menus : pas de HUD.
        await recorder.start(mode: .call, from: .menuBar)
        await recorder.stop(from: .menuBar)
        #expect(harness.feedback.count == 2)
    }

    @Test("Raccourci pendant la préparation : le démarrage est abandonné")
    func shortcutCancelsPreparation() async throws {
        let harness = Harness(
            microphone: FakeSource(.microphone, segments: [.sine(440, from: 0, duration: 1)], base: HostClock.now(), startDelay: .milliseconds(500)),
            engineReady: false
        )
        defer { harness.cleanUp() }
        let recorder = harness.recorder!

        recorder.toggle(from: .shortcut)
        #expect(await waitUntil { recorder.phase == .starting })
        recorder.toggle(from: .shortcut)
        #expect(await waitUntil { recorder.phase == .idle })
        try await Task.sleep(for: .milliseconds(600))
        #expect(recorder.phase == .idle)
        #expect(harness.feedback == [.cancelled])
        #expect(recorder.failure == nil)
        #expect(harness.libraryFolders.isEmpty)
        #expect(harness.library.store.recordings.isEmpty)
    }

    @Test("Raccourci pendant la finalisation : la demande est retenue et le suivant démarre juste après")
    func shortcutQueuesDuringFinalization() async throws {
        let harness = Harness(
            microphone: FakeSource(.microphone, segments: [.sine(440, from: 0, duration: 1)], base: HostClock.now(), stopDelay: .milliseconds(400)),
            engineReady: false
        )
        defer { harness.cleanUp() }
        let recorder = harness.recorder!

        await recorder.start(mode: .inPerson, from: .window)
        let first = try #require(recorder.currentID)
        recorder.toggle(from: .shortcut)
        #expect(await waitUntil { recorder.phase == .stopping })
        recorder.toggle(from: .shortcut)
        #expect(recorder.pendingStart == .inPerson)

        // Le premier est gardé, puis le suivant démarre tout seul.
        #expect(await waitUntil { recorder.lastSavedID == first && recorder.phase == .recording })
        #expect(recorder.pendingStart == nil)
        #expect(recorder.currentID != first)
        #expect(harness.library.store.recording(first) != nil)
        #expect(harness.feedback.count == 3)
        #expect(harness.feedback[1] == .queued)
        #expect(harness.feedback[2] == .started(.inPerson))
        // La vue d'enregistrement du nouveau garde la zone principale.
        #expect(harness.appState.selection == nil)
        await recorder.discard()
    }

    @Test("Raccourci pressé deux fois pendant la finalisation : la demande retenue est annulée")
    func secondPressCancelsQueuedStart() async throws {
        let harness = Harness(
            microphone: FakeSource(.microphone, segments: [.sine(440, from: 0, duration: 1)], base: HostClock.now(), stopDelay: .milliseconds(400)),
            engineReady: false
        )
        defer { harness.cleanUp() }
        let recorder = harness.recorder!

        await recorder.start(mode: .inPerson, from: .window)
        recorder.toggle(from: .shortcut)
        #expect(await waitUntil { recorder.phase == .stopping })
        recorder.toggle(from: .shortcut)
        recorder.toggle(from: .shortcut)
        #expect(recorder.pendingStart == nil)
        #expect(await waitUntil { recorder.lastSavedID != nil && recorder.phase == .idle })
        try await Task.sleep(for: .milliseconds(200))
        #expect(recorder.phase == .idle)
        #expect(Array(harness.feedback.dropFirst()) == [.queued, .cancelled])
    }

    // MARK: - Échec à l'arrêt

    @Test("Échec à l'arrêt : fenêtre montrée, audio gardé, « Réessayer » range l'enregistrement")
    func stopFailureCanBeRetried() async throws {
        let harness = Harness(microphone: Self.voice(.microphone, 440), engineReady: false)
        defer { harness.cleanUp() }
        let recorder = harness.recorder!
        let fm = FileManager.default

        await recorder.start(mode: .inPerson, from: .window)
        let id = try #require(recorder.currentID)
        let folder = harness.library.store.folderURL(for: id)
        // Dossier en lecture seule : l'encodage ne peut pas écrire ses fichiers, les pistes brutes restent.
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        await recorder.stop(from: .menuBar)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)

        let failure = try #require(recorder.failure)
        #expect(failure.title == "L'enregistrement n'a pas pu être finalisé")
        #expect(failure.message.contains("L'audio est gardé") || failure.message.contains("fichiers bruts sont gardés"))
        #expect(failure.retryFolder?.standardizedFileURL == folder.standardizedFileURL)
        #expect(harness.windowRequests == 1)
        #expect(harness.library.store.recordings.isEmpty)

        await recorder.retryFailure()
        #expect(recorder.failure == nil)
        #expect(!recorder.isRetrying)
        #expect(recorder.lastSavedID == id)
        #expect(harness.library.store.recording(id)?.origin == .inPerson)
        #expect(harness.appState.selection == id)
        #expect(!RecordingFailure.hasRawAudio(in: folder))
    }

    @Test("Un échec dont l'audio est gardé reste affiché au démarrage suivant ; un échec de démarrage, non")
    func keptFailureSurvivesNextStart() async throws {
        let harness = Harness(microphone: Self.voice(.microphone, 440), engineReady: false)
        defer { harness.cleanUp() }
        let folder = harness.library.root.appending(path: "kept", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appending(path: RecordingTrack.microphone.captureFileName))

        harness.recorder.showFailureForSnapshot(.stop(RecordingError.writeFailed("disque plein"), folder: folder))
        await harness.recorder.start(mode: .inPerson, from: .window)
        #expect(harness.recorder.failure?.retryFolder != nil)
        await harness.recorder.discard()

        harness.recorder.showFailureForSnapshot(.start(RecordingError.noMicrophone))
        await harness.recorder.start(mode: .inPerson, from: .window)
        #expect(harness.recorder.failure == nil)
        await harness.recorder.discard()
    }

    @Test("« Réessayer » sur une capture sans aucun son : cas terminal, dossier rangé, plus de « Réessayer »")
    func retryOfEmptyCaptureIsTerminal() async throws {
        let harness = Harness(microphone: Self.voice(.microphone, 440), engineReady: false)
        defer { harness.cleanUp() }
        let folder = harness.library.store.folderURL(for: UUID())
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try CAFWriter(url: folder.appending(path: RecordingTrack.microphone.captureFileName), sampleRate: RecordingFiles.sampleRate).close()

        harness.recorder.showFailureForSnapshot(.stop(RecordingError.writeFailed("disque plein"), folder: folder))
        #expect(harness.recorder.failure?.retryFolder != nil)
        await harness.recorder.retryFailure()
        let failure = try #require(harness.recorder.failure)
        #expect(failure.title == String(localized: "Rien n'a été enregistré"))
        #expect(failure.retryFolder == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(harness.library.store.recordings.isEmpty)
    }

    @Test("Avertissement de silence : aucun si chaque piste a du signal, le bon message sinon")
    func silenceWarningMessages() {
        let folder = URL(fileURLWithPath: "/tmp/x")
        func info(_ signal: Bool) -> RecordedTrackInfo {
            RecordedTrackInfo(url: folder, leadingSilence: 0, duration: 1, clockDriftPPM: 0, hasSignal: signal)
        }
        func tracks(_ mode: RecordingMode, mic: Bool?, system: Bool?) -> RecordedTracks {
            RecordedTracks(folder: folder, mode: mode, startedAt: .now, duration: 1,
                           microphone: mic.map(info), system: system.map(info), recovered: false)
        }
        let id = UUID()
        #expect(RecordingSilenceWarning.make(for: tracks(.call, mic: true, system: true), recordingID: id) == nil)
        #expect(RecordingSilenceWarning.make(for: tracks(.inPerson, mic: true, system: nil), recordingID: id) == nil)
        #expect(RecordingSilenceWarning.make(for: tracks(.call, mic: false, system: true), recordingID: id)?.title == "Ton micro est resté muet")
        #expect(RecordingSilenceWarning.make(for: tracks(.call, mic: true, system: nil), recordingID: id)?.title == "Le son de l'appel est resté muet")
        #expect(RecordingSilenceWarning.make(for: tracks(.call, mic: false, system: false), recordingID: id)?.title == "Rien n'a été entendu")
        #expect(RecordingSilenceWarning.make(for: tracks(.inPerson, mic: false, system: nil), recordingID: id)?.title == "Rien n'a été entendu")
        #expect(!RecordingSilenceWarning.hasAnySignal(tracks(.call, mic: false, system: false)))
        #expect(RecordingSilenceWarning.hasAnySignal(tracks(.call, mic: false, system: true)))
    }
}

/// Faux moteur : une réplique par piste, et la liste des fichiers reçus.
nonisolated final class ControllerFakeEngine: TranscriptionEngine, @unchecked Sendable {
    let id = "test.controller"
    let displayName = "Faux moteur"
    private let lock = NSLock()
    private var files: [String] = []

    var receivedFiles: [String] { lock.withLock { files } }

    func transcribe(
        audioURL: URL,
        options: TranscriptionOptions,
        progress: @escaping @Sendable (TranscriptionProgress) -> Void
    ) async throws -> Transcript {
        let file = audioURL.lastPathComponent
        lock.withLock { files.append(file) }
        let text = file == "system.m4a" ? "Bonjour, tu m'entends bien ?" : "Oui, très bien, merci."
        return TestTranscripts.make([(speaker: "speaker_0", text: text)])
    }
}

/// Raccourci global : choix mémorisé, inscription, « déjà pris », « Aucun ». Jamais de vrai raccourci.
@Suite("Enregistrement : raccourci global")
@MainActor
struct RecordingShortcutTests {
    final class FakeRegistration: HotKeyRegistration {
        var unregistered = false
        func unregister() { unregistered = true }
    }

    final class Registrar {
        var taken: Set<RecordingShortcut> = []
        var registered: [(RecordingShortcut, FakeRegistration, () -> Void)] = []

        func register(_ shortcut: RecordingShortcut, _ action: @escaping () -> Void) -> (any HotKeyRegistration)? {
            guard !taken.contains(shortcut) else { return nil }
            let registration = FakeRegistration()
            registered.append((shortcut, registration, action))
            return registration
        }
    }

    func makeDefaults() -> (UserDefaults, String) {
        let name = "earfox-shortcut-tests-\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    @Test("⌃⌥⌘R par défaut ; montré seulement une fois inscrit ; l'action part du raccourci")
    func defaultShortcut() {
        let (defaults, name) = makeDefaults()
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        let registrar = Registrar()
        var fired = 0
        let center = RecordingShortcutCenter(defaults: defaults, registrar: registrar.register, action: { fired += 1 })

        #expect(center.choice == .controlOptionCommandR)
        #expect(center.status == .inactive)
        #expect(center.activeDisplay == nil)
        center.activate()
        #expect(center.status == .registered)
        #expect(center.activeDisplay == "⌃⌥⌘R")
        #expect(registrar.registered.map(\.0) == [.controlOptionCommandR])
        registrar.registered[0].2()
        #expect(fired == 1)
        #expect(RecordingShortcut.controlOptionCommandR.modifiers == UInt32(controlKey | optionKey | cmdKey))
    }

    @Test("Changer de raccourci : l'ancien est libéré, le nouveau inscrit et mémorisé")
    func changeShortcut() {
        let (defaults, name) = makeDefaults()
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        let registrar = Registrar()
        let center = RecordingShortcutCenter(defaults: defaults, registrar: registrar.register, action: {})
        center.activate()
        center.select(.optionCommandR)

        #expect(registrar.registered[0].1.unregistered)
        #expect(registrar.registered.last?.0 == .optionCommandR)
        #expect(center.activeDisplay == "⌥⌘R")
        #expect(RecordingShortcut.stored(in: defaults) == .optionCommandR)
        #expect(RecordingShortcutCenter(defaults: defaults, registrar: registrar.register, action: {}).choice == .optionCommandR)

        center.deactivate()
        #expect(registrar.registered.last?.1.unregistered == true)
        #expect(center.activeDisplay == nil)
    }

    @Test("Raccourci déjà pris : signalé, et pas affiché")
    func takenShortcut() {
        let (defaults, name) = makeDefaults()
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        let registrar = Registrar()
        registrar.taken = [.controlOptionCommandR]
        let center = RecordingShortcutCenter(defaults: defaults, registrar: registrar.register, action: {})
        center.activate()
        #expect(center.status == .unavailable)
        #expect(center.activeDisplay == nil)

        center.select(.controlOptionR)
        #expect(center.status == .registered)
        #expect(center.activeDisplay == "⌃⌥R")
    }

    @Test("« Aucun » : rien d'inscrit ; un choix fait avant l'activation est seulement mémorisé")
    func noShortcut() {
        let (defaults, name) = makeDefaults()
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        let registrar = Registrar()
        let center = RecordingShortcutCenter(defaults: defaults, registrar: registrar.register, action: {})
        center.select(.shiftOptionCommandR)
        #expect(registrar.registered.isEmpty)
        center.select(.none)
        center.activate()
        #expect(center.status == .off)
        #expect(center.activeDisplay == nil)
        #expect(registrar.registered.isEmpty)
        #expect(RecordingShortcut.stored(in: defaults) == RecordingShortcut.none)
    }
}
