import AVFoundation
import Foundation
import Observation
import os
import UniformTypeIdentifiers

/// La bibliothèque : un dossier par enregistrement dans
/// `~/Library/Application Support/Earfox/Library/<id>/` contenant :
/// - `recording.json` : métadonnées (titre, statut, speakers…)
/// - l'audio importé (`audio.<ext>`)
/// - `transcript.raw.json` : transcription brute, jamais modifiée. Une nouvelle transcription
///   archive l'ancienne sous `transcript.raw-<date>.json` au lieu de l'écraser. Pour un appel, c'est la fusion
///   des deux pistes ; le vrai brut de chaque piste est dans `tracks/<piste>.transcript.json`.
///
/// Une transcription payée mais pas mise en place (plantage, disque plein) n'est jamais perdue : elle reste dans
/// `transcript.raw.pending.json`, ou dans une copie de secours (`Rescue/`, à côté de la bibliothèque), et le
/// nouvel essai la reprend au lieu de repayer (`loadOrphanTranscript(for:)`).
@Observable
final class LibraryStore {
    /// Du plus récent au plus ancien.
    private(set) var recordings: [Recording] = []
    let rootURL: URL

    @ObservationIgnored private var transcriptCache: [UUID: Transcript] = [:]
    /// Enregistrements connus pour ne pas avoir de transcription (évite de relire le disque à chaque rendu).
    @ObservationIgnored private var missingTranscripts: Set<UUID> = []
    /// Change à chaque nouvelle transcription : une lecture disque lancée avant ne doit pas écraser le cache.
    @ObservationIgnored private var transcriptGenerations: [UUID: Int] = [:]
    /// Relectures chargées (observées : l'interface suit chaque décision).
    private var reviews: [UUID: Review] = [:]
    @ObservationIgnored private var missingReviews: Set<UUID> = []

    /// Types de fichiers acceptés à l'import.
    static let importableTypes: [UTType] = [.audio, .movie]

    static var defaultRootURL: URL {
        URL.applicationSupportDirectory
            .appending(path: "Earfox", directoryHint: .isDirectory)
            .appending(path: "Library", directoryHint: .isDirectory)
    }

    init(rootURL: URL = LibraryStore.defaultRootURL) {
        self.rootURL = rootURL
        try? FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        reload()
    }

    // MARK: - Lecture

    func reload() {
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: rootURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []
        recordings = folders.compactMap { loadMetadata(in: $0) }.sorted { $0.createdAt > $1.createdAt }
    }

    /// Lit le `recording.json` d'un dossier.
    private func loadMetadata(in folder: URL) -> Recording? {
        guard let data = try? Data(contentsOf: folder.appending(path: Self.metadataFileName)),
              var recording = try? Self.decoder.decode(Recording.self, from: data)
        else { return nil }
        // Une transcription interrompue (app quittée) redevient lançable.
        if recording.status == .transcribing {
            recording.status = hasRawTranscript(recording.id) ? .transcribed : .ready
        }
        return recording
    }

    func recording(_ id: UUID) -> Recording? {
        recordings.first { $0.id == id }
    }

    func folderURL(for id: UUID) -> URL {
        rootURL.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    func audioURL(for recording: Recording) -> URL {
        folderURL(for: recording.id).appending(path: recording.audioFileName)
    }

    func hasRawTranscript(_ id: UUID) -> Bool {
        FileManager.default.fileExists(atPath: rawTranscriptURL(id).path)
    }

    /// Transcription brute si elle est déjà en mémoire (aucune lecture disque).
    /// Utiliser `loadRawTranscript(for:)` pour la charger.
    func cachedRawTranscript(for id: UUID) -> Transcript? { transcriptCache[id] }

    /// Transcription brute (lecture synchrone, mise en cache). Préférer `loadRawTranscript(for:)` depuis l'interface.
    func rawTranscript(for id: UUID) -> Transcript? {
        if let cached = transcriptCache[id] { return cached }
        if missingTranscripts.contains(id) { return nil }
        let transcript = Self.decodeTranscript(at: rawTranscriptURL(id))
        cache(transcript, for: id)
        return transcript
    }

    /// Charge la transcription brute hors du thread principal (mise en cache).
    func loadRawTranscript(for id: UUID) async -> Transcript? {
        if let cached = transcriptCache[id] { return cached }
        if missingTranscripts.contains(id) { return nil }
        let url = rawTranscriptURL(id)
        let generation = transcriptGenerations[id, default: 0]
        let transcript = await Task.detached(priority: .userInitiated) { Self.decodeTranscript(at: url) }.value
        // Une nouvelle transcription a pu être enregistrée pendant la lecture : la version lue est périmée.
        guard transcriptGenerations[id, default: 0] == generation else { return transcriptCache[id] }
        // L'enregistrement a pu être mis à la Corbeille pendant la lecture : ne pas le remettre en cache.
        if recording(id) != nil { cache(transcript, for: id) }
        return transcript
    }

    private func cache(_ transcript: Transcript?, for id: UUID) {
        if let transcript {
            transcriptCache[id] = transcript
            missingTranscripts.remove(id)
        } else {
            missingTranscripts.insert(id)
        }
    }

    nonisolated private static func decodeTranscript(at url: URL) -> Transcript? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Transcript.self, from: data)
    }

    // MARK: - Écriture

    /// Copie le fichier dans la bibliothèque et crée l'enregistrement.
    @discardableResult
    func importAudio(from sourceURL: URL) async throws -> Recording {
        let accessing = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessing { sourceURL.stopAccessingSecurityScopedResource() } }

        let id = UUID()
        let folder = folderURL(for: id)
        let ext = sourceURL.pathExtension.isEmpty ? "m4a" : sourceURL.pathExtension.lowercased()
        let audioFileName = "audio.\(ext)"
        let destination = folder.appending(path: audioFileName)

        do {
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: sourceURL, to: destination)
            }.value

            let asset = AVURLAsset(url: destination)
            let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
            guard !audioTracks.isEmpty else { throw ImportError.noAudio(sourceURL.lastPathComponent) }
            let duration = try? await asset.load(.duration).seconds
            let recording = Recording(
                id: id,
                title: sourceURL.deletingPathExtension().lastPathComponent,
                duration: duration.flatMap { $0.isFinite ? $0 : nil },
                origin: .imported,
                audioFileName: audioFileName,
                sourceFileName: sourceURL.lastPathComponent
            )
            try write(recording)
            missingTranscripts.insert(id)
            recordings.insert(recording, at: 0)
            return recording
        } catch {
            // Pas de dossier orphelin avec un audio partiel.
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    enum ImportError: LocalizedError {
        case noAudio(String)
        var errorDescription: String? {
            switch self {
            case .noAudio(let name): String(localized: "« \(name) » ne contient pas de son lisible.")
            }
        }
    }

    // MARK: - Enregistrements captés (étape 3)
    //
    // Une capture se fait directement dans le dossier de la bibliothèque (`folderURL(for: id)`), mais tant que
    // `recording.json` n'existe pas, `reload()` l'ignore : une capture en cours n'apparaît donc pas dans la liste.
    // À l'arrêt, `addCapturedRecording(_:)` écrit ce fichier.

    /// Piste encodée d'un enregistrement (`tracks/mic.m4a`, `tracks/system.m4a`), qu'elle existe ou non.
    func trackURL(_ track: RecordingTrack, for id: UUID) -> URL {
        folderURL(for: id).appending(path: track.encodedPath)
    }

    /// Pistes présentes sur le disque, micro d'abord. Vide pour un import ou une ancienne capture.
    func availableTracks(for id: UUID) -> [RecordingTrack] {
        RecordingTrack.allCases.filter { FileManager.default.fileExists(atPath: trackURL($0, for: id).path) }
    }

    /// Crée l'enregistrement d'une capture terminée (`RecordingSession.stop()` ou récupération après un plantage) :
    /// titre « Appel du 11 déc. à 14:32 » ou « Réunion du… », durée, origine, pistes muettes, audio `audio.m4a`,
    /// prêt à transcrire. Le dossier de la capture doit être celui de la bibliothèque (`folderURL(for: id)`).
    /// Sans effet si l'enregistrement existe déjà : il est renvoyé tel quel (noms, statut… gardés).
    @discardableResult
    func addCapturedRecording(_ tracks: RecordedTracks) throws -> Recording {
        guard let id = UUID(uuidString: tracks.folder.lastPathComponent),
              Self.isSameFolder(tracks.folder, folderURL(for: id))
        else { throw CaptureError.notInLibrary }
        return try addCapture(
            id: id,
            mode: tracks.mode,
            startedAt: tracks.startedAt,
            duration: tracks.duration,
            silentTracks: RecordingTrack.allCases.filter { tracks.info(for: $0)?.hasSignal == false }
        )
    }

    /// Titre d'une capture : « Appel du 11 déc. à 14:32 », « Réunion du 11 déc. à 14:32 » (l'année s'ajoute si
    /// ce n'est pas celle de `now`).
    nonisolated static func captureTitle(mode: RecordingMode, startedAt: Date, now: Date = .now) -> String {
        let sameYear = Calendar.current.isDate(startedAt, equalTo: now, toGranularity: .year)
        let day = sameYear
            ? startedAt.formatted(.dateTime.day().month(.abbreviated))
            : startedAt.formatted(.dateTime.day().month(.abbreviated).year())
        let time = startedAt.formatted(date: .omitted, time: .shortened)
        return switch mode {
        case .call: String(localized: "Appel du \(day) à \(time)")
        case .inPerson: String(localized: "Réunion du \(day) à \(time)")
        }
    }

    nonisolated enum CaptureError: LocalizedError, Equatable {
        /// Le dossier de la capture n'est pas un dossier de la bibliothèque.
        case notInLibrary
        /// `audio.m4a` manque : la capture n'est pas finalisée.
        case missingAudio

        var errorDescription: String? {
            switch self {
            case .notInLibrary: String(localized: "L'enregistrement n'est pas dans la bibliothèque d'Earfox.")
            case .missingAudio: String(localized: "L'enregistrement n'est pas finalisé : son fichier audio manque.")
            }
        }
    }

    private func addCapture(
        id: UUID, mode: RecordingMode, startedAt: Date, duration: TimeInterval?, silentTracks: [RecordingTrack]?
    ) throws -> Recording {
        if let existing = recording(id) { return existing }
        let folder = folderURL(for: id)
        // Écrit entre-temps (récupération et arrêt au même moment) : on garde celui du disque, sans relire toute
        // la bibliothèque (l'état en mémoire des autres enregistrements ne bouge pas).
        if let existing = loadMetadata(in: folder) {
            insert(existing)
            return existing
        }
        guard FileManager.default.fileExists(atPath: folder.appending(path: RecordingFiles.mix).path) else {
            throw CaptureError.missingAudio
        }
        var recording = Recording(
            id: id,
            title: Self.captureTitle(mode: mode, startedAt: startedAt),
            createdAt: startedAt,
            duration: duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil },
            origin: mode == .call ? .call : .inPerson,
            audioFileName: RecordingFiles.mix
        )
        recording.silentTracks = silentTracks
        try write(recording)
        missingTranscripts.insert(id)
        insert(recording)
        return recording
    }

    /// Ajoute un enregistrement absent de la liste, à sa place (plus récent d'abord).
    private func insert(_ recording: Recording) {
        guard self.recording(recording.id) == nil else { return }
        recordings.append(recording)
        recordings.sort { $0.createdAt > $1.createdAt }
    }

    // MARK: - Récupération au lancement

    /// Dossiers de captures interrompues qui n'ont pas pu être finalisés. Leurs fichiers sont gardés ; ils ne sont
    /// pas réessayés à chaque lancement (seulement après une mise à jour d'Earfox). Un dossier dont rien n'a pu être
    /// tiré mais qui garde une piste abîmée (`mic.caf.damaged`…) y reste à chaque lancement : ses données ne
    /// disparaissent jamais en silence. Observé : l'interface l'affiche.
    private(set) var failedRecoveries: [URL] = []

    /// Au lancement : finalise les captures interrompues par un plantage (`RecordingRecovery`), puis crée le
    /// `recording.json` de chacune, et de celles dont l'encodage avait abouti sans que ce fichier soit écrit.
    /// La partie lourde (encodage) tourne hors du thread principal. N'ajoute que les enregistrements absents :
    /// l'état en mémoire des autres (transcription en cours…) ne change pas. Renvoie les enregistrements ajoutés.
    ///
    /// Un dossier qui échoue est noté (`recovery-failed.json`, avec la version d'Earfox) et listé dans
    /// `failedRecoveries` ; il n'est réessayé qu'avec une autre version. Une capture sans aucun son
    /// (`RecordingError.nothingRecorded`) est un cas terminal : rangée, sans bandeau d'échec.
    ///
    /// À n'appeler que depuis l'app lancée normalement, seule instance (`AppRuntime.mayCleanSharedFolders`).
    @discardableResult
    func recoverInterruptedCaptures(appVersion: String = LibraryStore.appVersion) async -> [Recording] {
        let attempt = await Self.recoverCaptures(in: rootURL, appVersion: appVersion)
        let unlisted = await Self.finishedCapturesWithoutMetadata(in: rootURL)
        var added: [Recording] = []
        for tracks in attempt.recovered {
            do {
                added.append(try addCapturedRecording(tracks))
            } catch {
                Self.logger.error("Capture récupérée non ajoutée (\(tracks.folder.lastPathComponent, privacy: .public)) : \(error.localizedDescription, privacy: .public)")
            }
        }
        // La recherche des captures sans recording.json a pu voir celles qui viennent d'être récupérées.
        for capture in unlisted where recording(capture.id) == nil {
            do {
                added.append(try addCapture(
                    id: capture.id, mode: capture.mode, startedAt: capture.startedAt, duration: capture.duration,
                    silentTracks: nil
                ))
            } catch {
                Self.logger.error("Capture terminée non ajoutée (\(capture.id.uuidString, privacy: .public)) : \(error.localizedDescription, privacy: .public)")
            }
        }
        failedRecoveries = attempt.failed
        return added
    }

    /// Met à la Corbeille (récupérable) le dossier d'une capture qui n'a pas pu être récupérée.
    func discardFailedRecovery(_ folder: URL) throws {
        try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
        failedRecoveries.removeAll { Self.isSameFolder($0, folder) }
    }

    /// Version d'Earfox (« 0.1.0 (1) ») notée avec un échec de récupération.
    nonisolated static var appVersion: String {
        let info = Bundle.main.infoDictionary ?? [:]
        return "\(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))"
    }

    /// Échec de récupération noté dans le dossier, pour ne pas réessayer à chaque lancement.
    nonisolated struct RecoveryFailure: Codable, Equatable, Sendable {
        static let fileName = "recovery-failed.json"
        var message: String
        var appVersion: String
        var date: Date

        static func read(in folder: URL) -> RecoveryFailure? {
            guard let data = try? Data(contentsOf: folder.appending(path: fileName)) else { return nil }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try? decoder.decode(RecoveryFailure.self, from: data)
        }

        func write(in folder: URL) {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try? encoder.encode(self).write(to: folder.appending(path: Self.fileName), options: .atomic)
        }
    }

    nonisolated struct RecoveryAttempt: Sendable {
        var recovered: [RecordedTracks] = []
        var failed: [URL] = []
    }

    /// Finalise les captures interrompues de `root`, hors du fil principal, sauf celles déjà en échec avec cette
    /// version. Range aussi les fichiers bruts restés à côté d'un encodage terminé. C'est le chemin de la
    /// récupération au lancement (`recoverInterruptedCaptures`).
    /// - Capture sans aucun son (`nothingRecorded`) : terminal, la capture est rangée et le dossier part s'il est
    ///   vide ; ni note d'échec, ni bandeau.
    /// - Dossier sans `audio.m4a` qui garde une piste abîmée (`*.damaged`) : listé dans `failed`, à chaque fois.
    nonisolated static func recoverCaptures(in root: URL, appVersion: String) async -> RecoveryAttempt {
        await Task.detached(priority: .utility) {
            removeLeftoverCaptureFiles(in: root)
            var attempt = RecoveryAttempt()
            for folder in RecordingRecovery.interruptedFolders(in: root) {
                if let failure = RecoveryFailure.read(in: folder), failure.appVersion == appVersion {
                    attempt.failed.append(folder)
                    continue
                }
                do {
                    attempt.recovered.append(try RecordingRecovery.recover(folder: folder))
                    try? FileManager.default.removeItem(at: folder.appending(path: RecoveryFailure.fileName))
                } catch RecordingError.nothingRecorded {
                    // Rien à finaliser, ni maintenant ni plus tard : la capture est déjà rangée.
                    try? FileManager.default.removeItem(at: folder.appending(path: RecoveryFailure.fileName))
                    RecordingRecovery.removeIfEmpty(folder)
                } catch {
                    // Les fichiers bruts restent, pour une version d'Earfox qui saura peut-être les reprendre.
                    logger.error("Capture interrompue non récupérée (\(folder.lastPathComponent, privacy: .public)) : \(error.localizedDescription, privacy: .public)")
                    RecoveryFailure(message: error.localizedDescription, appVersion: appVersion, date: .now).write(in: folder)
                    attempt.failed.append(folder)
                }
            }
            for folder in RecordingRecovery.damagedFolders(in: root) where !attempt.failed.contains(folder) {
                attempt.failed.append(folder)
            }
            return attempt
        }.value
    }

    /// Encodage terminé juste avant un plantage : les fichiers bruts restés à côté de `audio.m4a` sont supprimés
    /// (jamais ceux d'un Earfox vivant).
    nonisolated private static func removeLeftoverCaptureFiles(in root: URL) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where !name.hasPrefix(".") {
            let folder = root.appending(path: name, directoryHint: .isDirectory)
            let captures = RecordingTrack.allCases.map { folder.appending(path: $0.captureFileName) }
            guard fm.fileExists(atPath: folder.appending(path: RecordingFiles.mix).path),
                  captures.contains(where: { fm.fileExists(atPath: $0.path) })
            else { continue }
            let manifestURL = folder.appending(path: RecordingFiles.manifest)
            if let manifest = CaptureManifest.read(from: manifestURL), RecordingRecovery.isLiveEarfox(pid: manifest.processID) {
                continue
            }
            for url in captures { try? fm.removeItem(at: url) }
            try? fm.removeItem(at: manifestURL)
        }
    }

    /// Une capture encodée (`audio.m4a` et `tracks/`) dont le `recording.json` n'a pas été écrit (plantage juste
    /// après l'arrêt).
    nonisolated struct UnlistedCapture: Sendable {
        var id: UUID
        var mode: RecordingMode
        var startedAt: Date
        var duration: TimeInterval?
    }

    /// Dossiers de capture terminés mais absents de la bibliothèque. Jamais une capture en cours (fichiers bruts
    /// présents), ni un import en cours (pas de `tracks/`).
    nonisolated static func finishedCapturesWithoutMetadata(in root: URL) async -> [UnlistedCapture] {
        let candidates = await Task.detached(priority: .utility) { () -> [(id: UUID, folder: URL, mode: RecordingMode, startedAt: Date)] in
            let fm = FileManager.default
            let names = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
            return names.compactMap { name in
                guard let id = UUID(uuidString: name) else { return nil }
                let folder = root.appending(path: name, directoryHint: .isDirectory)
                func exists(_ path: String) -> Bool { fm.fileExists(atPath: folder.appending(path: path).path) }
                guard !exists(metadataFileName), exists(RecordingFiles.mix),
                      exists(RecordingTrack.microphone.encodedPath) || exists(RecordingTrack.system.encodedPath),
                      !RecordingTrack.allCases.contains(where: { exists($0.captureFileName) }),
                      !exists(RecordingFiles.manifest)
                else { return nil }
                let created = (try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .now
                let mode: RecordingMode = exists(RecordingTrack.system.encodedPath) ? .call : .inPerson
                return (id, folder, mode, created)
            }
        }.value
        var result: [UnlistedCapture] = []
        for candidate in candidates {
            let seconds = try? await AVURLAsset(url: candidate.folder.appending(path: RecordingFiles.mix)).load(.duration).seconds
            result.append(UnlistedCapture(id: candidate.id, mode: candidate.mode, startedAt: candidate.startedAt, duration: seconds))
        }
        return result.sorted { $0.startedAt < $1.startedAt }
    }

    /// Même dossier, quelle que soit la forme du chemin (/var ou /private/var, barre finale…).
    nonisolated private static func isSameFolder(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.standardizedFileURL.resolvingSymlinksInPath().pathComponents
            == rhs.standardizedFileURL.resolvingSymlinksInPath().pathComponents
    }

    nonisolated private static let logger = Logger(subsystem: "app.earfox.Earfox", category: "Library")

    // MARK: - Transcriptions des pistes d'un appel (`tracks/<piste>.transcript.json`)
    //
    // Chaque piste d'un appel est gardée telle que le moteur l'a rendue, dès qu'elle arrive : la fusion (écho
    // retiré, numérotation) reste réversible, et un nouvel essai après un échec ne repaie pas la piste réussie.

    func trackTranscriptURL(_ track: RecordingTrack, for id: UUID) -> URL {
        folderURL(for: id).appending(path: RecordingFiles.tracksFolder).appending(path: "\(track.rawValue).transcript.json")
    }

    /// Enregistre la transcription d'une piste. La précédente est archivée (`<piste>.transcript-<date>.json`),
    /// jamais écrasée.
    func saveTrackTranscript(_ transcript: Transcript, track: RecordingTrack, for id: UUID) throws {
        let url = trackTranscriptURL(track, for: id)
        let folder = url.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try Self.compactEncoder.encode(transcript)
        let pending = folder.appending(path: "\(track.rawValue).transcript.pending.json")
        try data.write(to: pending, options: .atomic)
        if fm.fileExists(atPath: url.path) {
            let stamp = ISO8601DateFormatter().string(from: .now).replacingOccurrences(of: ":", with: "-")
            var archive = folder.appending(path: "\(track.rawValue).transcript-\(stamp).json")
            if fm.fileExists(atPath: archive.path) {
                archive = folder.appending(path: "\(track.rawValue).transcript-\(stamp)-\(UUID().uuidString.prefix(8)).json")
            }
            try fm.moveItem(at: url, to: archive)
        }
        try fm.moveItem(at: pending, to: url)
    }

    /// Transcription d'une piste plus récente que la dernière transcription complète (`transcript.raw.json`) :
    /// un essai précédent l'a obtenue sans aboutir (autre piste en échec, annulation). Nil sinon.
    func loadUnmergedTrackTranscript(_ track: RecordingTrack, for id: UUID) async -> Transcript? {
        let url = trackTranscriptURL(track, for: id)
        let raw = rawTranscriptURL(id)
        return await Task.detached(priority: .userInitiated) { () -> Transcript? in
            let fm = FileManager.default
            guard let trackDate = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date else { return nil }
            if let rawDate = (try? fm.attributesOfItem(atPath: raw.path))?[.modificationDate] as? Date, rawDate >= trackDate {
                return nil
            }
            return Self.decodeTranscript(at: url)
        }.value
    }


    /// Dernière erreur d'écriture des métadonnées (disque plein, dossier supprimé…), nil si la dernière écriture a réussi.
    /// La mémoire garde la modification ; l'interface peut afficher ce message.
    private(set) var lastSaveError: String?
    /// Enregistrement concerné par `lastSaveError` : seule une écriture réussie de celui-ci efface l'erreur.
    @ObservationIgnored private var lastSaveErrorID: UUID?

    /// L'utilisateur a lu le message d'erreur.
    func dismissSaveError() {
        lastSaveError = nil
        lastSaveErrorID = nil
    }

    /// Met à jour les métadonnées (en mémoire et sur disque).
    func update(_ recording: Recording) {
        do {
            try write(recording)
            if lastSaveErrorID == recording.id { dismissSaveError() }
        } catch {
            lastSaveError = String(localized: "Impossible d'enregistrer « \(recording.title) » : \(error.localizedDescription)")
            lastSaveErrorID = recording.id
        }
        if let index = recordings.firstIndex(where: { $0.id == recording.id }) {
            recordings[index] = recording
        }
    }

    func modify(_ id: UUID, _ change: (inout Recording) -> Void) {
        guard var recording = recording(id) else { return }
        change(&recording)
        update(recording)
    }

    func rename(_ id: UUID, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        modify(id) { $0.title = trimmed }
    }

    /// Renomme un speaker partout ; nil ou vide = revenir à « Speaker N ».
    func renameSpeaker(_ speakerID: String, in recordingID: UUID, to name: String?) {
        modify(recordingID) { recording in
            guard let index = recording.speakers.firstIndex(where: { $0.id == speakerID }) else { return }
            let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
            recording.speakers[index].name = (trimmed?.isEmpty ?? true) ? nil : trimmed
        }
    }

    /// Enregistre une nouvelle transcription brute. L'éventuelle précédente est archivée, jamais écrasée.
    ///
    /// La transcription a peut-être été payée : si une étape échoue, elle n'est jamais perdue, et l'erreur
    /// (`TranscriptSaveError`) dit où elle est gardée. Le nouvel essai la reprend (`loadOrphanTranscript(for:)`).
    func saveRawTranscript(_ transcript: Transcript, for id: UUID) throws {
        let url = rawTranscriptURL(id)
        let data = try Self.compactEncoder.encode(transcript)
        let fm = FileManager.default
        // 1. Écrire le nouveau fichier à part ; 2. archiver l'ancien ; 3. renommer. Aucune étape ne perd de version.
        let pending = pendingTranscriptURL(id)
        do {
            try data.write(to: pending, options: .atomic)
        } catch {
            throw TranscriptSaveError.rescued(reason: error.localizedDescription, copy: saveRescueCopy(data, id: id))
        }
        var archive: URL?
        do {
            if fm.fileExists(atPath: url.path) {
                let stamp = Self.archiveStamp()
                let destination = folderURL(for: id).appending(path: "transcript.raw-\(stamp).json")
                // Les noms des speakers vont avec l'ancienne transcription : archivés à côté, même horodatage.
                if let speakers = recording(id)?.speakers, !speakers.isEmpty,
                   let speakersData = try? Self.prettyEncoder.encode(speakers) {
                    try? speakersData.write(
                        to: folderURL(for: id).appending(path: "speakers.raw-\(stamp).json"),
                        options: .atomic
                    )
                }
                try fm.moveItem(at: url, to: destination)
                archive = destination
            }
            try fm.moveItem(at: pending, to: url)
        } catch {
            // L'ancienne reprend sa place ; la nouvelle reste à part, reprise au prochain essai.
            if let archive, !fm.fileExists(atPath: url.path) { try? fm.moveItem(at: archive, to: url) }
            throw TranscriptSaveError.pendingKept(reason: error.localizedDescription, file: pending)
        }
        transcriptGenerations[id, default: 0] += 1
        cache(transcript, for: id)
    }

    /// Une transcription qui n'a pas pu être enregistrée : le message dit où elle est gardée.
    nonisolated enum TranscriptSaveError: LocalizedError, Equatable {
        /// Rien n'a pu être écrit dans le dossier de l'enregistrement ; `copy` : la copie de secours (`Rescue/`),
        /// nil si elle n'a pas pu être écrite non plus.
        case rescued(reason: String, copy: URL?)
        /// Écrite à part (`transcript.raw.pending.json`) mais pas mise en place.
        case pendingKept(reason: String, file: URL)

        var errorDescription: String? {
            switch self {
            case .rescued(let reason, let copy?):
                String(localized: "La transcription n'a pas pu être enregistrée (\(reason)). Une copie de secours est gardée dans \(Self.displayPath(copy)) : relance la transcription avec le même moteur pour la reprendre sans repayer.")
            case .rescued(let reason, nil):
                String(localized: "La transcription n'a pas pu être enregistrée (\(reason)), ni sa copie de secours. Libère de la place sur le disque, puis relance-la.")
            case .pendingKept(let reason, let file):
                String(localized: "La transcription n'a pas pu être mise en place (\(reason)). Elle est gardée dans \(Self.displayPath(file)) : relance la transcription avec le même moteur pour la reprendre sans repayer.")
            }
        }

        /// Chemin lisible : « ~/Library/… » plutôt que « /Users/<nom>/Library/… ».
        static func displayPath(_ url: URL) -> String {
            (url.path as NSString).abbreviatingWithTildeInPath
        }
    }

    // MARK: - Transcriptions retrouvées (payées, pas mises en place)

    /// Une transcription terminée (et peut-être payée) qui n'a pas pu devenir la transcription brute : restée
    /// dans `transcript.raw.pending.json` (plantage, renommage impossible) ou dans la copie de secours.
    nonisolated struct OrphanTranscript: Equatable, Sendable {
        enum Source: Equatable, Sendable {
            /// `transcript.raw.pending.json`, dans le dossier de l'enregistrement.
            case pending
            /// `Rescue/transcript-<id>.json`, à côté de la bibliothèque (dossier de l'enregistrement pas inscriptible).
            case rescue
        }

        var transcript: Transcript
        var source: Source
        var url: URL
    }

    /// Transcription retrouvée plus récente que la transcription brute actuelle (s'il y en a une), la plus
    /// récente des deux sources. Nil sinon. Lue hors du fil principal.
    func loadOrphanTranscript(for id: UUID) async -> OrphanTranscript? {
        let sources: [(URL, OrphanTranscript.Source)] = [(pendingTranscriptURL(id), .pending), (rescueCopyURL(for: id), .rescue)]
        let raw = rawTranscriptURL(id)
        let current = transcriptCache[id]?.createdAt
        return await Task.detached(priority: .userInitiated) { () -> OrphanTranscript? in
            let found = sources.compactMap { url, source in
                Self.decodeTranscript(at: url).map { OrphanTranscript(transcript: $0, source: source, url: url) }
            }
            guard let newest = found.max(by: { $0.transcript.createdAt < $1.transcript.createdAt }) else { return nil }
            guard let currentDate = current ?? Self.decodeTranscript(at: raw)?.createdAt else { return newest }
            // Les dates relues du disque sont à la seconde : on compare à la seconde.
            return newest.transcript.createdAt.timeIntervalSince1970.rounded(.down)
                > currentDate.timeIntervalSince1970.rounded(.down) ? newest : nil
        }.value
    }

    /// Avant une nouvelle transcription qui ne reprend pas `transcript.raw.pending.json` : ce fichier (une
    /// transcription retrouvée, peut-être payée) est archivé (`transcript.raw-<date>.json`) au lieu d'être écrasé.
    func setAsidePendingTranscript(for id: UUID) {
        let pending = pendingTranscriptURL(id)
        guard FileManager.default.fileExists(atPath: pending.path) else { return }
        var archive = folderURL(for: id).appending(path: "transcript.raw-\(Self.archiveStamp()).json")
        if FileManager.default.fileExists(atPath: archive.path) {
            archive = folderURL(for: id).appending(path: "transcript.raw-\(Self.archiveStamp())-\(UUID().uuidString.prefix(8)).json")
        }
        try? FileManager.default.moveItem(at: pending, to: archive)
    }

    /// Une copie de secours reprise et enregistrée dans la bibliothèque n'a plus de raison d'être.
    func removeRescueCopy(for id: UUID) {
        try? FileManager.default.removeItem(at: rescueCopyURL(for: id))
    }

    /// Dossier des copies de secours, à côté de la bibliothèque : `…/Earfox/Rescue/`.
    var rescueFolderURL: URL {
        rootURL.deletingLastPathComponent().appending(path: "Rescue", directoryHint: .isDirectory)
    }

    func rescueCopyURL(for id: UUID) -> URL {
        rescueFolderURL.appending(path: "transcript-\(id.uuidString).json")
    }

    /// Met le dossier de l'enregistrement à la Corbeille (récupérable).
    func moveToTrash(_ id: UUID) throws {
        try FileManager.default.trashItem(at: folderURL(for: id), resultingItemURL: nil)
        recordings.removeAll { $0.id == id }
        transcriptCache[id] = nil
        missingTranscripts.remove(id)
        transcriptGenerations[id, default: 0] += 1
        reviews[id] = nil
        missingReviews.remove(id)
    }

    // MARK: - Relecture (`review.json`)

    /// Change à chaque écriture ou archivage de la relecture d'un enregistrement : une lecture du disque
    /// commencée avant ne remet pas en cache une version périmée.
    @ObservationIgnored private var reviewGenerations: [UUID: Int] = [:]

    /// Relecture déjà en mémoire (aucune lecture disque).
    func cachedReview(for id: UUID) -> Review? { reviews[id] }

    /// Charge la relecture hors du thread principal (mise en cache). Nil s'il n'y en a pas.
    func loadReview(for id: UUID) async -> Review? {
        if let cached = reviews[id] { return cached }
        if missingReviews.contains(id) { return nil }
        let generation = reviewGenerations[id, default: 0]
        let url = reviewURL(id)
        let review = await Task.detached(priority: .userInitiated) { () -> Review? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try? decoder.decode(Review.self, from: data)
        }.value
        // Écrite, archivée ou supprimée pendant la lecture : ce qui est en mémoire fait foi.
        guard recording(id) != nil, reviewGenerations[id, default: 0] == generation, reviews[id] == nil else {
            return reviews[id]
        }
        if let review { reviews[id] = review } else { missingReviews.insert(id) }
        return review
    }

    /// Enregistre la relecture (remplace la précédente : chaque décision y est déjà gardée avec son original).
    func saveReview(_ review: Review, for id: UUID) throws {
        guard recording(id) != nil else { return }
        let data = try Self.prettyEncoder.encode(review)
        try data.write(to: reviewURL(id), options: .atomic)
        reviews[id] = review
        missingReviews.remove(id)
        reviewGenerations[id, default: 0] += 1
    }

    /// Remplace la relecture par une nouvelle (relance), comme `saveRawTranscript` : la nouvelle est écrite à
    /// part (`review.pending.json`), l'ancienne archivée (`review-<date>.json`), puis la nouvelle prend sa
    /// place. Si une étape échoue, la relecture active et le cache restent ceux d'avant.
    func replaceReview(_ review: Review, for id: UUID) throws {
        guard recording(id) != nil else { return }
        let data = try Self.prettyEncoder.encode(review)
        let url = reviewURL(id)
        let pending = folderURL(for: id).appending(path: "review.pending.json")
        try data.write(to: pending, options: .atomic)
        var archive: URL?
        if FileManager.default.fileExists(atPath: url.path) {
            let destination = reviewArchiveURL(id)
            do {
                try FileManager.default.moveItem(at: url, to: destination)
            } catch {
                try? FileManager.default.removeItem(at: pending)
                throw error
            }
            archive = destination
        }
        do {
            try FileManager.default.moveItem(at: pending, to: url)
        } catch {
            // L'ancienne reprend sa place.
            if let archive { try? FileManager.default.moveItem(at: archive, to: url) }
            try? FileManager.default.removeItem(at: pending)
            throw error
        }
        reviews[id] = review
        missingReviews.remove(id)
        reviewGenerations[id, default: 0] += 1
    }

    /// Met la relecture de côté (`review-<date>.json`) : à appeler quand la transcription brute change,
    /// car ses propositions visent les mots de l'ancienne version.
    func archiveReview(for id: UUID) {
        let url = reviewURL(id)
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.moveItem(at: url, to: reviewArchiveURL(id))
        }
        reviews[id] = nil
        missingReviews.insert(id)
        reviewGenerations[id, default: 0] += 1
    }

    /// `review-<date>.json` ; deux archivages dans la même seconde ne s'écrasent pas (suffixe).
    private func reviewArchiveURL(_ id: UUID) -> URL {
        let stamp = ISO8601DateFormatter().string(from: .now).replacingOccurrences(of: ":", with: "-")
        let archive = folderURL(for: id).appending(path: "review-\(stamp).json")
        guard FileManager.default.fileExists(atPath: archive.path) else { return archive }
        return folderURL(for: id).appending(path: "review-\(stamp)-\(UUID().uuidString.prefix(8)).json")
    }

    /// Dernier recours si le dossier de l'enregistrement n'est pas inscriptible : garde la transcription
    /// (peut-être payée) dans `Rescue/`. Une copie plus ancienne du même enregistrement est archivée à côté, jamais
    /// écrasée. Renvoie la copie, ou nil si elle n'a pas pu être écrite.
    private func saveRescueCopy(_ data: Data, id: UUID) -> URL? {
        let fm = FileManager.default
        let url = rescueCopyURL(for: id)
        try? fm.createDirectory(at: rescueFolderURL, withIntermediateDirectories: true)
        if fm.fileExists(atPath: url.path) {
            try? fm.moveItem(at: url, to: rescueFolderURL.appending(path: "transcript-\(id.uuidString)-\(Self.archiveStamp()).json"))
        }
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// Horodatage des archives : « 2026-12-15T09-30-00Z » (sans « : », interdit dans le Finder).
    private static func archiveStamp() -> String {
        ISO8601DateFormatter().string(from: .now).replacingOccurrences(of: ":", with: "-")
    }

    // MARK: - Fichiers

    nonisolated private static let metadataFileName = "recording.json"

    private func rawTranscriptURL(_ id: UUID) -> URL {
        folderURL(for: id).appending(path: "transcript.raw.json")
    }

    /// Nouvelle transcription écrite à part avant d'être mise en place (`saveRawTranscript`).
    func pendingTranscriptURL(_ id: UUID) -> URL {
        folderURL(for: id).appending(path: "transcript.raw.pending.json")
    }

    private func reviewURL(_ id: UUID) -> URL {
        folderURL(for: id).appending(path: "review.json")
    }

    private func write(_ recording: Recording) throws {
        let data = try Self.prettyEncoder.encode(recording)
        try data.write(to: folderURL(for: recording.id).appending(path: Self.metadataFileName), options: .atomic)
    }

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    private static let prettyEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private static let compactEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
}
