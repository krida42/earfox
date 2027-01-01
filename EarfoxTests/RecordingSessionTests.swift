import AVFoundation
import Foundation
import Testing
@testable import Earfox

private typealias Support = RecordingTestSupport

/// Session d'enregistrement complète avec des sources factices : jamais de vrai micro, jamais de tap Core Audio,
/// jamais de demande d'autorisation. Dossiers temporaires uniques.
@Suite("Enregistrement : session", .serialized)
@MainActor
struct RecordingSessionTests {
    let root = Support.makeTemporaryRoot()

    private func folder(_ name: String = UUID().uuidString) -> URL {
        root.appending(path: name, directoryHint: .isDirectory)
    }

    private func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }

    @Test("Appel : deux pistes AAC alignées par le silence, mixage, CAF supprimés", arguments: [(0.0, 0.5), (0.3, 0.0)])
    func callModeAlignsTracks(micStart: Double, systemStart: Double) async throws {
        defer { cleanUp() }
        let base = HostClock.now()
        let mic = FakeSource(.microphone, segments: [.sine(440, from: micStart, duration: 2.0, rate: 48_000)], base: base)
        let system = FakeSource(.system, segments: [.sine(660, from: systemStart, duration: 2.0, rate: 44_100)], base: base)
        let session = RecordingSession(sources: Support.factory(microphone: mic, system: system))
        let folder = folder()

        try await session.start(configuration: RecordingConfiguration(mode: .call), into: folder)
        #expect(session.state == .recording)
        let tracks = try await session.stop()

        #expect(session.state == .finished(tracks))
        #expect(mic.stopCount == 1)
        #expect(system.stopCount == 1)

        // Fichiers finaux présents, capture brute supprimée.
        let micInfo = try #require(tracks.microphone)
        let systemInfo = try #require(tracks.system)
        #expect(micInfo.url == folder.appending(path: "tracks/mic.m4a"))
        #expect(systemInfo.url == folder.appending(path: "tracks/system.m4a"))
        #expect(tracks.mixURL == folder.appending(path: "audio.m4a"))
        for url in [micInfo.url, systemInfo.url, tracks.mixURL] {
            #expect(Support.exists(url))
            let file = try AVAudioFile(forReading: url)
            #expect(file.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatMPEG4AAC)
            #expect(file.fileFormat.sampleRate == 24_000)
            #expect(file.fileFormat.channelCount == 1)
        }
        for name in ["mic.caf", "system.caf", "capture.json", "tracks/mic.partial.m4a", "audio.partial.m4a"] {
            #expect(!Support.exists(folder.appending(path: name)), "\(name) aurait dû disparaître")
        }

        // Silence de tête : la source la plus tardive est décalée d'autant.
        let earliest = min(micStart, systemStart)
        #expect(abs(micInfo.leadingSilence - (micStart - earliest)) < 0.01)
        #expect(abs(systemInfo.leadingSilence - (systemStart - earliest)) < 0.01)
        let expectedMix = max(micStart, systemStart) - earliest + 2.0
        #expect(abs(micInfo.duration - (micStart - earliest + 2.0)) < 0.03)
        #expect(abs(systemInfo.duration - (systemStart - earliest + 2.0)) < 0.03)
        #expect(abs(tracks.duration - expectedMix) < 0.03)
        #expect(abs(try Support.duration(tracks.mixURL) - expectedMix) < 0.05)

        // Le son commence au bon endroit dans chaque piste décodée.
        let micAudio = try Support.readMono(micInfo.url)
        let systemAudio = try Support.readMono(systemInfo.url)
        let micOnset = try #require(Support.onset(micAudio))
        let systemOnset = try #require(Support.onset(systemAudio))
        #expect(abs(micOnset - (micStart - earliest)) < 0.03)
        #expect(abs(systemOnset - (systemStart - earliest)) < 0.03)
        #expect(abs((systemOnset - micOnset) - (systemStart - micStart)) < 0.02)

        // Mixage non silencieux, plus fort là où les deux sources se chevauchent.
        let mix = try Support.readMono(tracks.mixURL)
        let overlapStart = max(micStart, systemStart) - earliest + 0.1
        let both = Support.rms(mix, from: overlapStart, to: overlapStart + 1.0)
        #expect(both > 0.3)
        #expect(Support.rms(micAudio, from: overlapStart, to: overlapStart + 1.0) > 0.3)
    }

    @Test("Présentiel : micro seul, le mixage est la piste du micro")
    func inPersonHasOnlyMicrophone() async throws {
        defer { cleanUp() }
        let base = HostClock.now()
        let mic = FakeSource(.microphone, segments: [.sine(300, from: 0, duration: 1.5, rate: 16_000)], base: base)
        let system = FakeSource(.system, segments: [.sine(660, from: 0, duration: 1.5)], base: base)
        let session = RecordingSession(sources: Support.factory(microphone: mic, system: system))
        let folder = folder()

        try await session.start(configuration: RecordingConfiguration(mode: .inPerson), into: folder)
        let tracks = try await session.stop()

        #expect(system.startCount == 0)
        #expect(tracks.system == nil)
        #expect(tracks.mode == .inPerson)
        let micInfo = try #require(tracks.microphone)
        #expect(abs(micInfo.duration - 1.5) < 0.03)
        #expect(abs(tracks.duration - 1.5) < 0.03)
        #expect(Support.exists(tracks.mixURL))
        #expect(!Support.exists(folder.appending(path: "tracks/system.m4a")))
        #expect(abs(try Support.duration(tracks.mixURL) - 1.5) < 0.05)
    }

    @Test("Pendant la capture : CAF mono 24 kHz 16 bits lisible tel quel (comme après un plantage)")
    func rawCaptureIsReadableWhileRecording() async throws {
        defer { cleanUp() }
        let base = HostClock.now()
        let mic = FakeSource(.microphone, segments: [.sine(440, from: 0, duration: 1.0, rate: 48_000)], base: base)
        let session = RecordingSession(sources: Support.factory(microphone: mic))
        let folder = folder()
        try await session.start(configuration: RecordingConfiguration(mode: .inPerson), into: folder)

        let caf = folder.appending(path: "mic.caf")
        // Le vidage a lieu toutes les 50 ms.
        var size = 0
        for _ in 0..<40 where size < CAFWriter.headerSize + 40_000 {
            try await Task.sleep(for: .milliseconds(50))
            size = (try? FileManager.default.attributesOfItem(atPath: caf.path)[.size] as? Int) ?? 0
        }
        let file = try AVAudioFile(forReading: caf)
        #expect(file.fileFormat.sampleRate == 24_000)
        #expect(file.fileFormat.channelCount == 1)
        #expect(file.fileFormat.commonFormat == .pcmFormatInt16)
        #expect(file.length > 20_000)
        let manifest = try #require(CaptureManifest.read(from: folder.appending(path: "capture.json")))
        #expect(manifest.processID == getpid())
        #expect(manifest.firstHostTime(.microphone) == base)

        try await session.stop()
        #expect(!Support.exists(caf))
    }

    @Test("Redémarrage de source et changement de format : trou comblé par du silence, même fichier")
    func restartFillsGap() async throws {
        defer { cleanUp() }
        let base = HostClock.now()
        // 1 s à 48 kHz, 0,6 s sans rien (le moteur redémarre), puis 1 s à 16 kHz (nouveau micro).
        let mic = FakeSource(
            .microphone,
            segments: [.sine(440, from: 0, duration: 1.0, rate: 48_000), .sine(440, from: 1.6, duration: 1.0, rate: 16_000)],
            base: base,
            events: [.restarted(.microphone)]
        )
        let session = RecordingSession(sources: Support.factory(microphone: mic))
        let folder = folder()
        try await session.start(configuration: RecordingConfiguration(mode: .inPerson), into: folder)
        for _ in 0..<20 where session.notice == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(session.notice != nil)

        let tracks = try await session.stop()
        let micInfo = try #require(tracks.microphone)
        #expect(abs(micInfo.duration - 2.6) < 0.03)
        let audio = try Support.readMono(micInfo.url)
        #expect(Support.rms(audio, from: 0.1, to: 0.9) > 0.3)
        #expect(Support.rms(audio, from: 1.1, to: 1.5) < 0.01)
        #expect(Support.rms(audio, from: 1.7, to: 2.5) > 0.3)
        let onsetAfterGap = Support.onset((Array(audio.samples[Int(1.05 * audio.rate)...]), audio.rate))
        #expect(abs((onsetAfterGap ?? 0) + 1.05 - 1.6) < 0.03)
    }

    @Test("Dérive d'horloge : la piste est ramenée à la durée réellement écoulée")
    func correctsClockDrift() async throws {
        defer { cleanUp() }
        let base = HostClock.now()
        // Le périphérique livre 2 % d'échantillons de trop : 8 s de son nominal pour 7,84 s écoulées.
        var segment = FakeSegment.sine(440, from: 0, duration: 8.0, rate: 48_000)
        segment.clockPPM = 20_000
        let mic = FakeSource(.microphone, segments: [segment], base: base)
        let system = FakeSource(.system, segments: [.sine(660, from: 0, duration: 7.0, rate: 48_000)], base: base)
        let policy = DriftCorrectionPolicy(minimumDuration: 1, minimumPPM: 20, maximumPPM: 50_000)
        let session = RecordingSession(sources: Support.factory(microphone: mic, system: system), driftPolicy: policy)

        try await session.start(configuration: RecordingConfiguration(mode: .call), into: folder())
        let tracks = try await session.stop()

        let micInfo = try #require(tracks.microphone)
        let systemInfo = try #require(tracks.system)
        #expect(abs(micInfo.clockDriftPPM - 20_000) < 200)
        #expect(abs(micInfo.duration - 8.0 / 1.02) < 0.03)
        #expect(systemInfo.clockDriftPPM == 0)
        #expect(abs(systemInfo.duration - 7.0) < 0.03)
    }

    @Test("Niveaux du micro et du son du Mac, temps écoulé")
    func publishesLevelsAndElapsed() async throws {
        defer { cleanUp() }
        let base = HostClock.now()
        let mic = FakeSource(.microphone, segments: [.sine(440, from: 0, duration: 3, rate: 48_000, amplitude: 0.5)], pacing: .realtime, base: base)
        let system = FakeSource(.system, segments: [.silence(from: 0, duration: 3)], pacing: .realtime, base: base)
        let session = RecordingSession(sources: Support.factory(microphone: mic, system: system))
        let folder = folder()

        try await session.start(configuration: RecordingConfiguration(mode: .call), into: folder)
        try await Task.sleep(for: .milliseconds(700))

        // Sinusoïde d'amplitude 0,5 : RMS 0,354, soit -9 dB → 0,84 sur l'échelle de -55 dB.
        #expect(abs(session.microphoneLevel - 0.836) < 0.08)
        #expect(session.systemLevel == 0)
        #expect(session.elapsed > 0.4)
        #expect(session.elapsed < 3)

        await session.cancel()
        #expect(session.state == .idle)
        #expect(!Support.exists(folder))
    }

    @Test("Abandon : tout est jeté, y compris le dossier créé pour l'occasion")
    func cancelDiscardsEverything() async throws {
        defer { cleanUp() }
        let base = HostClock.now()
        let mic = FakeSource(.microphone, segments: [.sine(440, from: 0, duration: 1)], base: base)
        let system = FakeSource(.system, segments: [.sine(660, from: 0, duration: 1)], base: base)
        let session = RecordingSession(sources: Support.factory(microphone: mic, system: system))
        let folder = folder()

        try await session.start(configuration: RecordingConfiguration(mode: .call), into: folder)
        #expect(Support.exists(folder.appending(path: "mic.caf")))
        await session.cancel()

        #expect(session.state == .idle)
        #expect(!Support.exists(folder))
        #expect(mic.stopCount == 1)
        #expect(system.stopCount == 1)
    }

    @Test("Abandon dans un dossier existant : seuls nos fichiers disparaissent")
    func cancelKeepsForeignFiles() async throws {
        defer { cleanUp() }
        let folder = folder()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appending(path: "notes.txt"))
        let mic = FakeSource(.microphone, segments: [.sine(440, from: 0, duration: 1)], base: HostClock.now())
        let session = RecordingSession(sources: Support.factory(microphone: mic))

        try await session.start(configuration: RecordingConfiguration(mode: .inPerson), into: folder)
        await session.cancel()

        #expect(Support.exists(folder.appending(path: "notes.txt")))
        #expect(!Support.exists(folder.appending(path: "mic.caf")))
        #expect(!Support.exists(folder.appending(path: "capture.json")))
    }

    @Test("Source qui refuse de démarrer : message clair, rien ne reste, le micro est arrêté")
    func startFailureCleansUp() async throws {
        defer { cleanUp() }
        let base = HostClock.now()
        let mic = FakeSource(.microphone, segments: [.sine(440, from: 0, duration: 1)], base: base)
        let system = FakeSource(.system, segments: [], base: base, startError: .systemAudioDenied)
        let session = RecordingSession(sources: Support.factory(microphone: mic, system: system))
        let folder = folder()

        await #expect(throws: RecordingError.systemAudioDenied) {
            try await session.start(configuration: RecordingConfiguration(mode: .call), into: folder)
        }
        guard case .failed(let message) = session.state else {
            Issue.record("état inattendu : \(session.state)")
            return
        }
        #expect(message.contains("Réglages Système"))
        #expect(mic.stopCount == 1)
        #expect(!Support.exists(folder))
    }

    @Test("Rien reçu : l'arrêt le dit clairement et range tout (CAF vides, capture.json, dossier créé)")
    func nothingRecorded() async throws {
        defer { cleanUp() }
        let base = HostClock.now()
        let mic = FakeSource(.microphone, segments: [], base: base)
        let system = FakeSource(.system, segments: [], base: base)
        let session = RecordingSession(sources: Support.factory(microphone: mic, system: system))
        let folder = folder()
        try await session.start(configuration: RecordingConfiguration(mode: .call), into: folder)
        await #expect(throws: RecordingError.nothingRecorded) {
            try await session.stop()
        }
        #expect(session.state == .failed(RecordingError.nothingRecorded.errorDescription!))
        #expect(!Support.exists(folder))
        #expect(!session.isPreventingSleep)
        #expect(RecordingRecovery.interruptedFolders(in: root).isEmpty)
    }

    @Test("Rien reçu dans un dossier existant : nos fichiers partent, le dossier reste")
    func nothingRecordedKeepsExistingFolder() async throws {
        defer { cleanUp() }
        let folder = folder()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let mic = FakeSource(.microphone, segments: [], base: HostClock.now())
        let session = RecordingSession(sources: Support.factory(microphone: mic))
        try await session.start(configuration: RecordingConfiguration(mode: .inPerson), into: folder)
        await #expect(throws: RecordingError.nothingRecorded) { try await session.stop() }
        #expect(Support.exists(folder))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test("Piste faite que de zéros : signalée (hasSignal faux), l'autre non")
    func flagsSilentTracks() async throws {
        defer { cleanUp() }
        let base = HostClock.now()
        let mic = FakeSource(.microphone, segments: [.silence(from: 0, duration: 1)], base: base)
        let system = FakeSource(.system, segments: [.sine(660, from: 0, duration: 1)], base: base)
        let session = RecordingSession(sources: Support.factory(microphone: mic, system: system))
        try await session.start(configuration: RecordingConfiguration(mode: .call), into: folder())
        let tracks = try await session.stop()
        #expect(tracks.microphone?.hasSignal == false)
        #expect(tracks.system?.hasSignal == true)
    }

    @Test("Annulation d'écho : appliquée en Appel seulement, et notée dans capture.json", arguments: [
        (RecordingMode.call, true, true), (.call, false, false), (.inPerson, true, false), (.inPerson, false, false),
    ])
    func echoCancellationOnlyForCalls(mode: RecordingMode, requested: Bool, applied: Bool) async throws {
        defer { cleanUp() }
        let base = HostClock.now()
        let probe = EchoProbe()
        let mic = FakeSource(.microphone, segments: [.sine(440, from: 0, duration: 0.5)], base: base)
        let system = FakeSource(.system, segments: [.sine(660, from: 0, duration: 0.5)], base: base)
        let session = RecordingSession(sources: Support.factory(microphone: mic, system: system, echo: probe))
        let folder = folder()
        let configuration = RecordingConfiguration(mode: mode, echoCancellation: requested)
        #expect(configuration.effectiveEchoCancellation == applied)

        try await session.start(configuration: configuration, into: folder)
        #expect(probe.requested == applied)
        let manifest = try #require(CaptureManifest.read(from: folder.appending(path: "capture.json")))
        #expect(manifest.echoCancellation == applied)
        try await session.stop()
    }

    @Test("Veille et App Nap empêchées pendant l'enregistrement, libérées à l'arrêt, à l'abandon et à l'échec")
    func preventsSleepWhileRecording() async throws {
        defer { cleanUp() }
        let base = HostClock.now()
        let mic = FakeSource(.microphone, segments: [.sine(440, from: 0, duration: 0.5)], base: base)
        let session = RecordingSession(sources: Support.factory(microphone: mic))
        #expect(!session.isPreventingSleep)

        try await session.start(configuration: RecordingConfiguration(mode: .inPerson), into: folder())
        #expect(session.isPreventingSleep)
        try await session.stop()
        #expect(!session.isPreventingSleep)

        try await session.start(configuration: RecordingConfiguration(mode: .inPerson), into: folder())
        #expect(session.isPreventingSleep)
        await session.cancel()
        #expect(!session.isPreventingSleep)

        let refusing = FakeSource(.system, segments: [], base: base, startError: .systemAudioDenied)
        let failing = RecordingSession(sources: Support.factory(microphone: mic, system: refusing))
        await #expect(throws: RecordingError.systemAudioDenied) {
            try await failing.start(configuration: RecordingConfiguration(mode: .call), into: self.folder())
        }
        #expect(!failing.isPreventingSleep)
    }

    @Test("Abandon pendant le démarrage : la source qui finissait de démarrer est arrêtée, tout est rangé")
    func cancelWhilePreparing() async throws {
        defer { cleanUp() }
        let base = HostClock.now()
        let mic = FakeSource(.microphone, segments: [.sine(440, from: 0, duration: 1)], base: base,
                             startDelay: .milliseconds(300), stopDelay: .milliseconds(100))
        let session = RecordingSession(sources: Support.factory(microphone: mic))
        let folder = folder()

        let started = Task { try await session.start(configuration: RecordingConfiguration(mode: .inPerson), into: folder) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(session.state == .preparing)
        await session.cancel()
        await #expect(throws: CancellationError.self) { try await started.value }

        #expect(session.state == .idle)
        #expect(mic.stopCount >= 1)
        #expect(!Support.exists(folder))
        #expect(!session.isPreventingSleep)

        // Un nouvel enregistrement dans le même dossier démarre normalement, et rien ne vient le défaire.
        let next = FakeSource(.microphone, segments: [.sine(440, from: 0, duration: 0.5)], base: HostClock.now())
        let again = RecordingSession(sources: Support.factory(microphone: next))
        try await again.start(configuration: RecordingConfiguration(mode: .inPerson), into: folder)
        try await Task.sleep(for: .milliseconds(200))
        #expect(again.state == .recording)
        #expect(Support.exists(folder.appending(path: "mic.caf")))
        try await again.stop()
    }

    @Test("Garde-fous : arrêt sans enregistrement, double démarrage, dossier déjà utilisé")
    func guards() async throws {
        defer { cleanUp() }
        let mic = FakeSource(.microphone, segments: [.sine(440, from: 0, duration: 0.5)], base: HostClock.now())
        let session = RecordingSession(sources: Support.factory(microphone: mic))
        await #expect(throws: RecordingError.notRecording) { try await session.stop() }

        let folder = folder()
        try await session.start(configuration: RecordingConfiguration(mode: .inPerson), into: folder)
        await #expect(throws: RecordingError.alreadyRecording) {
            try await session.start(configuration: RecordingConfiguration(mode: .inPerson), into: self.folder())
        }
        try await session.stop()

        let other = RecordingSession(sources: Support.factory(microphone: FakeSource(.microphone, segments: [], base: 0)))
        await #expect(throws: RecordingError.folderNotEmpty) {
            try await other.start(configuration: RecordingConfiguration(mode: .inPerson), into: folder)
        }
    }

    private static let quickTiming = RecordingTiming(silentSystemAudioFirstCheck: 0.3, silentSystemAudioConfirmation: 0.6)

    @Test("Son du Mac muet alors qu'une app joue : doute exprimé après deux vérifications espacées, effacé quand le son arrive")
    func warnsWhenSystemAudioStaysSilent() async throws {
        defer { cleanUp() }
        let base = HostClock.now()
        let mic = FakeSource(.microphone, segments: [.sine(440, from: 0, duration: 4)], pacing: .realtime, base: base)
        // 2 s de silence parfait, puis le son arrive.
        let system = FakeSource(
            .system, segments: [.silence(from: 0, duration: 2), .sine(660, from: 2, duration: 2)], pacing: .realtime, base: base
        )
        let session = RecordingSession(
            sources: Support.factory(microphone: mic, system: system, playing: true), timing: Self.quickTiming
        )
        try await session.start(configuration: RecordingConfiguration(mode: .call), into: folder())

        // Première vérification positive vers 0,3 s : pas encore d'avertissement.
        try await Task.sleep(for: .milliseconds(600))
        #expect(session.notice == nil)
        // Seconde, au moins 0,6 s plus tard : le doute est exprimé.
        for _ in 0..<30 where session.notice == nil { try await Task.sleep(for: .milliseconds(50)) }
        #expect(session.notice == RecordingSession.silentSystemAudioNotice)
        #expect(session.notice?.contains("peut-être") == true)
        // Le son arrive à 2 s : l'avertissement disparaît.
        for _ in 0..<60 where session.notice != nil { try await Task.sleep(for: .milliseconds(50)) }
        #expect(session.notice == nil)
        await session.cancel()
    }

    @Test("Son du Mac muet mais rien ne joue : aucun avertissement")
    func noWarningWhenNothingPlays() async throws {
        defer { cleanUp() }
        let base = HostClock.now()
        let mic = FakeSource(.microphone, segments: [.sine(440, from: 0, duration: 2)], pacing: .realtime, base: base)
        let system = FakeSource(.system, segments: [.silence(from: 0, duration: 2)], pacing: .realtime, base: base)
        let session = RecordingSession(
            sources: Support.factory(microphone: mic, system: system, playing: false), timing: Self.quickTiming
        )
        try await session.start(configuration: RecordingConfiguration(mode: .call), into: folder())
        try await Task.sleep(for: .milliseconds(1500))
        #expect(session.notice == nil)
        await session.cancel()
    }

    @Test("App attendue : l'avertissement « ne joue pas de son » disparaît quand sa capture démarre")
    func clearsWaitingNoticeWhenAppPlays() async throws {
        defer { cleanUp() }
        let base = HostClock.now()
        let mic = FakeSource(.microphone, segments: [.sine(440, from: 0, duration: 1)], base: base)
        let system = FakeSource(.system, segments: [], base: base)
        let session = RecordingSession(sources: Support.factory(microphone: mic, system: system))
        try await session.start(
            configuration: RecordingConfiguration(mode: .call, systemAudio: .app(bundleID: "app.earfox.tests.absent")), into: folder()
        )
        system.emit(.waitingForApp("app.earfox.tests.absent"))
        for _ in 0..<20 where session.notice == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(session.notice?.contains("app.earfox.tests.absent") == true)

        system.emit(.appPlaying("app.earfox.tests.absent"))
        for _ in 0..<20 where session.notice != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(session.notice == nil)

        // Un autre avertissement n'est pas effacé par erreur.
        mic.emit(.restarted(.microphone))
        for _ in 0..<20 where session.notice == nil { try await Task.sleep(for: .milliseconds(10)) }
        system.emit(.appPlaying("app.earfox.tests.absent"))
        try await Task.sleep(for: .milliseconds(50))
        #expect(session.notice != nil)
        await session.cancel()
    }
}
