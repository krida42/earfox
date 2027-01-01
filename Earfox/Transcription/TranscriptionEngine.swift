import Foundation

/// Options choisies avant de lancer une transcription.
nonisolated struct TranscriptionOptions: Hashable, Sendable {
    /// Code ISO 639-1 ("fr", "en"…) ; nil = détection automatique.
    var languageCode: String?
    /// Nombre de speakers attendu ; nil = automatique.
    var expectedSpeakers: Int?
    /// Noms propres et mots rares à privilégier (glossaire, contexte).
    var keyterms: [String] = []

    init(languageCode: String? = nil, expectedSpeakers: Int? = nil, keyterms: [String] = []) {
        self.languageCode = languageCode
        self.expectedSpeakers = expectedSpeakers
        self.keyterms = keyterms
    }
}

/// Avancement d'une transcription, affiché dans l'interface.
nonisolated struct TranscriptionProgress: Equatable, Sendable {
    /// Dans l'ordre où elles se succèdent (voir `rank`). En local, les speakers sont identifiés d'abord
    /// (la diarisation dit où l'on parle), puis Whisper est chargé et transcrit ; en ligne, envoi puis transcription.
    enum Phase: Int, Equatable, Sendable {
        /// Une autre transcription locale occupe les modèles : celle-ci attend son tour.
        case waiting
        case preparing
        case uploading
        case identifyingSpeakers
        case loadingModels
        case transcribing
        case finishing

        var rank: Int { rawValue }
    }

    var phase: Phase
    /// 0…1 quand l'avancement est connu, nil sinon (barre indéterminée).
    var fraction: Double?

    init(_ phase: Phase, fraction: Double? = nil) {
        self.phase = phase
        self.fraction = fraction
    }

    /// Vrai si cette mise à jour peut remplacer `current` sans faire reculer l'affichage :
    /// jamais de retour à une phase précédente, et dans une même phase jamais de fraction plus petite.
    /// Une phase peut passer d'une fraction à l'indéterminé (nil), pas l'inverse : une fraction en retard
    /// qui arrive après le passage à l'indéterminé est ignorée.
    func canReplace(_ current: TranscriptionProgress?) -> Bool {
        guard let current else { return true }
        if phase.rank != current.phase.rank { return phase.rank > current.phase.rank }
        guard let previous = current.fraction else { return fraction == nil }
        guard let fraction else { return true }
        return fraction >= previous
    }

    var label: String {
        switch phase {
        case .waiting: String(localized: "En attente d'une autre transcription locale…")
        case .preparing: String(localized: "Préparation de l'audio…")
        case .loadingModels: String(localized: "Chargement des modèles…")
        case .uploading: String(localized: "Envoi de l'audio…")
        case .transcribing: String(localized: "Transcription…")
        case .identifyingSpeakers: String(localized: "Identification des speakers…")
        case .finishing: String(localized: "Finalisation…")
        }
    }
}

/// Un moteur de transcription + diarisation, local ou en ligne.
/// Les implémentations tournent hors du thread principal.
nonisolated protocol TranscriptionEngine: Sendable {
    /// Identifiant stable, par exemple "elevenlabs.scribe" ou "local.whisperkit".
    var id: String { get }
    /// Nom lisible, par exemple "ElevenLabs Scribe v3".
    var displayName: String { get }

    /// Transcrit le fichier et renvoie une transcription avec speakers.
    /// Doit respecter l'annulation de la tâche (`Task.checkCancellation()`).
    func transcribe(
        audioURL: URL,
        options: TranscriptionOptions,
        progress: @escaping @Sendable (TranscriptionProgress) -> Void
    ) async throws -> Transcript
}

nonisolated enum TranscriptionError: LocalizedError {
    case missingAPIKey(APIProvider)
    case modelNotInstalled(String)
    case unknownEngine(String)
    case audioUnreadable(String)
    case http(status: Int, message: String)
    case invalidResponse(String)
    case emptyTranscript
    /// Échec du moteur local alors que les modèles sont bien installés (mémoire, compilation CoreML…).
    case localEngineFailed(String)
    /// « Reprendre » alors que la transcription retrouvée n'est plus là.
    case nothingToResume

    var errorDescription: String? {
        switch self {
        case .missingAPIKey(let provider):
            String(localized: "Ajoute ta clé \(provider.displayName) dans les Réglages pour utiliser ce moteur.")
        case .modelNotInstalled(let name):
            String(localized: "Le modèle \(name) n'est pas téléchargé. Ouvre Réglages › Modèles.")
        case .unknownEngine(let id):
            String(localized: "Moteur inconnu : \(id).")
        case .audioUnreadable(let detail):
            String(localized: "Impossible de lire l'audio : \(detail)")
        case .http(let status, let message):
            String(localized: "Le service a répondu \(status) : \(message)")
        case .invalidResponse(let detail):
            String(localized: "Réponse inattendue du service : \(detail)")
        case .emptyTranscript:
            String(localized: "Aucune parole détectée dans cet audio : il semble silencieux, ou ne contenir que du bruit ou de la musique.")
        case .localEngineFailed(let detail):
            String(localized: "La transcription locale a échoué : \(detail)")
        case .nothingToResume:
            String(localized: "La transcription retrouvée n'est plus là. Relance une transcription.")
        }
    }

    /// La même erreur, sans la clé dans ses messages : un service peut la recopier dans sa réponse, et le message
    /// finit dans l'interface et dans `recording.json` (`lastError`).
    func redacting(apiKey: String) -> TranscriptionError {
        switch self {
        case .http(let status, let message): .http(status: status, message: Self.redact(message, apiKey: apiKey))
        case .invalidResponse(let detail): .invalidResponse(Self.redact(detail, apiKey: apiKey))
        default: self
        }
    }

    /// Retire d'un message la clé donnée et tout ce qui ressemble à une clé : « sk-… » (OpenAI, comme
    /// `LLMHTTP.redact`) et « sk_… » (ElevenLabs). Avec une clé vide, seulement les formes reconnaissables.
    static func redact(_ message: String, apiKey: String) -> String {
        LLMHTTP.redact(message, apiKey: apiKey)
            .replacing(/sk_[A-Za-z0-9]{3,}/, with: "sk_•••")
    }
}
