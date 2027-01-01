import Foundation

// MARK: - API publique de l'enregistrement (étape 3)
//
// Côté interface (MainActor) :
//
//     let session = RecordingSession()
//     try await session.start(configuration: RecordingConfiguration(mode: .call), into: folder)
//     // pendant : session.state, session.elapsed, session.microphoneLevel, session.systemLevel, session.notice
//     let tracks = try await session.stop()   // tracks.mixURL, tracks.microphone?.url, tracks.system?.url
//     // ou bien : await session.cancel()     // jette tout
//
// Au lancement de l'app (seule instance, jamais depuis l'app hôte des tests) :
//
//     await store.recoverInterruptedCaptures()   // LibraryStore
//
// finalise les enregistrements interrompus par un plantage (CAF présents, `audio.m4a` absent, via
// `RecordingRecovery.recover`), crée leur `recording.json` (audioFileName = `RecordingFiles.mix`) et les ajoute à
// la bibliothèque, sans les transcrire. Ceux qui n'ont pas pu être finalisés sont listés dans
// `store.failedRecoveries` ; une capture sans aucun son est rangée sans bruit.
//
// Choix « seulement cette app » : `AudibleApps.current()` (apps qui jouent du son en ce moment) et
// `AudibleApps.app(bundleID:)` (nom et icône d'une app mémorisée).
// Autorisations : `RecordingPermissions`.
//
// Fichiers dans le dossier de l'enregistrement (`RecordingFiles`) :
// - pendant la capture : `mic.caf`, `system.caf` (CAF mono 24 kHz 16 bits, lisibles même après un plantage)
//   et `capture.json` (configuration, heure hôte du premier tampon de chaque source) ;
// - après l'arrêt : `audio.m4a` (mixage pour la lecture), `tracks/mic.m4a`, `tracks/system.m4a`
//   (AAC mono 24 kHz). Les trois fichiers partagent la même origine des temps : une seconde dans une piste
//   est la même seconde dans l'autre et dans le mixage. Les CAF et `capture.json` sont supprimés ensuite.

/// Mode d'enregistrement (SPEC : « Mode d'enregistrement »).
nonisolated enum RecordingMode: String, Codable, Hashable, Sendable, CaseIterable {
    /// Appel : micro + son du Mac, sur deux pistes séparées.
    case call
    /// Présentiel : micro seul.
    case inPerson
}

/// Quel son du Mac capter en mode Appel.
nonisolated enum SystemAudioSelection: Codable, Hashable, Sendable {
    /// Tout le son du Mac, sauf celui d'Earfox.
    case allApps
    /// Seulement cette app (identifiant de bundle, par exemple `us.zoom.xos`), processus assistants compris
    /// (`com.google.Chrome.helper` pour Chrome…).
    case app(bundleID: String)
}

/// Réglages d'un enregistrement, choisis avant de le démarrer.
nonisolated struct RecordingConfiguration: Codable, Hashable, Sendable {
    var mode: RecordingMode
    /// Ignoré en mode Présentiel.
    var systemAudio: SystemAudioSelection
    /// Annulation d'écho sur le micro (traitement de la voix d'Apple). Désactivée par défaut : elle agit sur le micro
    /// lui-même et le baisse ou le coupe dans les autres apps (Discord, Zoom…). L'écho capté sur haut-parleurs est
    /// alors retiré à la transcription (`EchoFilter`).
    var echoCancellation: Bool

    init(mode: RecordingMode = .call, systemAudio: SystemAudioSelection = .allApps, echoCancellation: Bool = false) {
        self.mode = mode
        self.systemAudio = systemAudio
        self.echoCancellation = echoCancellation
    }

    /// Annulation d'écho réellement appliquée : seulement en Appel. En Présentiel, rien ne sort des haut-parleurs
    /// qu'il faudrait retirer, et le traitement de la voix abîmerait les voix lointaines de la pièce.
    var effectiveEchoCancellation: Bool { mode == .call && echoCancellation }

    /// Pistes enregistrées dans ce mode.
    var tracks: [RecordingTrack] {
        mode == .call ? [.microphone, .system] : [.microphone]
    }
}

/// Une des deux pistes d'un enregistrement.
nonisolated enum RecordingTrack: String, Codable, Hashable, Sendable, CaseIterable {
    case microphone = "mic"
    case system

    /// Fichier de capture brute, écrit au fur et à mesure.
    var captureFileName: String { "\(rawValue).caf" }
    /// Piste encodée, relative au dossier de l'enregistrement.
    var encodedPath: String { "\(RecordingFiles.tracksFolder)/\(rawValue).m4a" }
}

/// Noms des fichiers d'un enregistrement, relatifs à son dossier.
nonisolated enum RecordingFiles {
    /// Mixage des deux pistes, pour la lecture. Même convention que les imports (`audio.<ext>`).
    static let mix = "audio.m4a"
    static let tracksFolder = "tracks"
    /// Métadonnées de la capture en cours (supprimées après l'encodage).
    static let manifest = "capture.json"
    /// Format des pistes brutes et encodées.
    static let sampleRate: Double = 24_000
    /// Débit AAC des fichiers finaux (mono 24 kHz : ~21 Mo par heure et par fichier).
    static let aacBitRate = 48_000
}

/// État d'une session d'enregistrement.
nonisolated enum RecordingState: Equatable, Sendable {
    /// Rien en cours.
    case idle
    /// Démarrage des sources (autorisations, périphériques).
    case preparing
    case recording
    /// Arrêt demandé : vidage des tampons, encodage AAC et mixage.
    case stopping
    case finished(RecordedTracks)
    /// Message clair à afficher. Les fichiers de capture sont gardés si quelque chose a été enregistré :
    /// `RecordingRecovery` pourra les finaliser.
    case failed(String)

    var isActive: Bool {
        switch self {
        case .preparing, .recording, .stopping: true
        case .idle, .finished, .failed: false
        }
    }
}

/// Une piste encodée.
nonisolated struct RecordedTrackInfo: Hashable, Sendable {
    /// `tracks/mic.m4a` ou `tracks/system.m4a`.
    var url: URL
    /// Silence ajouté en tête pour aligner la piste sur l'autre (sa source a démarré plus tard).
    var leadingSilence: TimeInterval
    /// Durée de la piste, silence de tête compris.
    var duration: TimeInterval
    /// Correction de dérive d'horloge appliquée, en millionièmes (0 si aucune). Voir `DriftCorrectionPolicy`.
    var clockDriftPPM: Double
    /// Faux si la piste n'est faite que de zéros : la source n'a livré que du silence numérique (son du Mac
    /// sans autorisation, micro coupé…). Inutile de la transcrire ; à signaler.
    var hasSignal: Bool
}

/// Ce que renvoie l'arrêt d'un enregistrement (ou sa récupération après un plantage).
nonisolated struct RecordedTracks: Hashable, Sendable {
    var folder: URL
    var mode: RecordingMode
    var startedAt: Date
    /// Durée du mixage.
    var duration: TimeInterval
    /// Nil si la source n'a rien livré du tout (micro coupé pendant tout l'enregistrement…).
    var microphone: RecordedTrackInfo?
    /// Nil en Présentiel, ou si le son du Mac n'a rien livré du tout.
    var system: RecordedTrackInfo?
    /// Vrai si l'enregistrement a été finalisé par `RecordingRecovery` après un plantage.
    var recovered: Bool

    /// `audio.m4a` : le mixage, pour la lecture.
    var mixURL: URL { folder.appending(path: RecordingFiles.mix) }

    func info(for track: RecordingTrack) -> RecordedTrackInfo? {
        track == .microphone ? microphone : system
    }
}

/// Erreurs de l'enregistrement, avec des messages clairs pour l'interface.
nonisolated enum RecordingError: LocalizedError, Equatable, Sendable {
    case alreadyRecording
    case notRecording
    /// Le dossier contient déjà un enregistrement.
    case folderNotEmpty
    case microphoneDenied
    case microphoneRestricted
    case noMicrophone
    case microphoneFailed(String)
    /// Le son du Mac n'a pas pu être capté, probablement faute d'autorisation (« Audio du système »). Le système ne
    /// permet pas d'en être sûr : le message reste prudent.
    case systemAudioDenied
    case systemAudioFailed(String)
    case writeFailed(String)
    case encodingFailed(String)
    /// Aucune source n'a livré de son.
    case nothingRecorded

    var errorDescription: String? {
        switch self {
        case .alreadyRecording:
            String(localized: "Un enregistrement est déjà en cours.")
        case .notRecording:
            String(localized: "Aucun enregistrement en cours.")
        case .folderNotEmpty:
            String(localized: "Ce dossier contient déjà un enregistrement.")
        case .microphoneDenied:
            String(localized: "Earfox n'a pas accès au micro. Autorise-le dans Réglages Système › Confidentialité et sécurité › Micro, puis relance l'enregistrement.")
        case .microphoneRestricted:
            String(localized: "L'accès au micro est bloqué sur ce Mac (profil de gestion ou contrôle parental).")
        case .noMicrophone:
            String(localized: "Aucun micro n'est disponible. Branche un micro ou choisis une entrée dans Réglages Système › Son.")
        case .microphoneFailed(let detail):
            String(localized: "Le micro n'a pas pu démarrer : \(detail)")
        case .systemAudioDenied:
            String(localized: "Earfox n'a pas pu capter le son du Mac. L'autorisation manque peut-être : vérifie dans Réglages Système › Confidentialité et sécurité › Enregistrement de l'écran et de l'audio système (rubrique « Audio du système uniquement »), puis relance l'enregistrement.")
        case .systemAudioFailed(let detail):
            String(localized: "Le son du Mac n'a pas pu être capté : \(detail)")
        case .writeFailed(let detail):
            String(localized: "L'enregistrement n'a pas pu être écrit sur le disque : \(detail)")
        case .encodingFailed(let detail):
            String(localized: "L'enregistrement n'a pas pu être finalisé : \(detail). Les fichiers bruts sont gardés et seront repris au prochain lancement.")
        case .nothingRecorded:
            String(localized: "Aucun son n'a été enregistré.")
        }
    }
}
