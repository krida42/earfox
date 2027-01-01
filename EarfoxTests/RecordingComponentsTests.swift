import AVFoundation
import CoreAudio
import Foundation
import Testing
@testable import Earfox

private typealias Support = RecordingTestSupport

/// Écrit `seconds` de sinusoïde 24 kHz dans un CAF de capture, sans le finaliser (comme au moment d'un plantage).
private func writeCapture(_ url: URL, seconds: Double, frequency: Double = 440, finish: Bool = false) throws {
    let writer = try CAFWriter(url: url, sampleRate: 24_000)
    let count = Int(seconds * 24_000)
    let samples = (0..<count).map { AudioLevel.int16(0.5 * Float(sin(2 * Double.pi * frequency * Double($0) / 24_000))) }
    try samples.withUnsafeBufferPointer { try writer.append($0) }
    if finish { try writer.finish() } else { writer.close() }
}

@Suite("Enregistrement : briques")
struct RecordingComponentsTests {
    // MARK: - CAF

    @Test("CAF : en-tête mono 24 kHz 16 bits, lisible avant et après finalisation, réparation d'un octet coupé")
    func cafWriterAndRepair() throws {
        let root = Support.makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "mic.caf")
        try writeCapture(url, seconds: 0.5)

        // Taille « inconnue » (-1) : lisible jusqu'à la fin du fichier.
        let header = try Data(contentsOf: url).prefix(CAFWriter.headerSize)
        #expect(header.prefix(4) == Data("caff".utf8))
        #expect(header[56..<64] == Data(repeating: 0xFF, count: 8))
        let unfinished = try AVAudioFile(forReading: url)
        #expect(unfinished.length == 12_000)
        #expect(unfinished.fileFormat.sampleRate == 24_000)
        #expect(unfinished.fileFormat.commonFormat == .pcmFormatInt16)
        #expect(unfinished.fileFormat.channelCount == 1)

        // Un échantillon à moitié écrit au moment du plantage.
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0x12]))
        try handle.close()
        #expect(try CAFWriter.repair(url: url) == 12_000)
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int
        #expect(size == CAFWriter.headerSize + 24_000)
        let repaired = try AVAudioFile(forReading: url)
        #expect(repaired.length == 12_000)
        let audio = try Support.readMono(url)
        #expect(abs(Support.rms(audio, from: 0, to: 0.5) - 0.354) < 0.01)

        // Finalisation normale : taille réelle inscrite.
        let finished = root.appending(path: "system.caf")
        try writeCapture(finished, seconds: 0.25, finish: true)
        #expect(try AVAudioFile(forReading: finished).length == 6_000)
        #expect(try Data(contentsOf: finished)[56..<64] == Data([0, 0, 0, 0, 0, 0, 0x2E, 0xE4]))   // 4 + 12 000
    }

    @Test("CAF : un fichier étranger n'est pas « réparé »")
    func repairRejectsForeignFiles() throws {
        let root = Support.makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "mic.caf")
        try Data(repeating: 7, count: 200).write(to: url)
        #expect(throws: CAFWriter.DamagedHeader(fileName: "mic.caf")) { try CAFWriter.repair(url: url) }
        #expect(try Data(contentsOf: url) == Data(repeating: 7, count: 200))
    }

    // MARK: - Tampon circulaire

    @Test("Tampon circulaire : un bloc reste entier, ordre et horodatages conservés")
    func ringKeepsBlocks() {
        let ring = CaptureRing(sampleCapacity: 10_000, recordCapacity: 16)
        let samples = (0..<2500).map(Float.init)
        samples.withUnsafeBufferPointer { ring.write($0, sampleRate: 48_000, hostTime: 1_000_000) }
        samples.withUnsafeBufferPointer { ring.write(UnsafeBufferPointer(rebasing: $0[0..<128]), sampleRate: 44_100, hostTime: 2_000_000) }

        var chunks: [(UInt64, Double, [Float])] = []
        #expect(ring.drain { chunks.append(($0.hostTime, $0.sampleRate, Array($0.samples))) } == 2)
        #expect(chunks.map(\.2.count) == [2500, 128])
        #expect(chunks[0].2 == samples)
        #expect(chunks[0].0 == 1_000_000 && chunks[0].1 == 48_000)
        #expect(chunks[1].0 == 2_000_000 && chunks[1].1 == 44_100)
        #expect(ring.drain { _ in } == 0)
        #expect(ring.droppedFrames == 0)
    }

    @Test("Tampon circulaire : un bloc à cheval sur la fin est coupé en deux, l'horodatage suit")
    func ringWrapsAround() {
        let ring = CaptureRing(sampleCapacity: 1000, recordCapacity: 8)
        let first = [Float](repeating: 1, count: 700)
        first.withUnsafeBufferPointer { ring.write($0, sampleRate: 1000, hostTime: 0) }
        ring.drain { _ in }
        let second = (0..<700).map(Float.init)
        second.withUnsafeBufferPointer { ring.write($0, sampleRate: 1000, hostTime: 5_000) }
        var chunks: [(UInt64, [Float])] = []
        ring.drain { chunks.append(($0.hostTime, Array($0.samples))) }
        #expect(chunks.map(\.1.count) == [300, 400])
        #expect(chunks.flatMap(\.1) == second)
        #expect(chunks[0].0 == 5_000)
        #expect(chunks[1].0 == 5_000 + HostClock.ticks(0.3))
    }

    @Test("Tampon circulaire plein : le bloc qui ne tient pas est jeté entier et compté, jamais d'attente")
    func ringDropsWhenFull() {
        let ring = CaptureRing(sampleCapacity: 1000, recordCapacity: 8)
        let samples = [Float](repeating: 1, count: 700)
        samples.withUnsafeBufferPointer { ring.write($0, sampleRate: 1000, hostTime: 0) }
        samples.withUnsafeBufferPointer { ring.write($0, sampleRate: 1000, hostTime: 0) }
        #expect(ring.droppedFrames == 700)
        var received = 0
        ring.drain { received += $0.samples.count }
        #expect(received == 700)
        // De la place à nouveau.
        samples.withUnsafeBufferPointer { ring.write($0, sampleRate: 1000, hostTime: 0) }
        ring.drain { received += $0.samples.count }
        #expect(received == 1400)
        // Trop d'en-têtes : petits blocs au-delà de la capacité des en-têtes.
        let headers = CaptureRing(sampleCapacity: 1000, recordCapacity: 4)
        for _ in 0..<6 { samples.withUnsafeBufferPointer { headers.write(UnsafeBufferPointer(rebasing: $0[0..<10]), sampleRate: 1000, hostTime: 0) } }
        #expect(headers.droppedFrames == 20)
    }

    @Test("Tampon circulaire : au moins 20 s d'avance à 48 kHz, des blocs de 128 à 4 800 échantillons", arguments: [128, 480, 512, 4800])
    func ringCapacity(block: Int) {
        let ring = CaptureRing()
        let samples = [Float](repeating: 0.1, count: block)
        var writes = 0
        while ring.droppedFrames == 0 {
            samples.withUnsafeBufferPointer { ring.write($0, sampleRate: 48_000, hostTime: 0) }
            writes += 1
        }
        let seconds = Double((writes - 1) * block) / 48_000
        #expect(seconds >= 20, "blocs de \(block) : \(seconds) s")
    }

    // MARK: - Niveaux et rééchantillonnage

    @Test("Niveaux : échelle en dB de -55 à 0")
    func levels() {
        #expect(AudioLevel.normalized(rms: 0) == 0)
        #expect(AudioLevel.normalized(rms: .nan) == 0)
        #expect(AudioLevel.normalized(rms: 1) == 1)
        #expect(AudioLevel.normalized(rms: 2) == 1)
        #expect(AudioLevel.normalized(rms: 0.0001) == 0)          // -80 dB
        #expect(abs(AudioLevel.normalized(rms: 0.1) - (1 - 20.0 / 55)) < 0.001)   // -20 dB
        let sine = (0..<4800).map { 0.5 * Float(sin(2 * Double.pi * 440 * Double($0) / 48_000)) }
        let rms = sine.withUnsafeBufferPointer { AudioLevel.rms($0) }
        #expect(abs(rms - 0.3536) < 0.001)
        #expect(abs(AudioLevel.normalized(rms: rms) - 0.836) < 0.005)
        #expect(AudioLevel.int16(1.5) == 32767)
        #expect(AudioLevel.int16(-1.5) == -32767)
        #expect(AudioLevel.int16(.nan) == 0)
    }

    @Test("Rééchantillonnage par blocs : 48 kHz et 44,1 kHz → 24 kHz, durée conservée")
    func resamplerKeepsDuration() throws {
        for rate in [48_000.0, 44_100.0, 16_000.0, 24_000.0] {
            let resampler = try StreamResampler(inputRate: rate, outputRate: 24_000)
            var output: [Float] = []
            let block = Int(rate / 100)
            let input = (0..<Int(rate)).map { 0.5 * Float(sin(2 * Double.pi * 440 * Double($0) / rate)) }
            var index = 0
            while index < input.count {
                let end = min(input.count, index + block)
                try input[index..<end].withUnsafeBufferPointer { try resampler.process($0) { output.append(contentsOf: $0) } }
                index = end
            }
            try resampler.finish { output.append(contentsOf: $0) }
            #expect(abs(output.count - 24_000) <= 2, "\(rate) Hz → \(output.count) échantillons")
            let rms = output[1000..<23_000].withUnsafeBufferPointer { AudioLevel.rms($0) }
            #expect(abs(rms - 0.354) < 0.01)
        }
    }

    @Test("Limiteur du mixage : transparent sous 0,9, jamais au-delà de 1")
    func softLimiter() {
        #expect(RecordingFinalizer.softLimit(0.5) == 0.5)
        #expect(RecordingFinalizer.softLimit(-0.9) == -0.9)
        #expect(RecordingFinalizer.softLimit(1.6) < 1)
        #expect(RecordingFinalizer.softLimit(1.6) > 0.95)
        #expect(RecordingFinalizer.softLimit(-3) >= -1)
        #expect(RecordingFinalizer.softLimit(1.0) < 1)
    }

    @Test("Dérive d'horloge : corrigée seulement si longue, mesurable et plausible")
    func driftPolicy() {
        let ticks = HostClock.ticks(600)
        func summary(frames: Int, elapsed: UInt64 = ticks) -> TrackSummary {
            TrackSummary(track: .microphone, firstHostTime: 1_000, endHostTime: 1_000 + elapsed, frames: frames,
                         gaps: 0, gapDuration: 0, droppedFrames: 0, hasSignal: true)
        }
        let policy = DriftCorrectionPolicy.standard
        // 10 minutes, 50 ppm de trop.
        let drift = policy.drift(for: summary(frames: Int(600 * 24_000 * 1.00005)))
        #expect(abs((drift ?? 0) - 50) < 1)
        #expect(policy.drift(for: summary(frames: Int(600 * 24_000 * 1.000005))) == nil)   // 5 ppm : négligeable
        #expect(policy.drift(for: summary(frames: Int(600 * 24_000 * 1.01))) == nil)       // 1 % : mesure aberrante
        #expect(policy.drift(for: summary(frames: 24_000 * 60, elapsed: HostClock.ticks(59.9))) == nil)   // trop court
        #expect(DriftCorrectionPolicy.disabled.drift(for: summary(frames: Int(600 * 24_000 * 1.00005))) == nil)
    }

    // MARK: - Processus audio et apps

    @Test("Rattachement d'un processus à son app : assistants, paquet, compagnons")
    func processMatching() {
        func process(_ bundleID: String?, path: String? = nil) -> AudioProcessSnapshot {
            AudioProcessSnapshot(objectID: 1, pid: 42, bundleID: bundleID, executablePath: path, isRunningOutput: true)
        }
        let bundles = [
            "/Applications/Google Chrome.app": "com.google.Chrome",
            "/Applications/zoom.us.app": "us.zoom.xos",
        ]
        let lookup: (String) -> String? = { bundles[$0] }
        let chromeHelperPath = "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/140/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"

        let canaryHelperPath = "/Applications/Google Chrome Canary.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/140/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"
        let bundlesWithCanary = bundles.merging(["/Applications/Google Chrome Canary.app": "com.google.Chrome.canary"]) { $1 }
        let lookupWithCanary: (String) -> String? = { bundlesWithCanary[$0] }

        #expect(AudioProcessCatalog.matches(process("com.google.Chrome"), app: "com.google.Chrome", bundleIDOfApp: lookup))
        // Assistant reconnu par son chemin dans le paquet de Chrome, même sans bundle ID.
        #expect(AudioProcessCatalog.matches(process(nil, path: chromeHelperPath), app: "com.google.Chrome", bundleIDOfApp: lookup))
        #expect(AudioProcessCatalog.matches(process("com.google.Chrome.helper", path: chromeHelperPath), app: "com.google.Chrome", bundleIDOfApp: lookup))
        // Chrome Canary (bundle ID préfixé par celui de Chrome) n'est jamais pris pour Chrome.
        #expect(!AudioProcessCatalog.matches(process("com.google.Chrome.canary", path: "/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary"), app: "com.google.Chrome", bundleIDOfApp: lookupWithCanary))
        #expect(!AudioProcessCatalog.matches(process("com.google.Chrome.canary.helper", path: canaryHelperPath), app: "com.google.Chrome", bundleIDOfApp: lookupWithCanary))
        #expect(AudioProcessCatalog.matches(process("com.google.Chrome.canary.helper", path: canaryHelperPath), app: "com.google.Chrome.canary", bundleIDOfApp: lookupWithCanary))
        // Chemin inconnu : seul un assistant `<app>.helper…` est rattaché.
        #expect(AudioProcessCatalog.matches(process("com.google.Chrome.helper"), app: "com.google.Chrome", bundleIDOfApp: lookup))
        #expect(AudioProcessCatalog.matches(process("com.google.Chrome.helper.Renderer"), app: "com.google.Chrome", bundleIDOfApp: lookup))
        #expect(!AudioProcessCatalog.matches(process("com.google.Chrome.canary"), app: "com.google.Chrome", bundleIDOfApp: lookup))
        #expect(!AudioProcessCatalog.matches(process("com.google.Chrome.canary.helper"), app: "com.google.Chrome", bundleIDOfApp: lookup))
        // Compagnons : avconferenced pour FaceTime (provisoire) ; le processus GPU de WebKit n'est à personne.
        #expect(AudioProcessCatalog.matches(process("com.apple.avconferenced"), app: "com.apple.FaceTime", bundleIDOfApp: lookup))
        #expect(!AudioProcessCatalog.matches(process("com.apple.WebKit.GPU", path: "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.GPU.xpc/Contents/MacOS/com.apple.WebKit.GPU"), app: "com.apple.Safari", bundleIDOfApp: lookup))
        #expect(!AudioProcessCatalog.matches(process("us.zoom.xos"), app: "com.google.Chrome", bundleIDOfApp: lookup))
        #expect(!AudioProcessCatalog.matches(process(nil), app: "com.google.Chrome", bundleIDOfApp: lookup))

        #expect(AudioProcessCatalog.ownerBundleID(of: process("com.google.Chrome.helper", path: chromeHelperPath), bundleIDOfApp: lookup) == "com.google.Chrome")
        #expect(AudioProcessCatalog.ownerBundleID(of: process("com.apple.avconferenced", path: "/usr/libexec/avconferenced"), bundleIDOfApp: lookup) == "com.apple.FaceTime")
        #expect(AudioProcessCatalog.ownerBundleID(of: process("com.example.daemon", path: "/usr/libexec/daemon"), bundleIDOfApp: lookup) == "com.example.daemon")
        #expect(AudioProcessCatalog.ownerBundleID(of: process("com.google.Chrome.helper.Renderer"), bundleIDOfApp: lookup) == "com.google.Chrome")

        #expect(AudioProcessCatalog.outermostAppPath(chromeHelperPath) == "/Applications/Google Chrome.app")
        #expect(AudioProcessCatalog.outermostAppPath("/usr/libexec/avconferenced") == nil)
    }

    /// Lecture seule de la liste des processus Core Audio : aucune autorisation, aucune capture.
    @Test("Liste des processus audio du système (lecture seule)")
    func readsProcessList() {
        let snapshots = AudioProcessCatalog.snapshots()
        #expect(snapshots.allSatisfy { $0.pid > 0 && $0.objectID != AudioObjectID(kAudioObjectUnknown) })
        #expect(AudioProcessCatalog.tapProcesses(for: .app(bundleID: "app.earfox.tests.absent")).isEmpty)
        #expect(!AudioProcessCatalog.isPlaying(.app(bundleID: "app.earfox.tests.absent")))
    }

    // MARK: - Redémarrages et autorisations

    /// Le chemin réel des deux sources : `schedule` à chaque notification, `fire` quand la tentative commence,
    /// puis `recordRestart` (vraie reconstruction), `recordSuccess` (simple mise à jour) ou `recordFailure`.
    @Test("Redémarrages : regroupés, espacés après un échec, freinés en rafale, échéance jamais avancée")
    func restartScheduler() {
        var scheduler = RestartScheduler()
        func same(_ a: TimeInterval, _ b: TimeInterval) -> Bool { abs(a - b) < 1e-9 }
        // Notifications rapprochées : regroupées, l'échéance recule mais n'avance jamais.
        #expect(same(scheduler.schedule(now: 100), 100.3))
        #expect(same(scheduler.schedule(now: 100.1), 100.4))
        scheduler.fire()
        #expect(scheduler.deadline == nil)

        // Échec : attente croissante ; une mise à jour notifiée juste après ne la raccourcit pas.
        scheduler.recordFailure()
        #expect(same(scheduler.schedule(now: 101), 101.5))
        scheduler.fire()
        scheduler.recordFailure()
        scheduler.recordFailure()
        #expect(same(scheduler.schedule(now: 102), 104))
        #expect(same(scheduler.schedule(now: 102.2), 104.2))
        scheduler.fire()
        for _ in 0..<5 { scheduler.recordFailure() }
        #expect(scheduler.nextDelay(now: 105) == RestartScheduler.maximumBackoff)

        // Les simples mises à jour ne comptent pas comme redémarrages.
        scheduler.recordSuccess()
        #expect(scheduler.failures == 0)
        for _ in 0..<10 { scheduler.recordSuccess() }
        #expect(scheduler.nextDelay(now: 106) == RestartScheduler.debounce)

        // 6 vraies reconstructions en 20 s : frein de 5 s.
        for second in 0..<6 {
            _ = scheduler.schedule(now: 200 + Double(second))
            scheduler.fire()
            scheduler.recordRestart(now: 200 + Double(second))
        }
        let braked = scheduler.schedule(now: 219)
        #expect(same(braked, 224))
        // À 220,5 la première reconstruction sort de la fenêtre : le délai proposé redevient court,
        // mais l'échéance déjà prévue n'est pas avancée.
        #expect(scheduler.nextDelay(now: 220.5) == RestartScheduler.debounce)
        #expect(same(scheduler.schedule(now: 220.5), 224))
        scheduler.fire()
        #expect(same(scheduler.schedule(now: 230), 230.3))
    }

    @Test("'nope' à la création du tap : une seconde chance avec un instantané neuf, puis l'erreur")
    func tapSecondChance() throws {
        var calls: [[AudioObjectID]] = []
        // Premier essai refusé, second accepté avec la nouvelle liste.
        var built = try SystemAudioTapSource.buildWithSecondChance(
            selection: .app(bundleID: "us.zoom.xos"), processes: [1, 2], snapshot: { [2, 3] },
            build: { calls.append($0); if calls.count == 1 { throw RecordingError.systemAudioDenied } }
        )
        #expect(built)
        #expect(calls == [[1, 2], [2, 3]])

        // L'échec persiste : l'erreur remonte.
        calls = []
        #expect(throws: RecordingError.systemAudioDenied) {
            try SystemAudioTapSource.buildWithSecondChance(
                selection: .allApps, processes: [9], snapshot: { [9] },
                build: { calls.append($0); throw RecordingError.systemAudioDenied }
            )
        }
        #expect(calls.count == 2)

        // Une autre erreur n'est pas réessayée.
        calls = []
        #expect(throws: RecordingError.systemAudioFailed("x")) {
            try SystemAudioTapSource.buildWithSecondChance(
                selection: .allApps, processes: [9], snapshot: { [9] },
                build: { calls.append($0); throw RecordingError.systemAudioFailed("x") }
            )
        }
        #expect(calls.count == 1)

        // L'app choisie n'a plus de processus : on l'attend au lieu d'insister.
        calls = []
        built = try SystemAudioTapSource.buildWithSecondChance(
            selection: .app(bundleID: "us.zoom.xos"), processes: [4], snapshot: { [] },
            build: { calls.append($0); throw RecordingError.systemAudioDenied }
        )
        #expect(!built)
        #expect(calls == [[4]])
    }

    @Test("Mac sans micro : « aucun micro » avant même de créer le moteur (lecture seule de l'entrée par défaut)")
    func requiresInputDevice() throws {
        #expect(throws: RecordingError.noMicrophone) { try MicrophoneSource.requireInputDevice(nil) }
        #expect(throws: RecordingError.noMicrophone) { try MicrophoneSource.requireInputDevice(AudioObjectID(kAudioObjectUnknown)) }
        try MicrophoneSource.requireInputDevice(42)
        // Simple lecture d'une propriété du système : aucune capture, aucune demande d'autorisation.
        _ = MicrophoneSource.defaultInputDeviceID()
    }

    @Test("Écriture forcée sur le disque d'un fichier et d'un dossier")
    func fullSync() throws {
        let root = Support.makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "audio.m4a")
        try Data("x".utf8).write(to: file)
        #expect(RecordingFinalizer.fullSync(file))
        #expect(RecordingFinalizer.fullSync(root))
        #expect(!RecordingFinalizer.fullSync(root.appending(path: "absent")))
    }

    @Test("Erreurs du son du Mac traduites en messages clairs")
    func systemAudioErrors() {
        #expect(RecordingPermissions.systemAudioError(status: kAudioDevicePermissionsError) == .systemAudioDenied)
        #expect(RecordingPermissions.systemAudioError(status: kAudioHardwareIllegalOperationError) == .systemAudioDenied)
        guard case .systemAudioFailed(let detail) = RecordingPermissions.systemAudioError(status: kAudioHardwareUnspecifiedError) else {
            Issue.record("erreur non traduite")
            return
        }
        #expect(detail.contains("'what'"))
        #expect(RecordingPermissions.fourCharacterCode(-50) == "-50")
        let denied = RecordingError.systemAudioDenied.errorDescription ?? ""
        #expect(denied.contains("Réglages Système › Confidentialité et sécurité"))
        #expect((RecordingError.microphoneDenied.errorDescription ?? "").contains("Micro"))
    }
}

@Suite("Enregistrement : récupération après un plantage")
struct RecordingRecoveryTests {
    let root = Support.makeTemporaryRoot()

    private func makeCrashedFolder(_ name: String, pid: Int32 = 999_999, systemDelay: Double? = 0.25, manifest: Bool = true) throws -> URL {
        let folder = root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try writeCapture(folder.appending(path: "mic.caf"), seconds: 1.0)
        if systemDelay != nil {
            try writeCapture(folder.appending(path: "system.caf"), seconds: 1.5, frequency: 660)
        }
        // Un demi-échantillon écrit au moment du plantage.
        let handle = try FileHandle(forWritingTo: folder.appending(path: "mic.caf"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0x01]))
        try handle.close()
        if manifest {
            var capture = CaptureManifest(
                startedAt: Date(timeIntervalSince1970: 1_800_000_000),
                configuration: RecordingConfiguration(mode: systemDelay == nil ? .inPerson : .call),
                processID: pid
            )
            capture.firstHostTimes["mic"] = 5_000_000
            if let systemDelay { capture.firstHostTimes["system"] = 5_000_000 + HostClock.ticks(systemDelay) }
            try capture.write(to: folder.appending(path: "capture.json"))
        }
        return folder
    }

    @Test("Un dossier avec des CAF sans m4a est finalisé : pistes alignées, CAF supprimés")
    func recoversCrashedCall() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try makeCrashedFolder("crash")
        #expect(RecordingRecovery.interruptedFolders(in: root) == [folder])

        // Le vrai chemin du lancement (`LibraryStore.recoverInterruptedCaptures`).
        let attempt = await LibraryStore.recoverCaptures(in: root, appVersion: "test")
        #expect(attempt.recovered.count == 1)
        #expect(attempt.failed.isEmpty)
        let tracks = try #require(attempt.recovered.first)
        #expect(tracks.recovered)
        #expect(tracks.mode == .call)
        #expect(tracks.startedAt == Date(timeIntervalSince1970: 1_800_000_000))
        let micInfo = try #require(tracks.microphone)
        let systemInfo = try #require(tracks.system)
        #expect(micInfo.leadingSilence == 0)
        #expect(abs(systemInfo.leadingSilence - 0.25) < 0.001)
        #expect(abs(micInfo.duration - 1.0) < 0.01)
        #expect(abs(systemInfo.duration - 1.75) < 0.01)
        #expect(abs(tracks.duration - 1.75) < 0.01)
        for url in [micInfo.url, systemInfo.url, tracks.mixURL] {
            #expect(Support.exists(url))
        }
        #expect(micInfo.hasSignal && systemInfo.hasSignal)
        let system = try Support.readMono(systemInfo.url)
        #expect(abs((Support.onset(system) ?? 0) - 0.25) < 0.03)
        for name in ["mic.caf", "system.caf", "capture.json"] {
            #expect(!Support.exists(folder.appending(path: name)))
        }
        #expect(RecordingRecovery.interruptedFolders(in: root).isEmpty)
    }

    @Test("Jamais la capture d'un Earfox vivant (celui-ci)")
    func skipsLiveCapture() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try makeCrashedFolder("live", pid: getpid())
        let crashed = try makeCrashedFolder("crashed")
        #expect(RecordingRecovery.interruptedFolders(in: root) == [crashed])
        #expect(RecordingRecovery.isLiveEarfox(pid: getpid()))
        #expect(!RecordingRecovery.isLiveEarfox(pid: 999_999))
        #expect(!RecordingRecovery.isLiveEarfox(pid: 0))
    }

    @Test("capture.json perdu : finalisé quand même, sans décalage")
    func recoversWithoutManifest() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try makeCrashedFolder("nomanifest", manifest: false)
        let tracks = try RecordingRecovery.recover(folder: folder)
        #expect(tracks.mode == .call)
        #expect(tracks.system?.leadingSilence == 0)
        #expect(abs(tracks.duration - 1.5) < 0.01)
    }

    @Test("Encodage terminé juste avant le plantage : les CAF restants sont rangés, rien n'est réencodé")
    func cleansLeftovers() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try makeCrashedFolder("done", systemDelay: nil)
        try Data("m4a".utf8).write(to: folder.appending(path: "audio.m4a"))
        #expect(RecordingRecovery.interruptedFolders(in: root).isEmpty)

        let attempt = await LibraryStore.recoverCaptures(in: root, appVersion: "test")
        #expect(attempt.recovered.isEmpty && attempt.failed.isEmpty)
        #expect(!Support.exists(folder.appending(path: "mic.caf")))
        #expect(!Support.exists(folder.appending(path: "capture.json")))
        #expect(try Data(contentsOf: folder.appending(path: "audio.m4a")) == Data("m4a".utf8))
    }

    @Test("Capture vide (en-tête seul) : cas terminal, tout est rangé, sans bandeau d'échec, jamais réessayé")
    func emptyCaptureIsTerminal() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "empty", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try CAFWriter(url: folder.appending(path: "mic.caf"), sampleRate: 24_000).close()
        try CAFWriter(url: folder.appending(path: "system.caf"), sampleRate: 24_000).close()
        let manifest = CaptureManifest(startedAt: .now, configuration: RecordingConfiguration(mode: .call), processID: 999_998)
        try manifest.write(to: folder.appending(path: "capture.json"))

        #expect(throws: RecordingError.nothingRecorded) { try RecordingRecovery.recover(folder: folder) }
        // Le vrai chemin du lancement : ni récupéré, ni listé en échec (pas de bandeau), dossier rangé.
        try CAFWriter(url: folder.appending(path: "mic.caf"), sampleRate: 24_000).close()
        let first = await LibraryStore.recoverCaptures(in: root, appVersion: "test")
        #expect(first.recovered.isEmpty)
        #expect(first.failed.isEmpty)
        #expect(!Support.exists(folder))
        let again = await LibraryStore.recoverCaptures(in: root, appVersion: "test")
        #expect(again.recovered.isEmpty && again.failed.isEmpty)
    }

    @Test("En-tête abîmé : le fichier est mis de côté, le reste est finalisé, jamais réessayé ; seul, il reste listé")
    func damagedHeaderIsSetAside() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try makeCrashedFolder("damaged")
        let mic = folder.appending(path: "mic.caf")
        var bytes = try Data(contentsOf: mic)
        bytes.replaceSubrange(0..<4, with: Data("oops".utf8))
        try bytes.write(to: mic)

        let first = await LibraryStore.recoverCaptures(in: root, appVersion: "test")
        let tracks = try #require(first.recovered.first)
        #expect(tracks.microphone == nil)
        #expect(tracks.system?.hasSignal == true)
        #expect(Support.exists(folder.appending(path: "mic.caf.damaged")))
        #expect(!Support.exists(mic))
        // Récupéré (audio.m4a présent) : pas un échec.
        #expect(first.failed.isEmpty)
        let again = await LibraryStore.recoverCaptures(in: root, appVersion: "test")
        #expect(again.recovered.isEmpty && again.failed.isEmpty)

        // Seule piste abîmée : rien à finaliser (cas terminal), la capture est rangée, le fichier abîmé reste,
        // plus jamais repris, mais le dossier reste listé à chaque lancement : rien ne disparaît en silence.
        let alone = root.appending(path: "alone", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: alone, withIntermediateDirectories: true)
        try Data(repeating: 3, count: 500).write(to: alone.appending(path: "mic.caf"))
        let second = await LibraryStore.recoverCaptures(in: root, appVersion: "test")
        #expect(second.recovered.isEmpty)
        #expect(second.failed.map(\.lastPathComponent) == ["alone"])
        #expect(Support.exists(alone.appending(path: "mic.caf.damaged")))
        #expect(!Support.exists(alone.appending(path: LibraryStore.RecoveryFailure.fileName)))
        let third = await LibraryStore.recoverCaptures(in: root, appVersion: "test")
        #expect(third.recovered.isEmpty)
        #expect(third.failed.map(\.lastPathComponent) == ["alone"])
        #expect(RecordingRecovery.damagedFolders(in: root).map(\.lastPathComponent) == ["alone"])
    }

    @Test("Les dossiers ordinaires de la bibliothèque sont ignorés")
    func ignoresOrdinaryFolders() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "imported", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: folder.appending(path: "recording.json"))
        try Data("x".utf8).write(to: folder.appending(path: "audio.mp3"))
        #expect(RecordingRecovery.interruptedFolders(in: root).isEmpty)
    }
}
