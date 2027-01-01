import Foundation

// Types de données purs, utilisables depuis n'importe quel thread (nonisolated + Sendable).

/// Un mot horodaté. `kind == .audioEvent` pour les sons non verbaux, par exemple « (rires) ».
/// `kind == .untranscribed` : repère d'un passage parlé que le moteur n'a pas pu transcrire (voir `Kind`).
nonisolated struct TranscriptWord: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable {
        case word
        case audioEvent
        /// Passage où quelqu'un parle mais que le moteur n'a pas pu transcrire, même après plusieurs essais.
        /// Texte vide ; `start`…`end` couvrent tout le passage, pour que rien ne disparaisse en silence.
        /// Ce n'est pas un mot : jamais compté (`wordCount`) ni inclus dans le texte (`text`).
        case untranscribed
    }

    /// Le mot tel que prononcé, ponctuation attachée comprise, sans espace autour.
    var text: String
    var start: TimeInterval
    var end: TimeInterval
    /// Confiance du moteur entre 0 et 1, si connue.
    var confidence: Double?
    var kind: Kind

    init(text: String, start: TimeInterval, end: TimeInterval, confidence: Double? = nil, kind: Kind = .word) {
        self.text = text
        self.start = start
        self.end = end
        self.confidence = confidence
        self.kind = kind
    }

    /// Repère d'un passage non transcrit, de `start` à `end`.
    static func untranscribed(start: TimeInterval, end: TimeInterval) -> TranscriptWord {
        TranscriptWord(text: "", start: start, end: max(start, end), kind: .untranscribed)
    }

    var isUntranscribed: Bool { kind == .untranscribed }
}

/// Un tour de parole : une suite de mots d'un même speaker.
nonisolated struct TranscriptSegment: Codable, Hashable, Identifiable, Sendable {
    var id: UUID
    /// Identifiant normalisé du speaker : "S1", "S2"… (voir `Speaker.id`).
    var speakerID: String
    var words: [TranscriptWord]

    init(id: UUID = UUID(), speakerID: String, words: [TranscriptWord]) {
        self.id = id
        self.speakerID = speakerID
        self.words = words
    }

    var start: TimeInterval { words.first?.start ?? 0 }
    var end: TimeInterval { words.last?.end ?? start }
    /// Texte du segment ; les passages non transcrits n'y figurent pas.
    var text: String { words.filter { !$0.isUntranscribed }.map(\.text).joined(separator: " ") }
}

/// Transcription complète produite par un moteur. La version brute est enregistrée telle quelle et jamais modifiée.
nonisolated struct Transcript: Codable, Hashable, Sendable {
    var formatVersion: Int = 1
    /// Identifiant du moteur qui l'a produite, par exemple "elevenlabs.scribe_v3" ou "local.whisperkit".
    var engineID: String
    /// Nom lisible du moteur et du modèle, par exemple "ElevenLabs Scribe v3".
    var engineName: String
    /// Code langue détecté ou forcé (ISO 639-1 si possible).
    var languageCode: String?
    var createdAt: Date
    var segments: [TranscriptSegment]

    init(engineID: String, engineName: String, languageCode: String?, createdAt: Date = .now, segments: [TranscriptSegment]) {
        self.engineID = engineID
        self.engineName = engineName
        self.languageCode = languageCode
        self.createdAt = createdAt
        self.segments = segments
    }

    /// Speakers dans l'ordre de leur première prise de parole.
    var speakerIDs: [String] {
        var seen = Set<String>()
        return segments.compactMap { seen.insert($0.speakerID).inserted ? $0.speakerID : nil }
    }

    /// Nombre de mots ; les repères de passages non transcrits ne comptent pas.
    var wordCount: Int { segments.reduce(0) { $0 + $1.words.count { !$0.isUntranscribed } } }

    /// Vrai s'il y a quelque chose à garder : un mot, un son, ou au moins un repère de passage non transcrit.
    /// Une transcription faite seulement de repères n'est pas vide (SPEC : jamais d'échec global ni de trou
    /// silencieux) ; elle n'a simplement rien à relire (`wordCount == 0`).
    var hasContent: Bool { segments.contains { !$0.words.isEmpty } }

    /// Passages parlés que le moteur n'a pas pu transcrire, dans l'ordre.
    var untranscribedPassages: [TranscriptWord] {
        segments.flatMap { $0.words.filter(\.isUntranscribed) }.sorted { $0.start < $1.start }
    }
}

/// Un speaker d'un enregistrement. Son nom est facultatif.
nonisolated struct Speaker: Codable, Hashable, Identifiable, Sendable {
    /// "S1", "S2"… correspond à `TranscriptSegment.speakerID`.
    var id: String
    /// Nom donné par l'utilisateur ; nil tant qu'il n'est pas nommé.
    var name: String?
    /// Index dans la palette de couleurs des speakers (`Theme.speakerColor`).
    var colorIndex: Int

    init(id: String, name: String? = nil, colorIndex: Int) {
        self.id = id
        self.name = name
        self.colorIndex = colorIndex
    }

    /// Numéro tiré de l'identifiant ("S3" → 3).
    var number: Int { Int(id.dropFirst()) ?? 0 }
    var defaultLabel: String { String(localized: "Speaker \(number)") }
    var isNamed: Bool { !(name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }
    var displayName: String { isNamed ? name!.trimmingCharacters(in: .whitespacesAndNewlines) : defaultLabel }
    /// Initiale pour l'avatar.
    var initial: String { isNamed ? String(displayName.prefix(1)).uppercased() : String(number) }
}

/// Un enregistrement de la bibliothèque (métadonnées, stockées dans `recording.json`).
nonisolated struct Recording: Codable, Hashable, Identifiable, Sendable {
    enum Status: String, Codable, Sendable {
        /// Importé, pas encore transcrit.
        case ready
        case transcribing
        case transcribed
        case failed
    }

    /// D'où vient l'audio.
    enum Origin: String, Codable, Sendable {
        /// Fichier importé.
        case imported
        /// Appel enregistré : micro + son du Mac, sur deux pistes (`tracks/`).
        case call
        /// Réunion en présentiel enregistrée : micro seul.
        case inPerson
    }

    var id: UUID
    var title: String
    var createdAt: Date
    var duration: TimeInterval?
    /// Origine de l'audio. Nil dans les `recording.json` écrits avant l'enregistrement (étape 3) :
    /// ce sont des imports (voir `resolvedOrigin`).
    var origin: Origin?
    /// Pistes enregistrées qui n'ont reçu que du silence numérique (`RecordedTrackInfo.hasSignal` faux) : jamais
    /// envoyées au moteur. Nil si on ne le sait pas (import, ancien enregistrement, capture retrouvée sans ses
    /// informations).
    var silentTracks: [RecordingTrack]?
    /// Nom du fichier audio dans le dossier de l'enregistrement.
    var audioFileName: String
    /// Nom du fichier d'origine à l'import.
    var sourceFileName: String?
    var status: Status
    /// Message de la dernière erreur, si `status == .failed`.
    var lastError: String?
    /// Moteur utilisé pour la transcription brute actuelle.
    var engineID: String?
    var engineName: String?
    var languageCode: String?
    var speakers: [Speaker]
    /// Contexte facultatif donné par l'utilisateur (sujet, noms…), envoyé au LLM de relecture seulement : aucun
    /// moteur de transcription n'a de champ pour ça (ce sont les termes du glossaire qui partent au moteur).
    var context: String?
    /// Écho résiduel retiré du micro à la fusion d'un appel, pour la transcription brute actuelle. Nil si rien
    /// n'a été retiré, pour un import ou une réunion, et dans les `recording.json` écrits avant ce champ.
    var echoRemoval: EchoRemoval?

    init(
        id: UUID = UUID(),
        title: String,
        createdAt: Date = .now,
        duration: TimeInterval? = nil,
        origin: Origin? = nil,
        audioFileName: String,
        sourceFileName: String? = nil,
        status: Status = .ready,
        speakers: [Speaker] = []
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.duration = duration
        self.origin = origin
        self.audioFileName = audioFileName
        self.sourceFileName = sourceFileName
        self.status = status
        self.speakers = speakers
    }

    /// Origine, les anciens enregistrements (sans le champ) comptant comme des imports.
    var resolvedOrigin: Origin { origin ?? .imported }

    func speaker(_ id: String) -> Speaker? { speakers.first { $0.id == id } }
}

/// Écho résiduel retiré du micro à la fusion d'un appel (`EchoFilter`), noté dans `recording.json` pour que
/// rien ne disparaisse sans trace. Les mots retirés restent dans `tracks/mic.transcript.json`, tels que le moteur
/// les a rendus.
nonisolated struct EchoRemoval: Codable, Hashable, Sendable {
    /// Mots du micro retirés.
    var count: Int
    /// Passages retirés, en secondes depuis le début de l'enregistrement, du plus ancien au plus récent.
    var ranges: [ClosedRange<TimeInterval>]

    init(count: Int, ranges: [ClosedRange<TimeInterval>]) {
        self.count = count
        self.ranges = ranges
    }
}
