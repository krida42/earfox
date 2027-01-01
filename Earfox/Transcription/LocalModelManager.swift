import Foundation
import os
import Observation
@preconcurrency import FluidAudio
@preconcurrency import WhisperKit

// CONTRAT partagé avec l'interface des Réglages (onglet Modèles).
// Ne pas changer les signatures publiques sans prévenir.

nonisolated enum LocalModelKind: String, Codable, Hashable, Sendable {
    case speechToText
    case diarization
}

/// Un modèle local téléchargeable.
nonisolated struct LocalModelInfo: Identifiable, Hashable, Sendable {
    var id: String
    var kind: LocalModelKind
    /// Nom affiché, par exemple "Whisper Large v3 Turbo".
    var name: String
    /// Une ligne d'explication, par exemple "Le plus précis. Recommandé pour le français."
    var summary: String
    /// Taille approximative du téléchargement, en octets.
    var approximateSizeBytes: Int64
    /// Langues prises en charge, en clair ("99 langues", "25 langues européennes"…).
    var languages: String
    /// 1 à 3.
    var speed: Int
    /// 1 à 3.
    var quality: Int
    var isRecommended: Bool
}

nonisolated enum LocalModelState: Equatable, Sendable {
    case notInstalled
    /// Téléchargement des fichiers ; progress : 0…1.
    case downloading(progress: Double)
    /// Fichiers téléchargés, premier chargement en cours : WhisperKit compile le modèle pour le Neural Engine.
    /// Durée inconnue (plusieurs minutes pour Large v3 Turbo) et sans avancement mesurable.
    case preparing
    /// Fichiers téléchargés mais pas encore préparés (app quittée ou préparation ratée pendant l'installation).
    /// `error` : message de la dernière préparation ratée, s'il y en a une.
    case downloaded(sizeOnDisk: Int64, error: String?)
    case installed(sizeOnDisk: Int64)
    case failed(String)
}

/// Emplacements des modèles sous une racine donnée (`LocalModelManager.modelsRoot` dans l'app,
/// un dossier temporaire dans les tests).
nonisolated struct LocalModelPaths: Sendable {
    var root: URL

    /// Racine de téléchargement WhisperKit (aussi dossier des tokenizers).
    var whisperBase: URL { root.appending(path: "whisper", directoryHint: .isDirectory) }

    /// Racine passée à FluidAudio ; les fichiers vont dans `diarizationFolder`.
    var diarizationBase: URL { root.appending(path: "diarization", directoryHint: .isDirectory) }

    /// Dossier où FluidAudio range la diarisation (nom fourni par la bibliothèque, actuellement `speaker-diarization`).
    var diarizationFolder: URL {
        diarizationBase.appending(path: Repo.diarizer.folderName, directoryHint: .isDirectory)
    }

    func whisperFolder(_ variant: String) -> URL {
        whisperBase
            .appending(path: "models", directoryHint: .isDirectory)
            .appending(path: LocalModelManager.whisperRepo, directoryHint: .isDirectory)
            .appending(path: variant, directoryHint: .isDirectory)
    }

    /// Cache du Hub où WhisperKit écrit les fichiers en cours de téléchargement (`*.incomplete`).
    /// Il n'est pas nettoyé par le Hub en cas d'annulation : on le supprime nous-mêmes.
    func whisperDownloadCache(_ variant: String) -> URL {
        whisperBase
            .appending(path: "models", directoryHint: .isDirectory)
            .appending(path: LocalModelManager.whisperRepo, directoryHint: .isDirectory)
            .appending(path: ".cache/huggingface/download", directoryHint: .isDirectory)
            .appending(path: variant, directoryHint: .isDirectory)
    }

    func folder(for info: LocalModelInfo) -> URL {
        switch info.kind {
        case .speechToText: whisperFolder(info.id)
        case .diarization: diarizationFolder
        }
    }

    /// Supprime les fichiers d'un modèle et ses restes de téléchargement.
    /// Les marqueurs partent en premier (« prêt », puis « téléchargé ») : un arrêt en pleine suppression
    /// (plantage, Mac éteint) ne laisse jamais un modèle marqué prêt à côté de poids manquants.
    /// - Parameter removeItem: suppression d'un fichier ou dossier ; remplaçable dans les tests.
    func removeFiles(
        for info: LocalModelInfo,
        removeItem: (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }
    ) throws {
        let fm = FileManager.default
        if info.kind == .speechToText {
            let cache = whisperDownloadCache(info.id)
            if fm.fileExists(atPath: cache.path) { try? removeItem(cache) }
        }
        let folder = folder(for: info)
        for marker in [LocalModelManager.readyMarker, LocalModelManager.downloadedMarker] {
            let url = folder.appending(path: marker)
            if fm.fileExists(atPath: url.path) { try removeItem(url) }
        }
        if fm.fileExists(atPath: folder.path) {
            try removeItem(folder)
        }
    }
}

/// Les étapes longues d'une installation. Remplaçables dans les tests (pas de réseau ni de CoreML).
nonisolated struct LocalModelInstaller: Sendable {
    /// Télécharge les fichiers d'un modèle Whisper sous `base` ; `report` reçoit l'avancement de 0 à 1.
    var downloadWhisper: @Sendable (_ variant: String, _ base: URL, _ report: @escaping @Sendable (Double) -> Void) async throws -> Void
    /// Récupère le tokenizer d'un modèle Whisper (quelques Mo) dans `tokenizerFolder`, pour que la préparation
    /// n'ait plus besoin d'internet. Facultatif : en cas d'échec, la préparation le récupère elle-même.
    var fetchTokenizer: @Sendable (_ variant: String, _ tokenizerFolder: URL) async throws -> Void = { _, _ in }
    /// Premier chargement d'un modèle Whisper déjà téléchargé : tokenizer (s'il manque) + compilation pour ce Mac.
    var prepareWhisper: @Sendable (_ folder: URL, _ tokenizerFolder: URL) async throws -> Void
    /// Télécharge et charge la diarisation FluidAudio (une seule étape, avancement de 0 à 1).
    var installDiarization: @Sendable (_ base: URL, _ report: @escaping @Sendable (Double) -> Void) async throws -> Void

    static let live = LocalModelInstaller(
        downloadWhisper: { variant, base, report in
            try await LocalModelManager.downloadWhisper(variant: variant, base: base, report: report)
        },
        fetchTokenizer: { variant, tokenizerFolder in
            try await LocalModelManager.fetchTokenizer(variant: variant, tokenizerFolder: tokenizerFolder)
        },
        prepareWhisper: { folder, tokenizerFolder in
            try await LocalModelManager.prepareWhisper(folder: folder, tokenizerFolder: tokenizerFolder)
        },
        installDiarization: { base, report in
            try await LocalModelManager.installDiarization(base: base, report: report)
        }
    )
}

/// Télécharge, liste et supprime les modèles locaux (WhisperKit, FluidAudio).
///
/// Dossiers, dans `~/Library/Application Support/Earfox/Models/` :
/// - `whisper/models/argmaxinc/whisperkit-coreml/<variante>/` : un dossier par modèle Whisper
///   (+ `whisper/models/openai/…` : tokenizers, quelques Mo, partagés) ;
/// - `diarization/speaker-diarization/` : modèles de diarisation FluidAudio.
///
/// Marqueurs dans le dossier d'un modèle :
/// - `.earfox-downloaded` : tous les fichiers Whisper sont téléchargés (écrit dès la fin du téléchargement,
///   avant le tokenizer et la préparation) ;
/// - `.earfox-ready` : modèle complet et vérifié (chargé une fois après téléchargement).
/// Au lancement, seuls les dossiers sans aucun des deux marqueurs sont supprimés (téléchargements interrompus),
/// et jamais dans le vrai dossier depuis l'app hôte des tests ou à côté d'une autre instance (`cleansUpOnLaunch`).
@Observable
final class LocalModelManager {
    /// Tous les modèles proposés, dans l'ordre d'affichage.
    private(set) var catalog: [LocalModelInfo] = []
    /// État par identifiant de modèle.
    private(set) var states: [String: LocalModelState] = [:]

    /// Modèle de transcription locale utilisé (persisté). Doit être installé pour être choisi.
    var activeSpeechModelID: String? {
        didSet { defaults.set(activeSpeechModelID, forKey: Self.activeSpeechModelKey) }
    }

    @ObservationIgnored private var downloadTasks: [String: Task<Void, Never>] = [:]

    /// Vrai pendant une transcription locale : les modèles installés ne peuvent pas être supprimés.
    var isInUse = false

    /// Emplacements des modèles de cette instance.
    let paths: LocalModelPaths
    private let defaults: UserDefaults
    private let installer: LocalModelInstaller

    // MARK: - Emplacements

    nonisolated static let diarizationModelID = "fluidaudio.offline-diarizer"
    nonisolated static let whisperRepo = "argmaxinc/whisperkit-coreml"
    nonisolated static let readyMarker = ".earfox-ready"
    nonisolated static let downloadedMarker = ".earfox-downloaded"
    nonisolated static let activeSpeechModelKey = "localModels.activeSpeechModelID"

    private static let logger = Logger(subsystem: "app.earfox.Earfox", category: "LocalModels")

    nonisolated static var modelsRoot: URL {
        URL.applicationSupportDirectory
            .appending(path: "Earfox", directoryHint: .isDirectory)
            .appending(path: "Models", directoryHint: .isDirectory)
    }

    /// Emplacements réels de l'app (utilisés par les moteurs).
    nonisolated static var appPaths: LocalModelPaths { LocalModelPaths(root: modelsRoot) }

    /// Racine de téléchargement WhisperKit (aussi dossier des tokenizers).
    nonisolated static var whisperBase: URL { appPaths.whisperBase }

    /// Racine passée à FluidAudio ; les fichiers vont dans `diarizationFolder`.
    nonisolated static var diarizationBase: URL { appPaths.diarizationBase }

    nonisolated static var diarizationFolder: URL { appPaths.diarizationFolder }

    nonisolated static func whisperFolder(_ variant: String) -> URL { appPaths.whisperFolder(variant) }

    nonisolated static func whisperDownloadCache(_ variant: String) -> URL { appPaths.whisperDownloadCache(variant) }

    nonisolated static func folder(for info: LocalModelInfo) -> URL { appPaths.folder(for: info) }

    /// Supprime les fichiers d'un modèle et ses restes de téléchargement.
    nonisolated static func removeFiles(for info: LocalModelInfo) throws { try appPaths.removeFiles(for: info) }

    // MARK: - Catalogue

    nonisolated static let defaultCatalog: [LocalModelInfo] = [
        LocalModelInfo(
            id: "openai_whisper-large-v3-v20240930_626MB",
            kind: .speechToText,
            name: "Whisper Large v3 Turbo",
            summary: String(localized: "Le plus précis. Recommandé pour le français."),
            approximateSizeBytes: 627_000_000,
            languages: String(localized: "99 langues"),
            speed: 2, quality: 3, isRecommended: true
        ),
        LocalModelInfo(
            id: "openai_whisper-small",
            kind: .speechToText,
            name: "Whisper Small",
            summary: String(localized: "Plus rapide, un peu moins précis."),
            approximateSizeBytes: 486_000_000,
            languages: String(localized: "99 langues"),
            speed: 3, quality: 2, isRecommended: false
        ),
        LocalModelInfo(
            id: "openai_whisper-base",
            kind: .speechToText,
            name: "Whisper Base",
            summary: String(localized: "Très léger, pour tester ou les petits Mac."),
            approximateSizeBytes: 147_000_000,
            languages: String(localized: "99 langues"),
            speed: 3, quality: 1, isRecommended: false
        ),
        LocalModelInfo(
            id: diarizationModelID,
            kind: .diarization,
            name: String(localized: "Séparation des voix"),
            summary: String(localized: "Reconnaît qui parle. Nécessaire pour transcrire en local."),
            approximateSizeBytes: 22_000_000,
            languages: String(localized: "Toutes les langues"),
            speed: 3, quality: 3, isRecommended: true
        ),
    ]

    /// - Parameters:
    ///   - root: racine des modèles ; un dossier temporaire dans les tests.
    ///   - defaults: où retenir le modèle actif ; une suite à part dans les tests.
    ///   - installer: étapes de téléchargement et de préparation ; factices dans les tests.
    init(
        root: URL = LocalModelManager.modelsRoot,
        defaults: UserDefaults = .standard,
        installer: LocalModelInstaller = .live
    ) {
        paths = LocalModelPaths(root: root)
        self.defaults = defaults
        self.installer = installer
        catalog = Self.defaultCatalog
        activeSpeechModelID = defaults.string(forKey: Self.activeSpeechModelKey)
        if Self.cleansUpOnLaunch(root: root) { removeIncompleteDownloads() }
        refresh()
    }

    /// Nettoyage au lancement : toujours sur une racine à part (tests), mais sur le vrai dossier des modèles
    /// seulement dans l'app lancée normalement et seule à tourner. L'app hôte des tests (c'est Earfox) ou une
    /// seconde instance supprimeraient sinon un vrai téléchargement resté immobile (Mac en veille).
    static func cleansUpOnLaunch(root: URL) -> Bool {
        root.standardizedFileURL.path != modelsRoot.standardizedFileURL.path || AppRuntime.mayCleanSharedFolders
    }

    func state(for id: String) -> LocalModelState { states[id] ?? .notInstalled }

    func isInstalled(_ id: String) -> Bool {
        if case .installed = state(for: id) { return true }
        return false
    }

    /// Vrai pendant le téléchargement ou la préparation.
    func isDownloading(_ id: String) -> Bool {
        switch state(for: id) {
        case .downloading, .preparing: true
        default: false
        }
    }

    /// Fichiers téléchargés, installation à terminer.
    func isDownloaded(_ id: String) -> Bool {
        if case .downloaded = state(for: id) { return true }
        return false
    }

    /// Vrai tant qu'une installation lancée par `download` n'est pas terminée.
    func isBusy(_ id: String) -> Bool { downloadTasks[id] != nil }

    /// Modèle de diarisation installé (il n'y en a qu'un à la fois).
    var installedDiarizationModel: LocalModelInfo? {
        catalog.first { $0.kind == .diarization && isInstalled($0.id) }
    }

    /// Modèle de transcription actif s'il est installé.
    var activeSpeechModel: LocalModelInfo? {
        guard let id = activeSpeechModelID, isInstalled(id) else { return nil }
        return catalog.first { $0.id == id }
    }

    /// Dossier d'un modèle installé (nil sinon).
    func installedFolder(for id: String) -> URL? {
        guard isInstalled(id), let info = catalog.first(where: { $0.id == id }) else { return nil }
        return paths.folder(for: info)
    }

    // MARK: - État

    /// Recalcule le catalogue et l'état d'installation depuis le disque.
    func refresh() {
        var updated: [String: LocalModelState] = [:]
        for info in catalog {
            if downloadTasks[info.id] != nil, let current = states[info.id] {
                updated[info.id] = current
                continue
            }
            let folder = paths.folder(for: info)
            if Self.hasMarker(Self.readyMarker, in: folder) {
                updated[info.id] = .installed(sizeOnDisk: Self.sizeOnDisk(folder))
            } else if Self.hasMarker(Self.downloadedMarker, in: folder) {
                // Garde le message de la dernière préparation ratée.
                var error: String?
                if case .downloaded(_, let previous) = states[info.id] { error = previous }
                updated[info.id] = .downloaded(sizeOnDisk: Self.sizeOnDisk(folder), error: error)
            } else if case .failed(let message) = states[info.id] {
                updated[info.id] = .failed(message)
            } else {
                updated[info.id] = .notInstalled
            }
        }
        states = updated
        ensureActiveSpeechModel()
    }

    private func ensureActiveSpeechModel() {
        if let id = activeSpeechModelID, isInstalled(id) { return }
        let firstInstalled = catalog.first { $0.kind == .speechToText && isInstalled($0.id) }?.id
        if activeSpeechModelID != firstInstalled {
            activeSpeechModelID = firstInstalled
        }
    }

    // MARK: - Téléchargement

    /// Lance l'installation en tâche de fond : `.downloading(progress:)` pendant le téléchargement,
    /// `.preparing` pendant le premier chargement, puis `.installed` ou `.failed`.
    /// Si les fichiers sont déjà téléchargés (`.earfox-downloaded`), passe directement à la préparation.
    /// Le premier modèle de transcription installé devient actif.
    func download(_ id: String) {
        guard downloadTasks[id] == nil, let info = catalog.first(where: { $0.id == id }) else { return }
        let resumes = info.kind == .speechToText && Self.hasMarker(Self.downloadedMarker, in: paths.folder(for: info))
        states[id] = resumes ? .preparing : .downloading(progress: 0)
        downloadTasks[id] = Task { [weak self] in
            guard let self else { return }
            do {
                try await install(id)
                downloadTasks[id] = nil
                refresh()
            } catch {
                downloadTasks[id] = nil
                handleInstallFailure(info, error: error, cancelled: error is CancellationError || Task.isCancelled)
            }
        }
    }

    /// Termine l'installation d'un modèle déjà téléchargé : seule la préparation est relancée.
    func finishInstallation(_ id: String) {
        download(id)
    }

    /// Télécharge (si besoin), prépare et vérifie un modèle (attend la fin). Utilisé par `download` et par les tests.
    func install(_ id: String) async throws {
        guard let info = catalog.first(where: { $0.id == id }) else { return }
        let folder = paths.folder(for: info)
        let report = progressReporter(for: id)
        switch info.kind {
        case .speechToText:
            if !Self.hasMarker(Self.downloadedMarker, in: folder) {
                states[id] = .downloading(progress: 0)
                try await installer.downloadWhisper(id, paths.whisperBase, report)
                // Téléchargement complet : marqué tout de suite, pour que ces fichiers survivent à tout ce qui
                // suit (tokenizer, préparation, annulation). Un dossier incomplet n'est jamais marqué.
                guard Self.hasRequiredWhisperFiles(in: folder) else { throw IncompleteDownloadError() }
                try Data().write(to: folder.appending(path: Self.downloadedMarker))
                // Le tokenizer évite à la préparation d'avoir besoin d'internet. Facultatif : un échec ici ne
                // coûte jamais les centaines de Mo déjà téléchargés, la préparation le récupérera.
                do {
                    try await installer.fetchTokenizer(id, paths.whisperBase)
                } catch {
                    try Task.checkCancellation()
                    Self.logger.notice("Tokenizer de \(id, privacy: .public) non récupéré, la préparation s'en chargera : \(error.localizedDescription, privacy: .public)")
                }
                try Task.checkCancellation()
            }
            states[id] = .preparing
            try await installer.prepareWhisper(folder, paths.whisperBase)
        case .diarization:
            // Téléchargement et chargement se mêlent chez FluidAudio (22 Mo, quelques secondes) : une seule étape.
            states[id] = .downloading(progress: 0)
            try await installer.installDiarization(paths.diarizationBase, report)
        }
        try Task.checkCancellation()
        try Data().write(to: folder.appending(path: Self.readyMarker))
        states[id] = .installed(sizeOnDisk: Self.sizeOnDisk(folder))
        ensureActiveSpeechModel()
    }

    /// Après un échec ou une annulation : un téléchargement complet est gardé (seule la préparation
    /// sera à refaire), un téléchargement partiel est supprimé.
    private func handleInstallFailure(_ info: LocalModelInfo, error: Error, cancelled: Bool) {
        let folder = paths.folder(for: info)
        let keepsFiles = Self.hasMarker(Self.downloadedMarker, in: folder)
        if !keepsFiles {
            try? paths.removeFiles(for: info)
        }
        refresh()
        guard !cancelled else { return }
        if keepsFiles {
            states[info.id] = .downloaded(sizeOnDisk: Self.sizeOnDisk(folder), error: Self.describePreparation(error))
        } else {
            states[info.id] = .failed(Self.describe(error))
        }
    }

    /// Publie l'avancement du téléchargement. Ignoré hors de la phase de téléchargement : une mise à jour
    /// en retard ne doit pas remplacer « Préparation… » par un pourcentage.
    private func progressReporter(for id: String) -> @Sendable (Double) -> Void {
        { [weak self] fraction in
            Task { @MainActor in
                guard let self, case .downloading(let shown) = self.states[id] else { return }
                let clamped = min(max(fraction, 0), 1)
                // Jamais de recul (FluidAudio charge ses modèles en deux passes, chacune de 0 à 100 %).
                guard clamped >= shown else { return }
                self.states[id] = .downloading(progress: clamped)
            }
        }
    }

    @concurrent
    nonisolated static func downloadWhisper(variant: String, base: URL, report: @escaping @Sendable (Double) -> Void) async throws {
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        _ = try await WhisperKit.download(
            variant: variant,
            downloadBase: base,
            from: whisperRepo
        ) { progress in
            // Les derniers 2 % couvrent le tokenizer, récupéré juste après (voir `install`).
            report(progress.fractionCompleted * 0.98)
        }
        // Annulé pendant le téléchargement : rien ne garantit que tous les fichiers sont arrivés.
        try Task.checkCancellation()
    }

    /// Modèles CoreML sans lesquels WhisperKit refuse de charger (compilés `.mlmodelc` ou paquets `.mlpackage`).
    nonisolated static let requiredWhisperModels = ["MelSpectrogram", "AudioEncoder", "TextDecoder"]

    /// Vrai si le dossier contient tous les modèles CoreML indispensables : condition pour le marquer téléchargé.
    nonisolated static func hasRequiredWhisperFiles(in folder: URL) -> Bool {
        let fm = FileManager.default
        return requiredWhisperModels.allSatisfy { name in
            fm.fileExists(atPath: folder.appending(path: "\(name).mlmodelc").path)
                || fm.fileExists(atPath: folder.appending(path: "\(name).mlpackage").path)
        }
    }

    /// Le téléchargement s'est terminé sans tous les fichiers indispensables.
    struct IncompleteDownloadError: LocalizedError {
        var errorDescription: String? {
            String(localized: "des fichiers du modèle manquent. Réessaie.")
        }
    }

    /// Tokenizer (quelques Mo) rangé là où WhisperKit le cherche (`tokenizerFolder/models/openai/…`).
    @concurrent
    nonisolated static func fetchTokenizer(variant: String, tokenizerFolder: URL) async throws {
        guard let tokenizerVariant = tokenizerVariant(for: variant) else { return }
        _ = try await ModelUtilities.loadTokenizer(for: tokenizerVariant, tokenizerFolder: tokenizerFolder)
    }

    /// Famille Whisper d'un modèle du catalogue, pour savoir quel tokenizer télécharger.
    nonisolated static func tokenizerVariant(for modelID: String) -> ModelVariant? {
        let id = modelID.lowercased()
        if id.contains("large-v3") { return .largev3 }
        if id.contains("large-v2") { return .largev2 }
        if id.contains("medium") { return id.contains(".en") ? .mediumEn : .medium }
        if id.contains("small") { return id.contains(".en") ? .smallEn : .small }
        if id.contains("base") { return id.contains(".en") ? .baseEn : .base }
        if id.contains("tiny") { return id.contains(".en") ? .tinyEn : .tiny }
        return nil
    }

    /// Premier chargement : compile le modèle pour ce Mac (et récupère le tokenizer s'il manque encore).
    /// Ne peut pas être interrompu en cours de compilation.
    @concurrent
    nonisolated static func prepareWhisper(folder: URL, tokenizerFolder: URL) async throws {
        let config = WhisperKitConfig(
            modelFolder: folder.path,
            tokenizerFolder: tokenizerFolder,
            verbose: false,
            logLevel: .error,
            prewarm: false,
            load: true,
            download: false
        )
        let whisper = try await WhisperKit(config)
        await whisper.unloadModels()
    }

    @concurrent
    nonisolated static func installDiarization(base: URL, report: @escaping @Sendable (Double) -> Void) async throws {
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        // Deux passes de chargement, chacune rapportée de 0 à 1 : on les étale sur 0–50 % puis 50–100 %.
        let pass = OSAllocatedUnfairLock(initialState: (index: 0, last: 0.0))
        _ = try await OfflineDiarizerModels.load(from: base) { progress in
            let fraction = progress.fractionCompleted
            let overall: Double = pass.withLock { state in
                if fraction + 0.01 < state.last { state.index += 1 }
                state.last = fraction
                return min(1, (Double(min(state.index, 1)) + fraction) / 2)
            }
            report(overall)
        }
        report(1)
    }

    /// Annule l'installation en cours. Pendant la préparation, la compilation va à son terme
    /// puis les fichiers téléchargés sont gardés.
    func cancelDownload(_ id: String) {
        downloadTasks[id]?.cancel()
    }

    /// Supprime les fichiers du modèle. Si c'était le modèle actif, un autre modèle installé devient actif.
    /// Pendant une transcription locale, tout modèle installé peut servir (le modèle actif, la séparation
    /// des voix, ou l'ancien modèle actif si on en a changé en cours de route) : sa suppression est refusée.
    /// Un modèle seulement téléchargé, jamais utilisé avant sa préparation, reste supprimable.
    func delete(_ id: String) throws {
        guard !(isInUse && isInstalled(id)) else { throw ModelInUseError() }
        guard downloadTasks[id] == nil, let info = catalog.first(where: { $0.id == id }) else { return }
        // Même si la suppression échoue en cours de route (marqueurs déjà retirés), l'état affiché suit le disque.
        defer { refresh() }
        try paths.removeFiles(for: info)
        states[id] = .notInstalled
    }

    /// Place totale prise par les modèles sur le disque (installés ou téléchargés).
    var totalInstalledBytes: Int64 {
        states.values.reduce(0) { total, state in
            switch state {
            case .installed(let size), .downloaded(let size, _): total + size
            default: total
            }
        }
    }

    /// Espace libre sur le disque, si disponible.
    var freeDiskBytes: Int64? {
        let values = try? URL.homeDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    struct ModelInUseError: LocalizedError {
        var errorDescription: String? {
            String(localized: "Une transcription locale est en cours. Attends qu'elle se termine pour supprimer un modèle.")
        }
    }

    /// Un dossier sans marqueur modifié récemment est peut-être un téléchargement en cours dans une autre
    /// instance d'Earfox (par exemple l'app hôte des tests pendant que l'app tourne) : on n'y touche pas.
    nonisolated static let incompleteDownloadGracePeriod: TimeInterval = 10 * 60

    /// Supprime les téléchargements interrompus : dossiers sans `.earfox-ready` ni `.earfox-downloaded`,
    /// et fichiers `.incomplete` du cache du Hub, s'ils n'ont pas bougé depuis 10 minutes.
    /// Un modèle prêt, ou téléchargé dont la préparation a été interrompue, n'est jamais supprimé.
    private func removeIncompleteDownloads() {
        guard downloadTasks.isEmpty else { return }
        for info in catalog {
            let folder = paths.folder(for: info)
            if Self.hasMarker(Self.readyMarker, in: folder) || Self.hasMarker(Self.downloadedMarker, in: folder) {
                continue
            }
            var locations = [folder]
            if info.kind == .speechToText { locations.append(paths.whisperDownloadCache(info.id)) }
            if let latest = Self.latestModification(in: locations),
               Date.now.timeIntervalSince(latest) < Self.incompleteDownloadGracePeriod {
                continue
            }
            try? paths.removeFiles(for: info)
        }
    }

    /// Date de modification la plus récente parmi ces dossiers et tout ce qu'ils contiennent (nil s'ils n'existent pas).
    nonisolated static func latestModification(in folders: [URL]) -> Date? {
        let fm = FileManager.default
        var latest: Date?
        func consider(_ url: URL) {
            guard let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return }
            if latest.map({ date > $0 }) ?? true { latest = date }
        }
        for folder in folders where fm.fileExists(atPath: folder.path) {
            consider(folder)
            let enumerator = fm.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])
            while let url = enumerator?.nextObject() as? URL { consider(url) }
        }
        return latest
    }

    // MARK: - Utilitaires

    nonisolated static func hasMarker(_ marker: String, in folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: folder.appending(path: marker).path)
    }

    nonisolated static func sizeOnDisk(_ folder: URL) -> Int64 {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
        }
        return total
    }

    private static func describe(_ error: Error) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost:
                return String(localized: "Pas de connexion internet.")
            case .timedOut:
                return String(localized: "Le téléchargement a expiré. Réessaie.")
            default:
                break
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileWriteOutOfSpaceError {
            return String(localized: "Plus assez de place sur le disque.")
        }
        return String(localized: "Échec du téléchargement : \(error.localizedDescription)")
    }

    /// Échec de la préparation (fichiers gardés). Si le tokenizer manque encore (récupération ratée juste
    /// après le téléchargement, ou téléchargement fait par une version précédente), elle le récupère :
    /// il faut alors internet.
    private static func describePreparation(_ error: Error) -> String {
        let offline: [URLError.Code] = [.notConnectedToInternet, .networkConnectionLost, .timedOut]
        // Hors ligne, le Hub lève sa propre erreur (type interne) : « Repository not available locally ».
        let hubOffline = String(describing: error).lowercased().contains("offline")
            || error.localizedDescription.lowercased().contains("not available locally")
        if hubOffline || (error as? URLError).map({ offline.contains($0.code) }) == true {
            return String(localized: "Pas de connexion internet : la préparation récupère aussi quelques fichiers. Réessaie une fois connecté.")
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileWriteOutOfSpaceError {
            return String(localized: "Plus assez de place sur le disque pour préparer le modèle.")
        }
        return String(localized: "La préparation a échoué : \(error.localizedDescription)")
    }
}
