import Foundation
import Testing
@testable import Earfox

/// Enregistrements captés dans la bibliothèque : création à l'arrêt, origine, pistes, récupération au lancement.
/// Bibliothèques temporaires uniquement ; aucune vraie capture (fichiers CAF écrits à la main).
@Suite("Bibliothèque : enregistrements captés")
@MainActor
struct CaptureLibraryTests {
    /// Dossier de capture terminé dans la bibliothèque (fichiers factices).
    func makeFinishedCapture(_ library: TestLibrary, tracks: [RecordingTrack] = [.microphone, .system]) throws -> UUID {
        let id = UUID()
        let folder = library.store.folderURL(for: id)
        try FileManager.default.createDirectory(at: folder.appending(path: RecordingFiles.tracksFolder), withIntermediateDirectories: true)
        try Data("m4a".utf8).write(to: folder.appending(path: RecordingFiles.mix))
        for track in tracks {
            try Data("m4a".utf8).write(to: library.store.trackURL(track, for: id))
        }
        return id
    }

    func recordedTracks(_ library: TestLibrary, id: UUID, mode: RecordingMode, startedAt: Date = .now, duration: TimeInterval = 754) -> RecordedTracks {
        RecordedTracks(
            folder: library.store.folderURL(for: id), mode: mode, startedAt: startedAt, duration: duration,
            microphone: nil, system: nil, recovered: false
        )
    }

    @Test("Capture terminée : titre, durée, origine, audio, pistes ; visible et relue depuis le disque")
    func addsCapturedCall() throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try makeFinishedCapture(library)
        let startedAt = Date.now.addingTimeInterval(-800)

        let recording = try library.store.addCapturedRecording(recordedTracks(library, id: id, mode: .call, startedAt: startedAt))
        #expect(recording.id == id)
        #expect(recording.title.hasPrefix("Appel du "))
        #expect(recording.title.hasSuffix(startedAt.formatted(date: .omitted, time: .shortened)))
        #expect(recording.createdAt == startedAt)
        #expect(recording.duration == 754)
        #expect(recording.origin == .call)
        #expect(recording.audioFileName == "audio.m4a")
        #expect(recording.status == .ready)
        #expect(library.store.recordings.map(\.id) == [id])
        #expect(library.store.availableTracks(for: id) == [.microphone, .system])
        #expect(!library.store.hasRawTranscript(id))

        // Relu par une autre bibliothèque : identique (dates ISO 8601 : à la seconde près).
        let reopened = LibraryStore(rootURL: library.store.rootURL)
        let stored = try #require(reopened.recording(id))
        #expect(stored.title == recording.title)
        #expect(stored.origin == .call)
        #expect(abs(stored.createdAt.timeIntervalSince(startedAt)) < 1)

        // Deuxième appel : sans effet, le nom donné entre-temps est gardé.
        library.store.rename(id, to: "Point d'équipe")
        let again = try library.store.addCapturedRecording(recordedTracks(library, id: id, mode: .call))
        #expect(again.title == "Point d'équipe")
        #expect(library.store.recordings.count == 1)
    }

    @Test("Réunion en présentiel : titre « Réunion du… », micro seul ; l'année s'ajoute si besoin")
    func addsCapturedMeeting() throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try makeFinishedCapture(library, tracks: [.microphone])
        let recording = try library.store.addCapturedRecording(recordedTracks(library, id: id, mode: .inPerson))
        #expect(recording.title.hasPrefix("Réunion du "))
        #expect(recording.origin == .inPerson)
        #expect(library.store.availableTracks(for: id) == [.microphone])

        let lastYear = Calendar.current.date(byAdding: .year, value: -1, to: .now)!
        let title = LibraryStore.captureTitle(mode: .call, startedAt: lastYear)
        #expect(title.contains(lastYear.formatted(.dateTime.year())))
        #expect(!LibraryStore.captureTitle(mode: .call, startedAt: .now).contains(Date.now.formatted(.dateTime.year())))
    }

    @Test("Les captures récentes sont rangées par date, la plus récente d'abord")
    func keepsOrder() throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let older = try makeFinishedCapture(library)
        let newer = try makeFinishedCapture(library)
        try library.store.addCapturedRecording(recordedTracks(library, id: newer, mode: .call, startedAt: .now))
        try library.store.addCapturedRecording(recordedTracks(library, id: older, mode: .call, startedAt: .now.addingTimeInterval(-3600)))
        #expect(library.store.recordings.map(\.id) == [newer, older])
    }

    @Test("Refusé : dossier hors de la bibliothèque, ou capture non finalisée")
    func rejectsInvalidCaptures() throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let outside = RecordedTracks(
            folder: library.root.appending(path: UUID().uuidString, directoryHint: .isDirectory), mode: .call,
            startedAt: .now, duration: 1, microphone: nil, system: nil, recovered: false
        )
        #expect(throws: LibraryStore.CaptureError.notInLibrary) { try library.store.addCapturedRecording(outside) }

        let id = UUID()
        try FileManager.default.createDirectory(at: library.store.folderURL(for: id), withIntermediateDirectories: true)
        #expect(throws: LibraryStore.CaptureError.missingAudio) {
            try library.store.addCapturedRecording(recordedTracks(library, id: id, mode: .call))
        }
        #expect(library.store.recordings.isEmpty)
    }

    @Test("Une capture en cours (pas de recording.json) n'apparaît pas dans la bibliothèque")
    func hidesCaptureInProgress() throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let folder = library.store.folderURL(for: UUID())
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("caf".utf8).write(to: folder.appending(path: "mic.caf"))
        try Data("{}".utf8).write(to: folder.appending(path: RecordingFiles.manifest))
        library.store.reload()
        #expect(library.store.recordings.isEmpty)
    }

    @Test("Ancien recording.json, sans origine : lu comme un import")
    func readsLegacyMetadata() throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = UUID()
        let folder = library.store.folderURL(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let legacy = """
        {
          "audioFileName" : "audio.mp3",
          "createdAt" : "2026-12-01T10:00:00Z",
          "duration" : 42,
          "id" : "\(id.uuidString)",
          "sourceFileName" : "réunion.mp3",
          "speakers" : [ { "colorIndex" : 0, "id" : "S1", "name" : "Julie" } ],
          "status" : "transcribed",
          "title" : "réunion"
        }
        """
        try Data(legacy.utf8).write(to: folder.appending(path: "recording.json"))
        library.store.reload()
        let recording = try #require(library.store.recording(id))
        #expect(recording.origin == nil)
        #expect(recording.resolvedOrigin == .imported)
        #expect(recording.speakers.first?.name == "Julie")
        #expect(library.store.availableTracks(for: id).isEmpty)

        // Réécrit (renommage) : toujours lisible, toujours sans origine inventée.
        library.store.rename(id, to: "Réunion")
        let reopened = LibraryStore(rootURL: library.store.rootURL)
        #expect(reopened.recording(id)?.title == "Réunion")
        #expect(reopened.recording(id)?.origin == nil)
    }

    // MARK: - Récupération au lancement

    /// CAF mono 24 kHz écrit à la main, comme pendant une capture (jamais de vrai micro).
    func writeCAF(_ url: URL, seconds: Double, frequency: Double) throws {
        let writer = try CAFWriter(url: url, sampleRate: RecordingFiles.sampleRate)
        let count = Int(seconds * RecordingFiles.sampleRate)
        let samples = (0..<count).map { AudioLevel.int16(0.5 * Float(sin(2 * Double.pi * frequency * Double($0) / RecordingFiles.sampleRate))) }
        try samples.withUnsafeBufferPointer { try writer.append($0) }
        writer.close()
    }

    @Test("Récupération : capture plantée finalisée et ajoutée ; capture encodée sans recording.json ajoutée ; le reste ignoré")
    func recoversInterruptedCaptures() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let store = library.store

        // 1. Appel interrompu par un plantage : CAF + capture.json d'un processus mort.
        let crashed = UUID()
        let crashedFolder = store.folderURL(for: crashed)
        try FileManager.default.createDirectory(at: crashedFolder, withIntermediateDirectories: true)
        try writeCAF(crashedFolder.appending(path: "mic.caf"), seconds: 1.0, frequency: 440)
        try writeCAF(crashedFolder.appending(path: "system.caf"), seconds: 1.5, frequency: 660)
        var manifest = CaptureManifest(
            startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            configuration: RecordingConfiguration(mode: .call),
            processID: 999_999
        )
        manifest.firstHostTimes["mic"] = 5_000_000
        manifest.firstHostTimes["system"] = 5_000_000 + HostClock.ticks(0.25)
        try manifest.write(to: crashedFolder.appending(path: RecordingFiles.manifest))

        // 2. Encodage terminé, plantage avant recording.json.
        let unlisted = try makeFinishedCapture(library, tracks: [.microphone])

        // 3. Ignorés : capture d'un Earfox vivant (celui-ci), import en cours, dossier quelconque, enregistrement déjà là.
        let live = UUID()
        let liveFolder = store.folderURL(for: live)
        try FileManager.default.createDirectory(at: liveFolder, withIntermediateDirectories: true)
        try writeCAF(liveFolder.appending(path: "mic.caf"), seconds: 0.5, frequency: 440)
        try CaptureManifest(startedAt: .now, configuration: RecordingConfiguration(mode: .inPerson), processID: getpid())
            .write(to: liveFolder.appending(path: RecordingFiles.manifest))
        let importing = store.folderURL(for: UUID())
        try FileManager.default.createDirectory(at: importing, withIntermediateDirectories: true)
        try Data("mp3".utf8).write(to: importing.appending(path: "audio.mp3"))
        try FileManager.default.createDirectory(at: store.rootURL.appending(path: "pas-un-enregistrement"), withIntermediateDirectories: true)
        let existing = try makeFinishedCapture(library)
        try store.addCapturedRecording(recordedTracks(library, id: existing, mode: .call))

        let added = await store.recoverInterruptedCaptures()
        #expect(Set(added.map(\.id)) == [crashed, unlisted])

        let recovered = try #require(store.recording(crashed))
        #expect(recovered.origin == .call)
        #expect(recovered.title.hasPrefix("Appel du "))
        #expect(recovered.createdAt == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(abs((recovered.duration ?? 0) - 1.75) < 0.05)
        #expect(store.availableTracks(for: crashed) == [.microphone, .system])
        #expect(!FileManager.default.fileExists(atPath: crashedFolder.appending(path: "mic.caf").path))

        let finished = try #require(store.recording(unlisted))
        #expect(finished.origin == .inPerson)
        #expect(finished.title.hasPrefix("Réunion du "))

        #expect(store.recording(live) == nil)
        #expect(FileManager.default.fileExists(atPath: liveFolder.appending(path: "mic.caf").path))
        #expect(store.recordings.count == 3)

        // Relancée : plus rien à faire.
        #expect(await store.recoverInterruptedCaptures().isEmpty)
        #expect(store.recordings.count == 3)
    }

    // MARK: - Relecture : pistes muettes, récupération sans écraser la mémoire, échecs listés

    @Test("Pistes muettes gardées dans recording.json (champ facultatif)")
    func storesSilentTracks() throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try makeFinishedCapture(library)
        let folder = library.store.folderURL(for: id)
        func info(_ track: RecordingTrack, signal: Bool) -> RecordedTrackInfo {
            RecordedTrackInfo(url: library.store.trackURL(track, for: id), leadingSilence: 0, duration: 1, clockDriftPPM: 0, hasSignal: signal)
        }
        let tracks = RecordedTracks(
            folder: folder, mode: .call, startedAt: .now, duration: 1,
            microphone: info(.microphone, signal: true), system: info(.system, signal: false), recovered: false
        )
        let recording = try library.store.addCapturedRecording(tracks)
        #expect(recording.silentTracks == [.system])
        #expect(LibraryStore(rootURL: library.store.rootURL).recording(id)?.silentTracks == [.system])
        // Sans information sur les pistes : aucune n'est déclarée muette.
        let other = try makeFinishedCapture(library)
        #expect(try library.store.addCapturedRecording(recordedTracks(library, id: other, mode: .call)).silentTracks == [])
    }

    @Test("Récupération : l'état en mémoire des autres enregistrements n'est pas écrasé")
    func recoveryKeepsMemoryState() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try makeFinishedCapture(library)
        try library.store.addCapturedRecording(recordedTracks(library, id: id, mode: .call))
        library.store.modify(id) { $0.status = .transcribing }
        _ = try makeFinishedCapture(library, tracks: [.microphone])   // capture sans recording.json, ajoutée
        let added = await library.store.recoverInterruptedCaptures()
        #expect(added.count == 1)
        #expect(library.store.recording(id)?.status == .transcribing)
        #expect(library.store.recordings.count == 2)
    }

    @Test("Récupération en échec : listée, fichiers gardés, pas réessayée avant une nouvelle version")
    func failedRecoveryIsListed() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let store = library.store
        let folder = store.folderURL(for: UUID())
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try writeCAF(folder.appending(path: "mic.caf"), seconds: 0.5, frequency: 440)
        // Un fichier « tracks » empêche l'encodage : l'échec est certain.
        try Data("bloque".utf8).write(to: folder.appending(path: RecordingFiles.tracksFolder))

        #expect(await store.recoverInterruptedCaptures(appVersion: "1.0 (1)").isEmpty)
        #expect(store.failedRecoveries.map(\.lastPathComponent) == [folder.lastPathComponent])
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "mic.caf").path))
        let marker = try #require(LibraryStore.RecoveryFailure.read(in: folder))
        #expect(marker.appVersion == "1.0 (1)")
        #expect(!marker.message.isEmpty)

        // Même version : pas de nouvel essai (la note n'est pas réécrite), toujours listée.
        #expect(await store.recoverInterruptedCaptures(appVersion: "1.0 (1)").isEmpty)
        #expect(LibraryStore.RecoveryFailure.read(in: folder) == marker)
        #expect(store.failedRecoveries.count == 1)

        // Nouvelle version : réessayée ; une fois l'obstacle levé, récupérée et retirée de la liste.
        try FileManager.default.removeItem(at: folder.appending(path: RecordingFiles.tracksFolder))
        let added = await store.recoverInterruptedCaptures(appVersion: "1.1 (2)")
        #expect(added.count == 1)
        #expect(store.failedRecoveries.isEmpty)
        #expect(LibraryStore.RecoveryFailure.read(in: folder) == nil)

    }
}
