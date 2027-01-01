import Foundation
import Testing
@testable import Earfox

/// Marqueurs `.earfox-downloaded` / `.earfox-ready`, nettoyage au lancement et états, sur une racine
/// temporaire avec des étapes d'installation factices : jamais de réseau, jamais les vrais modèles.
@Suite("Modèles locaux : marqueurs et reprise")
@MainActor
struct LocalModelManagerTests {
    let root: URL
    let defaults: UserDefaults
    let suiteName: String
    let paths: LocalModelPaths

    static let large = "openai_whisper-large-v3-v20240930_626MB"
    static let small = "openai_whisper-small"
    static let base = "openai_whisper-base"
    static let diarization = LocalModelManager.diarizationModelID

    init() {
        root = FileManager.default.temporaryDirectory
            .appending(path: "earfox-models-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        suiteName = "earfox-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        paths = LocalModelPaths(root: root)
        // Garde-fou : les tests ne doivent jamais viser le vrai dossier des modèles.
        precondition(root.path != LocalModelManager.modelsRoot.path)
    }

    // MARK: - Outils

    private func cleanUp() {
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// Crée un dossier de modèle Whisper avec un fichier de 4 ko et les marqueurs demandés.
    @discardableResult
    private func makeWhisperFolder(_ variant: String, downloaded: Bool = false, ready: Bool = false) throws -> URL {
        let folder = paths.whisperFolder(variant)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 4096).write(to: folder.appending(path: "AudioEncoder.bin"))
        if downloaded { try Data().write(to: folder.appending(path: LocalModelManager.downloadedMarker)) }
        if ready { try Data().write(to: folder.appending(path: LocalModelManager.readyMarker)) }
        return folder
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// Vieillit un dossier et son contenu : un téléchargement interrompu depuis une heure.
    private func backdate(_ folder: URL) throws {
        let old = Date.now.addingTimeInterval(-3600)
        let fm = FileManager.default
        var items = [folder]
        if let enumerator = fm.enumerator(at: folder, includingPropertiesForKeys: nil) {
            while let url = enumerator.nextObject() as? URL { items.append(url) }
        }
        // Les fichiers d'abord : modifier un fichier ne touche pas la date du dossier, l'inverse non plus.
        for url in items.reversed() {
            try fm.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }
    }

    private func makeManager(_ installer: LocalModelInstaller = .failing) -> LocalModelManager {
        LocalModelManager(root: root, defaults: defaults, installer: installer)
    }

    /// Attend la fin d'une installation lancée par `download` (5 s au plus).
    private func waitUntilIdle(_ manager: LocalModelManager, _ id: String) async throws {
        for _ in 0..<500 where manager.isBusy(id) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!manager.isBusy(id))
    }

    // MARK: - Lancement

    @Test("Au lancement : dossiers sans marqueur supprimés, téléchargés et prêts gardés")
    func cleansOnlyUnmarkedFolders() throws {
        defer { cleanUp() }
        let ready = try makeWhisperFolder(Self.large, downloaded: true, ready: true)
        let downloaded = try makeWhisperFolder(Self.small, downloaded: true)
        let partial = try makeWhisperFolder(Self.base)
        let cache = paths.whisperDownloadCache(Self.base)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data().write(to: cache.appending(path: "AudioEncoder.bin.incomplete"))
        try backdate(partial)
        try backdate(cache)
        try backdate(ready)
        try backdate(downloaded)

        let manager = makeManager()

        #expect(exists(ready))
        #expect(exists(downloaded))
        #expect(!exists(partial))
        #expect(!exists(cache))
        #expect(manager.isInstalled(Self.large))
        #expect(manager.isDownloaded(Self.small))
        #expect(manager.state(for: Self.base) == .notInstalled)
        guard case .downloaded(let size, let error) = manager.state(for: Self.small) else {
            Issue.record("état attendu : téléchargé")
            return
        }
        #expect(size >= 4096)
        #expect(error == nil)
    }

    @Test("Dossier sans marqueur modifié récemment (téléchargement d'une autre instance) : pas touché")
    func keepsRecentUnmarkedFolder() throws {
        defer { cleanUp() }
        let partial = try makeWhisperFolder(Self.base)
        let cache = paths.whisperDownloadCache(Self.base)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data().write(to: cache.appending(path: "AudioEncoder.bin.incomplete"))
        try backdate(partial)
        // Seul le fichier en cours de téléchargement bouge encore.
        try FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: cache.appending(path: "AudioEncoder.bin.incomplete").path)

        let manager = makeManager()
        #expect(exists(partial))
        #expect(exists(cache))
        #expect(manager.state(for: Self.base) == .notInstalled)
    }

    @Test("Ancienne installation (seulement .earfox-ready) : gardée et installée")
    func keepsLegacyReadyFolder() throws {
        defer { cleanUp() }
        let folder = try makeWhisperFolder(Self.base, ready: true)
        let manager = makeManager()
        #expect(exists(folder))
        #expect(manager.isInstalled(Self.base))
    }

    @Test("Un modèle téléchargé mais pas préparé ne devient jamais actif")
    func downloadedModelIsNotActive() throws {
        defer { cleanUp() }
        try makeWhisperFolder(Self.large, downloaded: true)
        try makeWhisperFolder(Self.base, downloaded: true, ready: true)
        let manager = makeManager()
        #expect(manager.activeSpeechModelID == Self.base)
        #expect(manager.activeSpeechModel?.id == Self.base)
        #expect(manager.installedFolder(for: Self.large) == nil)
        #expect(defaults.string(forKey: LocalModelManager.activeSpeechModelKey) == Self.base)
    }

    @Test("Place occupée : modèles installés et téléchargés")
    func countsDownloadedBytes() throws {
        defer { cleanUp() }
        try makeWhisperFolder(Self.large, downloaded: true)
        try makeWhisperFolder(Self.base, downloaded: true, ready: true)
        let manager = makeManager()
        #expect(manager.totalInstalledBytes >= 2 * 4096)
    }

    // MARK: - Installation

    @Test("Installation complète : marqueur « téléchargé » avant la préparation, puis « prêt »")
    func fullInstallWritesBothMarkers() async throws {
        defer { cleanUp() }
        let log = InstallLog()
        let probe = StateProbe()
        let installer = LocalModelInstaller(
            downloadWhisper: { variant, base, report in
                log.add("download")
                try writeCompleteWhisperDownload(variant, base: base)
                report(0.5)
                log.report = report
            },
            fetchTokenizer: { variant, base in
                log.add("tokenizer")
                let folder = LocalModelPaths(root: base.deletingLastPathComponent()).whisperFolder(variant)
                log.markerSeenByTokenizer = FileManager.default.fileExists(atPath: folder.appending(path: LocalModelManager.downloadedMarker).path)
            },
            prepareWhisper: { folder, _ in
                log.add("prepare")
                log.markerSeen = FileManager.default.fileExists(atPath: folder.appending(path: LocalModelManager.downloadedMarker).path)
                // Une mise à jour du téléchargement qui arrive en retard, pendant la préparation : ignorée.
                log.report?(0.99)
                for _ in 0..<5 { await Task.yield() }
                try await Task.sleep(for: .milliseconds(50))
                await probe.capture()
            },
            installDiarization: { _, _ in Issue.record("pas de diarisation ici") }
        )
        let manager = makeManager(installer)
        probe.manager = manager
        probe.id = Self.large

        manager.download(Self.large)
        #expect(manager.state(for: Self.large) == .downloading(progress: 0))
        try await waitUntilIdle(manager, Self.large)

        #expect(log.steps == ["download", "tokenizer", "prepare"])
        // Marqué « téléchargé » dès la fin du téléchargement, avant même le tokenizer.
        #expect(log.markerSeenByTokenizer)
        #expect(log.markerSeen)
        #expect(probe.captured == .preparing)
        #expect(manager.isInstalled(Self.large))
        #expect(manager.activeSpeechModelID == Self.large)
        let folder = paths.whisperFolder(Self.large)
        #expect(exists(folder.appending(path: LocalModelManager.downloadedMarker)))
        #expect(exists(folder.appending(path: LocalModelManager.readyMarker)))
    }

    @Test("« Terminer l'installation » : pas de nouveau téléchargement, seulement la préparation")
    func finishInstallationSkipsDownload() async throws {
        defer { cleanUp() }
        try makeWhisperFolder(Self.large, downloaded: true)
        let log = InstallLog()
        let installer = LocalModelInstaller(
            downloadWhisper: { _, _, _ in log.add("download") },
            fetchTokenizer: { _, _ in log.add("tokenizer") },
            prepareWhisper: { _, _ in log.add("prepare") },
            installDiarization: { _, _ in }
        )
        let manager = makeManager(installer)
        #expect(manager.isDownloaded(Self.large))

        manager.finishInstallation(Self.large)
        #expect(manager.state(for: Self.large) == .preparing)
        try await waitUntilIdle(manager, Self.large)

        #expect(log.steps == ["prepare"])
        #expect(manager.isInstalled(Self.large))
    }

    @Test("Préparation ratée : fichiers gardés, état « téléchargé » avec le message")
    func preparationFailureKeepsFiles() async throws {
        defer { cleanUp() }
        let installer = LocalModelInstaller(
            downloadWhisper: { variant, base, _ in
                try writeCompleteWhisperDownload(variant, base: base)
            },
            prepareWhisper: { _, _ in throw TestError.boom },
            installDiarization: { _, _ in }
        )
        let manager = makeManager(installer)
        manager.download(Self.large)
        try await waitUntilIdle(manager, Self.large)

        let folder = paths.whisperFolder(Self.large)
        #expect(exists(folder.appending(path: "TextDecoder.mlmodelc/weights/weight.bin")))
        #expect(exists(folder.appending(path: LocalModelManager.downloadedMarker)))
        #expect(!exists(folder.appending(path: LocalModelManager.readyMarker)))
        guard case .downloaded(_, let error) = manager.state(for: Self.large) else {
            Issue.record("état attendu : téléchargé, obtenu \(manager.state(for: Self.large))")
            return
        }
        #expect(error?.contains("préparation") == true)
        #expect(!manager.isInstalled(Self.large))

        // Un nouveau lancement garde le téléchargement.
        let relaunched = makeManager()
        #expect(relaunched.isDownloaded(Self.large))
        #expect(exists(folder.appending(path: "TextDecoder.mlmodelc/weights/weight.bin")))
    }

    @Test("Téléchargement raté : fichiers partiels supprimés, état « échec »")
    func downloadFailureRemovesFiles() async throws {
        defer { cleanUp() }
        let installer = LocalModelInstaller(
            downloadWhisper: { variant, base, _ in
                let folder = LocalModelPaths(root: base.deletingLastPathComponent()).whisperFolder(variant)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data(repeating: 1, count: 4096).write(to: folder.appending(path: "TextDecoder.bin"))
                throw URLError(.notConnectedToInternet)
            },
            prepareWhisper: { _, _ in Issue.record("pas de préparation après un échec") },
            installDiarization: { _, _ in }
        )
        let manager = makeManager(installer)
        manager.download(Self.small)
        try await waitUntilIdle(manager, Self.small)

        #expect(!exists(paths.whisperFolder(Self.small)))
        #expect(manager.state(for: Self.small) == .failed("Pas de connexion internet."))
    }

    @Test("Téléchargement annulé : fichiers partiels supprimés, retour à « non installé »")
    func cancelDuringDownloadRemovesFiles() async throws {
        defer { cleanUp() }
        let installer = LocalModelInstaller(
            downloadWhisper: { variant, base, _ in
                let folder = LocalModelPaths(root: base.deletingLastPathComponent()).whisperFolder(variant)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data(repeating: 1, count: 4096).write(to: folder.appending(path: "TextDecoder.bin"))
                try await Task.sleep(for: .seconds(30))
            },
            prepareWhisper: { _, _ in Issue.record("pas de préparation après une annulation") },
            installDiarization: { _, _ in }
        )
        let manager = makeManager(installer)
        manager.download(Self.small)
        try await Task.sleep(for: .milliseconds(100))
        manager.cancelDownload(Self.small)
        try await waitUntilIdle(manager, Self.small)

        #expect(!exists(paths.whisperFolder(Self.small)))
        #expect(manager.state(for: Self.small) == .notInstalled)
    }

    // MARK: - Tokenizer

    @Test("Tokenizer raté après un téléchargement complet : fichiers gardés, préparation lancée quand même")
    func tokenizerFailureKeepsDownloadAndPrepares() async throws {
        defer { cleanUp() }
        let log = InstallLog()
        let installer = LocalModelInstaller(
            downloadWhisper: { variant, base, _ in
                log.add("download")
                try writeCompleteWhisperDownload(variant, base: base)
            },
            fetchTokenizer: { _, _ in
                log.add("tokenizer")
                throw URLError(.notConnectedToInternet)
            },
            prepareWhisper: { _, _ in log.add("prepare") },
            installDiarization: { _, _ in Issue.record("pas de diarisation ici") }
        )
        let manager = makeManager(installer)
        manager.download(Self.large)
        try await waitUntilIdle(manager, Self.large)

        #expect(log.steps == ["download", "tokenizer", "prepare"])
        #expect(manager.isInstalled(Self.large))
        #expect(exists(paths.whisperFolder(Self.large).appending(path: "AudioEncoder.mlmodelc/weights/weight.bin")))
    }

    @Test("Hors ligne juste après le téléchargement (tokenizer puis préparation ratés) : rien n'est perdu")
    func offlineAfterDownloadKeepsFiles() async throws {
        defer { cleanUp() }
        let installer = LocalModelInstaller(
            downloadWhisper: { variant, base, _ in try writeCompleteWhisperDownload(variant, base: base) },
            fetchTokenizer: { _, _ in throw URLError(.notConnectedToInternet) },
            prepareWhisper: { _, _ in throw URLError(.notConnectedToInternet) },
            installDiarization: { _, _ in }
        )
        let manager = makeManager(installer)
        manager.download(Self.large)
        try await waitUntilIdle(manager, Self.large)

        let folder = paths.whisperFolder(Self.large)
        #expect(exists(folder.appending(path: LocalModelManager.downloadedMarker)))
        #expect(exists(folder.appending(path: "AudioEncoder.mlmodelc/weights/weight.bin")))
        guard case .downloaded(_, let error) = manager.state(for: Self.large) else {
            Issue.record("état attendu : téléchargé, obtenu \(manager.state(for: Self.large))")
            return
        }
        #expect(error?.contains("internet") == true)
        // « Terminer l'installation » ne retélécharge rien.
        #expect(makeManager().isDownloaded(Self.large))
    }

    @Test("Annulation pendant le tokenizer : le téléchargement complet est gardé")
    func cancelDuringTokenizerKeepsDownload() async throws {
        defer { cleanUp() }
        let installer = LocalModelInstaller(
            downloadWhisper: { variant, base, _ in try writeCompleteWhisperDownload(variant, base: base) },
            fetchTokenizer: { _, _ in try await Task.sleep(for: .seconds(30)) },
            prepareWhisper: { _, _ in Issue.record("pas de préparation après une annulation") },
            installDiarization: { _, _ in }
        )
        let manager = makeManager(installer)
        manager.download(Self.large)
        try await Task.sleep(for: .milliseconds(100))
        manager.cancelDownload(Self.large)
        try await waitUntilIdle(manager, Self.large)

        #expect(exists(paths.whisperFolder(Self.large).appending(path: "AudioEncoder.mlmodelc/weights/weight.bin")))
        #expect(manager.isDownloaded(Self.large))
    }

    @Test("Téléchargement terminé sans les modèles CoreML indispensables : jamais marqué, supprimé, « échec »")
    func incompleteDownloadIsNotMarked() async throws {
        defer { cleanUp() }
        let installer = LocalModelInstaller(
            downloadWhisper: { variant, base, _ in
                // AudioEncoder et TextDecoder arrivés, MelSpectrogram manquant.
                let folder = try writeCompleteWhisperDownload(variant, base: base)
                try FileManager.default.removeItem(at: folder.appending(path: "MelSpectrogram.mlmodelc"))
            },
            fetchTokenizer: { _, _ in Issue.record("pas de tokenizer pour un téléchargement incomplet") },
            prepareWhisper: { _, _ in Issue.record("pas de préparation pour un téléchargement incomplet") },
            installDiarization: { _, _ in }
        )
        let manager = makeManager(installer)
        manager.download(Self.small)
        try await waitUntilIdle(manager, Self.small)

        #expect(!exists(paths.whisperFolder(Self.small)))
        guard case .failed(let message) = manager.state(for: Self.small) else {
            Issue.record("état attendu : échec, obtenu \(manager.state(for: Self.small))")
            return
        }
        #expect(message.contains("manquent"))
    }

    @Test("Modèles CoreML indispensables : compilés ou en paquets")
    func requiredWhisperFiles() throws {
        defer { cleanUp() }
        let folder = paths.whisperFolder(Self.base)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(!LocalModelManager.hasRequiredWhisperFiles(in: folder))
        for name in ["MelSpectrogram.mlmodelc", "AudioEncoder.mlpackage"] {
            try FileManager.default.createDirectory(at: folder.appending(path: name), withIntermediateDirectories: true)
        }
        #expect(!LocalModelManager.hasRequiredWhisperFiles(in: folder))
        try FileManager.default.createDirectory(at: folder.appending(path: "TextDecoder.mlmodelc"), withIntermediateDirectories: true)
        #expect(LocalModelManager.hasRequiredWhisperFiles(in: folder))
    }

    @Test("Annulation pendant une compilation qui va à son terme (cas réel) : gardé, pas marqué prêt")
    func cancelDuringUninterruptiblePreparation() async throws {
        defer { cleanUp() }
        try makeWhisperFolder(Self.large, downloaded: true)
        let installer = LocalModelInstaller(
            downloadWhisper: { _, _, _ in Issue.record("déjà téléchargé") },
            prepareWhisper: { _, _ in
                // Comme la compilation CoreML : ignore l'annulation et se termine normalement.
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { continuation.resume() }
                }
            },
            installDiarization: { _, _ in }
        )
        let manager = makeManager(installer)
        manager.finishInstallation(Self.large)
        try await Task.sleep(for: .milliseconds(50))
        manager.cancelDownload(Self.large)
        #expect(manager.state(for: Self.large) == .preparing)
        try await waitUntilIdle(manager, Self.large)

        let folder = paths.whisperFolder(Self.large)
        #expect(!exists(folder.appending(path: LocalModelManager.readyMarker)))
        #expect(exists(folder.appending(path: LocalModelManager.downloadedMarker)))
        #expect(manager.isDownloaded(Self.large))
        #expect(!manager.isInstalled(Self.large))
    }

    @Test("Annulation pendant la préparation : le téléchargement est gardé")
    func cancelDuringPreparationKeepsFiles() async throws {
        defer { cleanUp() }
        try makeWhisperFolder(Self.large, downloaded: true)
        let installer = LocalModelInstaller(
            downloadWhisper: { _, _, _ in Issue.record("déjà téléchargé") },
            prepareWhisper: { _, _ in try await Task.sleep(for: .seconds(30)) },
            installDiarization: { _, _ in }
        )
        let manager = makeManager(installer)
        manager.finishInstallation(Self.large)
        try await Task.sleep(for: .milliseconds(100))
        manager.cancelDownload(Self.large)
        try await waitUntilIdle(manager, Self.large)

        #expect(exists(paths.whisperFolder(Self.large).appending(path: "AudioEncoder.bin")))
        #expect(manager.state(for: Self.large) == .downloaded(sizeOnDisk: LocalModelManager.sizeOnDisk(paths.whisperFolder(Self.large)), error: nil))
    }

    @Test("Diarisation : une seule étape avec pourcentage, pas de marqueur « téléchargé »")
    func diarizationInstallsInOneStep() async throws {
        defer { cleanUp() }
        let probe = StateProbe()
        let installer = LocalModelInstaller(
            downloadWhisper: { _, _, _ in Issue.record("pas de Whisper ici") },
            prepareWhisper: { _, _ in Issue.record("pas de Whisper ici") },
            installDiarization: { base, report in
                let folder = LocalModelPaths(root: base.deletingLastPathComponent()).diarizationFolder
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data(repeating: 1, count: 2048).write(to: folder.appending(path: "Segmentation.bin"))
                report(0.4)
                try await Task.sleep(for: .milliseconds(50))
                await probe.capture()
            }
        )
        let manager = makeManager(installer)
        probe.manager = manager
        probe.id = Self.diarization
        manager.download(Self.diarization)
        try await waitUntilIdle(manager, Self.diarization)

        #expect(probe.captured == .downloading(progress: 0.4))
        #expect(manager.isInstalled(Self.diarization))
        #expect(manager.installedDiarizationModel?.id == Self.diarization)
        #expect(!exists(paths.diarizationFolder.appending(path: LocalModelManager.downloadedMarker)))
        #expect(exists(paths.diarizationFolder.appending(path: LocalModelManager.readyMarker)))
    }

    @Test("Supprimer un modèle téléchargé mais pas préparé")
    func deletesDownloadedModel() throws {
        defer { cleanUp() }
        let folder = try makeWhisperFolder(Self.small, downloaded: true)
        let manager = makeManager()
        try manager.delete(Self.small)
        #expect(!exists(folder))
        #expect(manager.state(for: Self.small) == .notInstalled)
    }

    @Test("Suppression bloquée pendant une transcription locale")
    func deleteBlockedWhileInUse() throws {
        defer { cleanUp() }
        let folder = try makeWhisperFolder(Self.base, downloaded: true, ready: true)
        let manager = makeManager()
        manager.isInUse = true
        #expect(throws: LocalModelManager.ModelInUseError.self) { try manager.delete(Self.base) }
        #expect(exists(folder))
        #expect(manager.isInstalled(Self.base))
    }

    @Test("Pendant une transcription locale : modèle seulement téléchargé supprimable, modèles installés protégés")
    func deleteDownloadedModelWhileInUse() throws {
        defer { cleanUp() }
        let downloaded = try makeWhisperFolder(Self.large, downloaded: true)
        // Un autre modèle installé mais pas actif : il servait peut-être avant un changement de modèle actif.
        let inactive = try makeWhisperFolder(Self.small, downloaded: true, ready: true)
        try makeWhisperFolder(Self.base, downloaded: true, ready: true)
        try FileManager.default.createDirectory(at: paths.diarizationFolder, withIntermediateDirectories: true)
        try Data().write(to: paths.diarizationFolder.appending(path: LocalModelManager.readyMarker))
        let manager = makeManager()
        manager.activeSpeechModelID = Self.base
        manager.isInUse = true

        try manager.delete(Self.large)
        #expect(!exists(downloaded))
        #expect(manager.state(for: Self.large) == .notInstalled)

        #expect(throws: LocalModelManager.ModelInUseError.self) { try manager.delete(Self.base) }
        #expect(throws: LocalModelManager.ModelInUseError.self) { try manager.delete(Self.small) }
        #expect(throws: LocalModelManager.ModelInUseError.self) { try manager.delete(Self.diarization) }
        #expect(exists(inactive))
        #expect(manager.isInstalled(Self.diarization))
    }

    // MARK: - Suppression interrompue

    @Test("Suppression : les marqueurs partent avant les poids")
    func removesMarkersFirst() throws {
        defer { cleanUp() }
        let folder = try makeWhisperFolder(Self.large, downloaded: true, ready: true)
        let cache = paths.whisperDownloadCache(Self.large)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let info = try #require(LocalModelManager.defaultCatalog.first { $0.id == Self.large })

        var removed: [String] = []
        try paths.removeFiles(for: info) { url in
            removed.append(url.lastPathComponent)
            try FileManager.default.removeItem(at: url)
        }
        #expect(removed == [Self.large, LocalModelManager.readyMarker, LocalModelManager.downloadedMarker, Self.large])
        #expect(!exists(folder))
        #expect(!exists(cache))
    }

    @Test("Arrêt en pleine suppression : jamais « installé » à côté de poids manquants")
    func interruptedDeletionIsNeverInstalled() throws {
        defer { cleanUp() }
        let folder = try makeWhisperFolder(Self.large, downloaded: true, ready: true)
        let info = try #require(LocalModelManager.defaultCatalog.first { $0.id == Self.large })

        // Plantage simulé : seuls les marqueurs et une partie des poids ont eu le temps de partir.
        #expect(throws: TestError.self) {
            try paths.removeFiles(for: info) { url in
                guard url != folder else {
                    try FileManager.default.removeItem(at: folder.appending(path: "AudioEncoder.bin"))
                    throw TestError.boom
                }
                try FileManager.default.removeItem(at: url)
            }
        }
        #expect(exists(folder))
        let relaunched = makeManager()
        #expect(!relaunched.isInstalled(Self.large))
        #expect(!relaunched.isDownloaded(Self.large))
    }

    // MARK: - App hôte des tests

    @Test("App hôte des tests : reconnue, et jamais de nettoyage du vrai dossier des modèles")
    func neverCleansRealModelsFromTestHost() {
        #expect(AppRuntime.isTestHost)
        #expect(!AppRuntime.mayCleanSharedFolders)
        #expect(!LocalModelManager.cleansUpOnLaunch(root: LocalModelManager.modelsRoot))
        // Même chemin écrit autrement.
        let samePath = URL(fileURLWithPath: LocalModelManager.modelsRoot.path + "/", isDirectory: true)
        #expect(!LocalModelManager.cleansUpOnLaunch(root: samePath))
        // Une racine à part (ces tests) est toujours nettoyée.
        #expect(LocalModelManager.cleansUpOnLaunch(root: root))
    }

    @Test("Les chemins de l'app ne changent pas")
    func appPathsUnchanged() {
        let base = LocalModelManager.modelsRoot
        #expect(LocalModelManager.whisperBase == base.appending(path: "whisper", directoryHint: .isDirectory))
        #expect(LocalModelManager.diarizationBase == base.appending(path: "diarization", directoryHint: .isDirectory))
        #expect(LocalModelManager.whisperFolder(Self.base).path.hasSuffix("whisper/models/argmaxinc/whisperkit-coreml/openai_whisper-base"))
    }

    @Test("Tokenizer téléchargé avec le modèle : bonne famille pour chaque modèle du catalogue")
    func tokenizerVariants() {
        // Le module WhisperKit n'est pas importé ici : on compare les noms des familles.
        func family(_ id: String) -> String? { LocalModelManager.tokenizerVariant(for: id).map { String(describing: $0) } }
        #expect(family(Self.large) == "large-v3")
        #expect(family(Self.small) == "small")
        #expect(family(Self.base) == "base")
        let speechModels = LocalModelManager.defaultCatalog.filter { $0.kind == .speechToText }
        #expect(speechModels.allSatisfy { LocalModelManager.tokenizerVariant(for: $0.id) != nil })
    }
}

// MARK: - Doublures

private enum TestError: Error { case boom }

/// Téléchargement Whisper factice mais complet : les trois modèles CoreML indispensables, avec des poids.
@discardableResult
private nonisolated func writeCompleteWhisperDownload(_ variant: String, base: URL) throws -> URL {
    let folder = LocalModelPaths(root: base.deletingLastPathComponent()).whisperFolder(variant)
    for name in LocalModelManager.requiredWhisperModels {
        let weights = folder.appending(path: "\(name).mlmodelc/weights", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: weights, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 4096).write(to: weights.appending(path: "weight.bin"))
    }
    return folder
}

extension LocalModelInstaller {
    /// Échoue si une étape est appelée : pour les tests qui ne doivent rien installer.
    static let failing = LocalModelInstaller(
        downloadWhisper: { _, _, _ in Issue.record("téléchargement inattendu"); throw CancellationError() },
        fetchTokenizer: { _, _ in Issue.record("tokenizer inattendu"); throw CancellationError() },
        prepareWhisper: { _, _ in Issue.record("préparation inattendue"); throw CancellationError() },
        installDiarization: { _, _ in Issue.record("installation inattendue"); throw CancellationError() }
    )
}

/// Journal des étapes appelées, depuis n'importe quel thread.
private nonisolated final class InstallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _steps: [String] = []
    private var _markerSeen = false

    func add(_ step: String) {
        lock.lock(); defer { lock.unlock() }
        _steps.append(step)
    }

    var steps: [String] {
        lock.lock(); defer { lock.unlock() }
        return _steps
    }

    var markerSeen: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _markerSeen }
        set { lock.lock(); defer { lock.unlock() }; _markerSeen = newValue }
    }

    private var _markerSeenByTokenizer = false

    /// Marqueur « téléchargé » déjà présent quand le tokenizer est demandé.
    var markerSeenByTokenizer: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _markerSeenByTokenizer }
        set { lock.lock(); defer { lock.unlock() }; _markerSeenByTokenizer = newValue }
    }

    private var _report: (@Sendable (Double) -> Void)?

    /// Rappel de progression du téléchargement, gardé pour simuler une mise à jour en retard.
    var report: (@Sendable (Double) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _report }
        set { lock.lock(); defer { lock.unlock() }; _report = newValue }
    }
}

/// Lit l'état d'un modèle sur le thread principal pendant une étape factice.
@MainActor
private final class StateProbe: Sendable {
    weak var manager: LocalModelManager?
    var id = ""
    var captured: LocalModelState?

    func capture() {
        captured = manager?.state(for: id)
    }
}
