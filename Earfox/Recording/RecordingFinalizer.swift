import AVFoundation
import Darwin
import Foundation
import Synchronization

// MARK: - capture.json

/// Métadonnées d'une capture en cours, dans `capture.json` à côté des CAF. Sert à finaliser après un plantage.
nonisolated struct CaptureManifest: Codable, Equatable, Sendable {
    var formatVersion = 1
    var startedAt: Date
    var configuration: RecordingConfiguration
    /// Processus qui enregistre : la récupération ne touche jamais à une capture encore en cours.
    var processID: Int32
    var sampleRate: Double
    /// Annulation d'écho réellement appliquée au micro (`RecordingConfiguration.effectiveEchoCancellation`).
    var echoCancellation: Bool
    /// Heure hôte (`mach_absolute_time`) du premier échantillon de chaque piste, clé `RecordingTrack.rawValue`.
    /// Sert à aligner les pistes : la plus tardive reçoit du silence en tête.
    var firstHostTimes: [String: UInt64] = [:]

    init(startedAt: Date, configuration: RecordingConfiguration, processID: Int32, sampleRate: Double = RecordingFiles.sampleRate) {
        self.startedAt = startedAt
        self.configuration = configuration
        self.processID = processID
        self.sampleRate = sampleRate
        echoCancellation = configuration.effectiveEchoCancellation
    }

    func firstHostTime(_ track: RecordingTrack) -> UInt64? { firstHostTimes[track.rawValue] }

    static func read(from url: URL) -> CaptureManifest? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(CaptureManifest.self, from: data)
    }

    func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

/// `capture.json` partagé entre les deux pistes, réécrit à chaque changement (rare : au premier échantillon).
nonisolated final class CaptureManifestFile: Sendable {
    let url: URL
    private let state: Mutex<CaptureManifest>

    init(url: URL, manifest: CaptureManifest) throws {
        self.url = url
        state = Mutex(manifest)
        try manifest.write(to: url)
    }

    var manifest: CaptureManifest { state.withLock { $0 } }

    func setFirstHostTime(_ hostTime: UInt64, for track: RecordingTrack) {
        let url = url
        state.withLock { manifest in
            guard manifest.firstHostTimes[track.rawValue] == nil else { return }
            manifest.firstHostTimes[track.rawValue] = hostTime
            try? manifest.write(to: url)
        }
    }
}

// MARK: - Dérive d'horloge

/// Le micro et la sortie audio ont chacun leur horloge à quartz : sur une heure, elles peuvent s'écarter de
/// quelques dixièmes de seconde (typiquement 20 à 100 millionièmes). À l'arrêt, on compare la durée écrite de
/// chaque piste à la durée réellement écoulée selon l'horloge hôte (commune aux deux) et on rééchantillonne
/// légèrement la piste pour qu'elles coïncident. Les enregistrements courts ne sont pas corrigés (mesure trop
/// imprécise et écart négligeable), ni ceux récupérés après un plantage (la fin n'est pas connue).
nonisolated struct DriftCorrectionPolicy: Equatable, Sendable {
    var minimumDuration: TimeInterval = 120
    var minimumPPM: Double = 20
    /// Au-delà, c'est une erreur de mesure, pas une dérive : on ne touche à rien.
    var maximumPPM: Double = 2_000

    static let standard = DriftCorrectionPolicy()
    static let disabled = DriftCorrectionPolicy(minimumDuration: .infinity)

    /// Dérive mesurée en millionièmes (positive si la piste est trop longue), ou nil si on ne corrige pas.
    func drift(for summary: TrackSummary) -> Double? {
        guard let first = summary.firstHostTime, let end = summary.endHostTime, end > first, summary.frames > 0 else { return nil }
        let elapsed = HostClock.seconds(end - first)
        guard elapsed >= minimumDuration else { return nil }
        let ppm = (summary.duration / elapsed - 1) * 1_000_000
        guard abs(ppm) >= minimumPPM, abs(ppm) <= maximumPPM else { return nil }
        return ppm
    }
}

// MARK: - Encodage

/// Transforme les CAF d'un dossier en `tracks/*.m4a` + `audio.m4a`, alignés, puis supprime les CAF.
nonisolated enum RecordingFinalizer {
    static let blockFrames = 8192

    /// Finalise le dossier. `summaries` vient de l'arrêt normal (nil après un plantage : pas de correction de dérive).
    /// En cas d'échec, les CAF restent en place : on pourra réessayer.
    static func finalize(
        folder: URL,
        manifest: CaptureManifest,
        summaries: [RecordingTrack: TrackSummary]? = nil,
        policy: DriftCorrectionPolicy = .standard,
        recovered: Bool = false
    ) throws -> RecordedTracks {
        let fm = FileManager.default

        // Pistes qui ont reçu quelque chose, avec leur heure de départ.
        struct Input {
            let track: RecordingTrack
            let caf: URL
            let firstHostTime: UInt64?
            let drift: Double
        }
        var inputs: [Input] = []
        for track in RecordingTrack.allCases {
            let caf = folder.appending(path: track.captureFileName)
            guard fm.fileExists(atPath: caf.path) else { continue }
            let frames: Int
            do {
                frames = try CAFWriter.repair(url: caf)
            } catch is CAFWriter.DamagedHeader {
                // En-tête abîmé : on met le fichier de côté (`mic.caf.damaged`) au lieu de buter dessus à chaque
                // lancement, et on finalise ce qui reste.
                setAside(caf)
                continue
            }
            guard frames > 0 else { continue }
            let first = manifest.firstHostTime(track) ?? summaries?[track]?.firstHostTime
            let drift = summaries?[track].flatMap { policy.drift(for: $0) } ?? 0
            inputs.append(Input(track: track, caf: caf, firstHostTime: first, drift: drift))
        }
        guard !inputs.isEmpty else {
            // Rien à finaliser, ni maintenant ni plus tard : on range pour que la récupération ne recommence pas.
            discardCapture(in: folder)
            throw RecordingError.nothingRecorded
        }

        // Silence de tête de chaque piste. Sans heure de départ pour l'une d'elles (capture.json perdu),
        // on suppose un départ commun.
        let starts = inputs.compactMap(\.firstHostTime)
        let origin = starts.min() ?? 0
        let canAlign = starts.count == inputs.count
        let tracksFolder = folder.appending(path: RecordingFiles.tracksFolder, directoryHint: .isDirectory)
        try fm.createDirectory(at: tracksFolder, withIntermediateDirectories: true)

        struct Output {
            let input: Input
            let reader: AlignedTrackReader
            let writer: AVAudioFile
            let partial: URL
            let final: URL
            let leadingSilence: TimeInterval
            var frames = 0
            var hasSignal = false
        }
        var outputs: [Output] = []
        var mixWriter: AVAudioFile?
        let mixFinal = folder.appending(path: RecordingFiles.mix)
        let mixPartial = folder.appending(path: "audio.partial.m4a")
        var partials: [URL] = []
        defer {
            for url in partials { try? fm.removeItem(at: url) }
        }

        do {
            for input in inputs {
                let leading = canAlign ? HostClock.seconds((input.firstHostTime ?? origin) - origin) : 0
                let leadingFrames = Int((leading * RecordingFiles.sampleRate).rounded())
                let final = folder.appending(path: input.track.encodedPath)
                let partial = tracksFolder.appending(path: "\(input.track.rawValue).partial.m4a")
                partials.append(partial)
                outputs.append(Output(
                    input: input,
                    reader: try AlignedTrackReader(url: input.caf, leadingFrames: leadingFrames, driftPPM: input.drift),
                    writer: try makeAACFile(at: partial),
                    partial: partial,
                    final: final,
                    leadingSilence: Double(leadingFrames) / RecordingFiles.sampleRate
                ))
            }
            if outputs.count > 1 {
                partials.append(mixPartial)
                mixWriter = try makeAACFile(at: mixPartial)
            }

            // Une seule passe : chaque piste est lue une fois, encodée, et ajoutée au mixage.
            let format = outputs[0].writer.processingFormat
            let trackBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(blockFrames))!
            let mixBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(blockFrames))!
            var mixFrames = 0
            while true {
                let mix = mixBuffer.floatChannelData![0]
                if mixWriter != nil { mix.update(repeating: 0, count: blockFrames) }
                var longest = 0
                for index in outputs.indices {
                    let samples = trackBuffer.floatChannelData![0]
                    let count = try outputs[index].reader.read(into: samples, count: blockFrames)
                    guard count > 0 else { continue }
                    trackBuffer.frameLength = AVAudioFrameCount(count)
                    try outputs[index].writer.write(from: trackBuffer)
                    outputs[index].frames += count
                    if !outputs[index].hasSignal {
                        outputs[index].hasSignal = UnsafeBufferPointer(start: samples, count: count).contains { $0 != 0 }
                    }
                    longest = max(longest, count)
                    if mixWriter != nil {
                        for frame in 0..<count { mix[frame] += samples[frame] }
                    }
                }
                guard longest > 0 else { break }
                if let mixWriter {
                    for frame in 0..<longest { mix[frame] = softLimit(mix[frame]) }
                    mixBuffer.frameLength = AVAudioFrameCount(longest)
                    try mixWriter.write(from: mixBuffer)
                }
                mixFrames += longest
            }
            for output in outputs { output.writer.close() }
            mixWriter?.close()

            // Pistes d'abord, mixage en dernier : sa présence signifie « enregistrement complet ».
            for output in outputs {
                try replace(output.final, with: output.partial)
            }
            if mixWriter != nil {
                try replace(mixFinal, with: mixPartial)
            } else {
                // Une seule piste : le mixage, c'est elle (copie instantanée sur APFS, sans place en plus).
                if fm.fileExists(atPath: mixFinal.path) { try fm.removeItem(at: mixFinal) }
                try fm.copyItem(at: outputs[0].final, to: mixFinal)
            }

            // Sur le disque pour de bon (cache du disque compris) avant de supprimer la capture brute : une coupure
            // de courant juste après ne doit perdre ni l'un ni l'autre.
            for output in outputs { fullSync(output.final) }
            fullSync(mixFinal)
            fullSync(tracksFolder)
            fullSync(folder)

            for track in RecordingTrack.allCases {
                try? fm.removeItem(at: folder.appending(path: track.captureFileName))
            }
            try? fm.removeItem(at: folder.appending(path: RecordingFiles.manifest))

            func info(_ track: RecordingTrack) -> RecordedTrackInfo? {
                guard let output = outputs.first(where: { $0.input.track == track }) else { return nil }
                return RecordedTrackInfo(
                    url: output.final,
                    leadingSilence: output.leadingSilence,
                    duration: Double(output.frames) / RecordingFiles.sampleRate,
                    clockDriftPPM: output.input.drift,
                    hasSignal: output.hasSignal
                )
            }
            return RecordedTracks(
                folder: folder,
                mode: manifest.configuration.mode,
                startedAt: manifest.startedAt,
                duration: Double(mixFrames) / RecordingFiles.sampleRate,
                microphone: info(.microphone),
                system: info(.system),
                recovered: recovered
            )
        } catch let error as RecordingError {
            throw error
        } catch {
            throw RecordingError.encodingFailed(error.localizedDescription)
        }
    }

    /// AAC mono 24 kHz ; on y écrit du Float32 mono 24 kHz.
    static func makeAACFile(at url: URL) throws -> AVAudioFile {
        try? FileManager.default.removeItem(at: url)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: RecordingFiles.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: RecordingFiles.aacBitRate,
        ]
        return try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    /// Limiteur doux du mixage : rien ne change sous 0,9, au-delà la crête est arrondie au lieu d'écrêter.
    @inline(__always)
    static func softLimit(_ sample: Float) -> Float {
        let magnitude = abs(sample)
        guard magnitude > 0.9 else { return sample }
        let limited = 0.9 + 0.1 * tanh((magnitude - 0.9) / 0.1)
        return sample < 0 ? -limited : limited
    }

    /// Force l'écriture d'un fichier ou d'un dossier jusqu'au disque (`F_FULLFSYNC`, sinon `fsync`).
    /// Renvoie faux si le fichier n'a pas pu être ouvert.
    @discardableResult
    static func fullSync(_ url: URL) -> Bool {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        if fcntl(descriptor, F_FULLFSYNC) != 0 { fsync(descriptor) }
        return true
    }

    /// Range une capture dont il n'y a rien à tirer : CAF vides, `capture.json`, pistes partielles, dossier
    /// `tracks` vide. Le dossier lui-même est laissé à l'appelant.
    static func discardCapture(in folder: URL) {
        let fm = FileManager.default
        // Les CAF d'abord : si l'app s'arrête au milieu, il ne reste jamais une capture sans son `capture.json`.
        for track in RecordingTrack.allCases {
            try? fm.removeItem(at: folder.appending(path: track.captureFileName))
            try? fm.removeItem(at: folder.appending(path: "\(RecordingFiles.tracksFolder)/\(track.rawValue).partial.m4a"))
        }
        try? fm.removeItem(at: folder.appending(path: "audio.partial.m4a"))
        try? fm.removeItem(at: folder.appending(path: RecordingFiles.manifest))
        let tracksFolder = folder.appending(path: RecordingFiles.tracksFolder)
        if (try? fm.contentsOfDirectory(atPath: tracksFolder.path))?.isEmpty == true {
            try? fm.removeItem(at: tracksFolder)
        }
    }

    /// Met de côté une capture à l'en-tête abîmé (`mic.caf` → `mic.caf.damaged`) : données gardées, plus jamais reprise.
    static func setAside(_ caf: URL) {
        let fm = FileManager.default
        let destination = caf.appendingPathExtension("damaged")
        try? fm.removeItem(at: destination)
        try? fm.moveItem(at: caf, to: destination)
    }

    private static func replace(_ destination: URL, with source: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: source, to: destination)
    }
}

/// Lit un CAF 24 kHz en le précédant de `leadingFrames` échantillons de silence et en corrigeant la dérive
/// d'horloge si besoin. Rend des blocs pleins jusqu'à la fin.
nonisolated final class AlignedTrackReader {
    private let file: AVAudioFile
    private let readBuffer: AVAudioPCMBuffer
    private let resampler: StreamResampler?
    private var leadingRemaining: Int
    private var fifo: [Float] = []
    private var fifoStart = 0
    private var fileDone = false

    init(url: URL, leadingFrames: Int, driftPPM: Double) throws {
        file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.processingFormat.channelCount == 1 else {
            throw RecordingError.encodingFailed(String(localized: "\(url.lastPathComponent) n'est pas mono"))
        }
        readBuffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(RecordingFinalizer.blockFrames))!
        leadingRemaining = max(0, leadingFrames)
        let rate = file.processingFormat.sampleRate
        if driftPPM != 0 {
            // La piste contient trop (ou pas assez) d'échantillons pour la durée réelle : on la relit comme si
            // elle avait été échantillonnée à la fréquence effective, puis on revient à la fréquence nominale.
            resampler = try StreamResampler(inputRate: rate * (1 + driftPPM / 1_000_000), outputRate: rate)
        } else {
            resampler = nil
        }
        fifo.reserveCapacity(RecordingFinalizer.blockFrames * 2)
    }

    /// Remplit `destination` ; renvoie moins que `count` seulement à la fin, 0 quand tout est lu.
    func read(into destination: UnsafeMutablePointer<Float>, count: Int) throws -> Int {
        var written = 0
        while written < count {
            if leadingRemaining > 0 {
                let n = min(leadingRemaining, count - written)
                (destination + written).update(repeating: 0, count: n)
                leadingRemaining -= n
                written += n
                continue
            }
            if fifoStart < fifo.count {
                let n = min(fifo.count - fifoStart, count - written)
                fifo.withUnsafeBufferPointer { buffer in
                    (destination + written).update(from: buffer.baseAddress! + fifoStart, count: n)
                }
                fifoStart += n
                written += n
                continue
            }
            fifo.removeAll(keepingCapacity: true)
            fifoStart = 0
            if fileDone { break }
            try refill()
        }
        return written
    }

    private func refill() throws {
        if file.framePosition >= file.length {
            try resampler?.finish { fifo.append(contentsOf: $0) }
            fileDone = true
            return
        }
        try file.read(into: readBuffer, frameCount: AVAudioFrameCount(RecordingFinalizer.blockFrames))
        let frames = Int(readBuffer.frameLength)
        guard frames > 0 else {
            try resampler?.finish { fifo.append(contentsOf: $0) }
            fileDone = true
            return
        }
        let samples = UnsafeBufferPointer(start: readBuffer.floatChannelData![0], count: frames)
        if let resampler {
            try resampler.process(samples) { fifo.append(contentsOf: $0) }
        } else {
            fifo.append(contentsOf: samples)
        }
    }
}

// MARK: - Récupération après un plantage

/// Au lancement : retrouve les dossiers où une capture a été interrompue (CAF présents, `audio.m4a` absent) et
/// les finalise. Ne touche jamais à une capture d'un processus Earfox encore vivant. Le chemin complet (rangement,
/// échecs notés, ajout à la bibliothèque) est `LibraryStore.recoverInterruptedCaptures`.
nonisolated enum RecordingRecovery {
    /// Sous-dossiers directs de `root` à finaliser.
    static func interruptedFolders(in root: URL) -> [URL] {
        captureFolders(in: root).filter { folder in
            !FileManager.default.fileExists(atPath: folder.appending(path: RecordingFiles.mix).path)
        }
    }

    /// Finalise un dossier interrompu (lourd : à appeler hors du thread principal).
    static func recover(folder: URL) throws -> RecordedTracks {
        let fm = FileManager.default
        let manifest = CaptureManifest.read(from: folder.appending(path: RecordingFiles.manifest)) ?? {
            // capture.json perdu : on reconstitue l'essentiel d'après les fichiers.
            let hasSystem = fm.fileExists(atPath: folder.appending(path: RecordingTrack.system.captureFileName).path)
            let created = (try? fm.attributesOfItem(atPath: folder.appending(path: RecordingTrack.microphone.captureFileName).path))?[.creationDate] as? Date
            return CaptureManifest(
                startedAt: created ?? .now,
                configuration: RecordingConfiguration(mode: hasSystem ? .call : .inPerson),
                processID: 0
            )
        }()
        return try RecordingFinalizer.finalize(folder: folder, manifest: manifest, summaries: nil, policy: .disabled, recovered: true)
    }

    /// Sous-dossiers directs de `root` dont rien n'a pu être tiré (pas d'`audio.m4a`) mais qui gardent une piste
    /// à l'en-tête abîmé, mise de côté par `RecordingFinalizer.setAside` (`mic.caf.damaged`…). Jamais reprise,
    /// jamais supprimée : à montrer.
    static func damagedFolders(in root: URL) -> [URL] {
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { !$0.hasPrefix(".") }
            .map { root.appending(path: $0, directoryHint: .isDirectory) }
            .filter { folder in
                guard !fm.fileExists(atPath: folder.appending(path: RecordingFiles.mix).path) else { return false }
                return RecordingTrack.allCases.contains {
                    fm.fileExists(atPath: folder.appending(path: $0.captureFileName).appendingPathExtension("damaged").path)
                }
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func removeIfEmpty(_ folder: URL) {
        let fm = FileManager.default
        if (try? fm.contentsOfDirectory(atPath: folder.path))?.isEmpty == true {
            try? fm.removeItem(at: folder)
        }
    }

    /// Dossiers contenant une capture brute qui n'appartient pas à un processus Earfox vivant.
    private static func captureFolders(in root: URL) -> [URL] {
        let fm = FileManager.default
        // Rebâtis à partir de `root` : l'appelant retrouve ses dossiers sous la même forme (/var et non /private/var…).
        let folders = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { !$0.hasPrefix(".") }
            .map { root.appending(path: $0, directoryHint: .isDirectory) }
        return folders.filter { folder in
            guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return false }
            let hasCapture = RecordingTrack.allCases.contains {
                fm.fileExists(atPath: folder.appending(path: $0.captureFileName).path)
            }
            guard hasCapture else { return false }
            if let manifest = CaptureManifest.read(from: folder.appending(path: RecordingFiles.manifest)),
               isLiveEarfox(pid: manifest.processID) {
                return false
            }
            return true
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Vrai si `pid` est ce processus, ou un autre Earfox encore en vie (deux instances).
    static func isLiveEarfox(pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if pid == getpid() { return true }
        guard kill(pid, 0) == 0 || errno == EPERM else { return false }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        let path = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return URL(filePath: path).lastPathComponent == ProcessInfo.processInfo.processName
    }
}
