import Foundation
import Testing
@testable import Earfox

// Outils des tests de l'export : transcription d'exemple, lecteur de sous-titres, générateur reproductible.
// Indépendants de ceux de la relecture et de la mise en forme, pour ne pas dépendre de leurs évolutions.

nonisolated enum ExportFixtures {
    /// 11 décembre 2026, 14 h 30 à Paris (13:30 UTC) ; transcrit à 13:45, relu à 13:50 (UTC).
    static let recordingCreatedAt = Date(timeIntervalSince1970: 1_796_995_800)
    static let transcriptCreatedAt = Date(timeIntervalSince1970: 1_796_996_700)
    static let reviewCreatedAt = Date(timeIntervalSince1970: 1_796_997_000)

    static let recordingID = UUID(uuidString: "00000000-0000-0000-0000-0000000000AA")!
    static let turnA = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
    static let turnB = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!
    static let turnC = UUID(uuidString: "00000000-0000-0000-0000-00000000000C")!
    static let correctionID = UUID(uuidString: "00000000-0000-0000-0000-0000000000C1")!
    static let suggestionID = UUID(uuidString: "00000000-0000-0000-0000-0000000000C2")!

    /// Options fixes : français, heure de Paris.
    static func options(timestamps: Bool = true, speakerNames: Bool = true) -> ExportOptions {
        ExportOptions(
            includeTimestamps: timestamps,
            speakerNamesInSubtitles: speakerNames,
            locale: Locale(identifier: "fr_FR"),
            timeZone: TimeZone(identifier: "Europe/Paris")!
        )
    }

    static func word(_ text: String, _ start: TimeInterval, _ end: TimeInterval, kind: TranscriptWord.Kind = .word, confidence: Double? = nil) -> TranscriptWord {
        TranscriptWord(text: text, start: start, end: end, confidence: confidence, kind: kind)
    }

    /// Trois tours : Julie (S1), un speaker sans nom (S2) avec un « euh », un son et un nom mal entendu, puis Julie
    /// avec un passage non transcrit et une hésitation suivie d'une pause.
    static var transcript: Transcript {
        Transcript(
            engineID: "elevenlabs.scribe_v3",
            engineName: "ElevenLabs Scribe v3",
            languageCode: "fr",
            createdAt: transcriptCreatedAt,
            segments: [
                TranscriptSegment(id: turnA, speakerID: "S1", words: [
                    word("Bonjour", 0.0, 0.4, confidence: 0.98),
                    word("à", 0.5, 0.6),
                    word("tous,", 0.7, 1.0),
                    word("on", 1.2, 1.3),
                    word("commence.", 1.4, 1.9),
                ]),
                TranscriptSegment(id: turnB, speakerID: "S2", words: [
                    word("Euh,", 2.5, 2.8),
                    word("oui.", 2.9, 3.2),
                    word("(rires)", 3.3, 4.0, kind: .audioEvent),
                    word("On", 4.2, 4.3),
                    word("a", 4.4, 4.5),
                    word("signé", 4.6, 5.0),
                    word("avec", 5.1, 5.4),
                    word("élevant", 5.5, 5.9),
                    word("labs", 6.0, 6.3),
                    word("hier.", 6.4, 6.8),
                ]),
                TranscriptSegment(id: turnC, speakerID: "S1", words: [
                    .untranscribed(start: 7.5, end: 9.0),
                    word("D'accord,", 9.2, 9.6),
                    word("euh", 9.7, 9.9),
                    word("parfait.", 11.0, 11.5),
                ]),
            ]
        )
    }

    static var recording: Recording {
        var recording = Recording(
            id: recordingID,
            title: "Point produit avec Julie",
            createdAt: recordingCreatedAt,
            duration: 12.4,
            origin: .call,
            audioFileName: "audio.m4a",
            status: .transcribed,
            speakers: [Speaker(id: "S1", name: "Julie", colorIndex: 0), Speaker(id: "S2", colorIndex: 1)]
        )
        recording.engineID = "elevenlabs.scribe_v3"
        recording.engineName = "ElevenLabs Scribe v3"
        recording.languageCode = "fr"
        return recording
    }

    /// Une correction sûre en vigueur (« élevant labs » → « ElevenLabs ») et une suggestion en attente.
    static var review: Review {
        Review(
            modelID: "anthropic/claude-opus-5-5",
            modelName: "Claude Opus 5.5",
            createdAt: reviewCreatedAt,
            transcriptCreatedAt: transcriptCreatedAt,
            items: [
                ReviewItem(
                    id: correctionID, level: .correction, segmentID: turnB, wordRange: 7..<9,
                    original: "élevant labs", replacement: "ElevenLabs", reason: "Nom d'entreprise.", glossaryTerm: "ElevenLabs"
                ),
                ReviewItem(
                    id: suggestionID, level: .suggestion, segmentID: turnB, wordRange: 9..<10,
                    original: "hier.", replacement: "avant-hier.", reason: "La date de signature est avant-hier."
                ),
            ]
        )
    }

    /// Mise en forme comme le LLM l'aurait laissée : règles fixes, plus un paragraphe avant « On ».
    static var formatted: FormattedTranscript {
        var formatted = FormattingEngine.rulesOnly(
            transcript: transcript, review: review, options: FormattingOptions(), createdAt: reviewCreatedAt
        )
        formatted.modelID = "anthropic/claude-opus-5-5"
        formatted.modelName = "Claude Opus 5.5"
        for index in formatted.turns.indices { formatted.turns[index].status = .punctuated }
        formatted.turns[1].tokens[3].paragraphBreakBefore = true
        return formatted
    }

    static var source: ExportSource {
        ExportSource(recording: recording, transcript: transcript, review: review, formatted: formatted)
    }

    /// Transcription d'un seul speaker par tour, mots de 0,3 s séparés de 0,1 s ; « | » ajoute une seconde de
    /// silence, « […] » un passage non transcrit d'une seconde, un mot entre parenthèses est un son.
    static func transcript(_ turns: [(speaker: String, text: String)], languageCode: String? = "fr") -> Transcript {
        var time: TimeInterval = 0
        let segments = turns.map { turn -> TranscriptSegment in
            var words: [TranscriptWord] = []
            for piece in turn.text.split(separator: " ") {
                let text = String(piece)
                switch text {
                case "|":
                    time += 1
                case "[…]":
                    words.append(.untranscribed(start: time, end: time + 1))
                    time += 1.1
                default:
                    let kind: TranscriptWord.Kind = text.hasPrefix("(") && text.hasSuffix(")") ? .audioEvent : .word
                    words.append(TranscriptWord(text: text, start: time, end: time + 0.3, kind: kind))
                    time += 0.4
                }
            }
            time += 1
            return TranscriptSegment(speakerID: turn.speaker, words: words)
        }
        return Transcript(engineID: "test", engineName: "Test", languageCode: languageCode, createdAt: transcriptCreatedAt, segments: segments)
    }

    static func makeRecording(title: String = "Essai", speakers: [Speaker] = []) -> Recording {
        Recording(id: recordingID, title: title, createdAt: recordingCreatedAt, audioFileName: "audio.m4a", status: .transcribed, speakers: speakers)
    }

    static func export(
        _ format: ExportFormat,
        _ version: ExportVersion = .raw,
        source: ExportSource,
        options: ExportOptions = ExportFixtures.options()
    ) throws -> ExportedFile {
        try TranscriptExporter.export(format, version: version, options: options, source: source)
    }
}

// MARK: - Lecteur de sous-titres

/// Un sous-titre relu depuis un fichier SRT ou VTT. Temps en millisecondes.
nonisolated struct ReadCue: Hashable {
    var start: Int
    var end: Int
    /// Lignes affichées : en VTT, sans la balise `<v …>` et entités décodées.
    var lines: [String]
    /// Nom de la balise `<v …>` (VTT).
    var voice: String?
}

nonisolated enum SubtitleReaderError: Error, CustomStringConvertible {
    case malformed(String)

    var description: String {
        switch self {
        case .malformed(let message): message
        }
    }
}

/// Petit lecteur de SRT et de VTT, indépendant de l'export, pour vérifier que les fichiers se relisent.
nonisolated enum SubtitleReader {
    static func readSRT(_ text: String) throws -> [ReadCue] {
        guard !text.isEmpty else { return [] }
        guard text.hasSuffix("\n"), !text.hasSuffix("\n\n") else { throw SubtitleReaderError.malformed("fin de fichier") }
        var cues: [ReadCue] = []
        for (offset, block) in text.dropLast().components(separatedBy: "\n\n").enumerated() {
            let lines = block.components(separatedBy: "\n")
            guard lines.count >= 3 else { throw SubtitleReaderError.malformed("bloc trop court : \(block)") }
            guard Int(lines[0]) == offset + 1 else { throw SubtitleReaderError.malformed("numéro \(lines[0]) au lieu de \(offset + 1)") }
            let (start, end) = try timing(lines[1], separator: ",")
            cues.append(ReadCue(start: start, end: end, lines: Array(lines[2...])))
        }
        return cues
    }

    static func readVTT(_ text: String) throws -> [ReadCue] {
        guard text.hasSuffix("\n"), !text.hasSuffix("\n\n") else { throw SubtitleReaderError.malformed("fin de fichier") }
        var blocks = text.dropLast().components(separatedBy: "\n\n")
        guard blocks.removeFirst() == "WEBVTT" else { throw SubtitleReaderError.malformed("en-tête WEBVTT absent") }
        return try blocks.map { block in
            let lines = block.components(separatedBy: "\n")
            guard lines.count >= 2 else { throw SubtitleReaderError.malformed("bloc trop court : \(block)") }
            let (start, end) = try timing(lines[0], separator: ".")
            var text = Array(lines[1...])
            var voice: String?
            if text[0].hasPrefix("<v ") {
                guard let close = text[0].firstIndex(of: ">") else { throw SubtitleReaderError.malformed("balise <v> non fermée") }
                voice = unescape(String(text[0][text[0].index(text[0].startIndex, offsetBy: 3)..<close]))
                text[0] = String(text[0][text[0].index(after: close)...])
            }
            for line in text where line.contains("<") || line.contains(">") || line.contains("-->") {
                throw SubtitleReaderError.malformed("caractère non échappé : \(line)")
            }
            return ReadCue(start: start, end: end, lines: text.map(unescape), voice: voice)
        }
    }

    /// « 00:00:01,500 --> 00:00:03,000 ».
    private static func timing(_ line: String, separator: Character) throws -> (Int, Int) {
        let parts = line.components(separatedBy: " --> ")
        guard parts.count == 2, let start = time(parts[0], separator: separator), let end = time(parts[1], separator: separator) else {
            throw SubtitleReaderError.malformed("ligne de temps illisible : \(line)")
        }
        return (start, end)
    }

    private static func time(_ text: String, separator: Character) -> Int? {
        let main = text.split(separator: separator)
        guard main.count == 2, main[1].count == 3, let milliseconds = Int(main[1]) else { return nil }
        let fields = main[0].split(separator: ":")
        guard fields.count == 3, fields.allSatisfy({ $0.count >= 2 }),
              let hours = Int(fields[0]), let minutes = Int(fields[1]), let seconds = Int(fields[2]),
              minutes < 60, seconds < 60
        else { return nil }
        return ((hours * 60 + minutes) * 60 + seconds) * 1000 + milliseconds
    }

    private static func unescape(_ text: String) -> String {
        text.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    /// Problèmes de sous-titres relus : ordre, chevauchement, durée hors de 1 à 6 s, plus de 2 lignes ou de
    /// 42 caractères, ligne vide. Vide si tout va bien.
    static func problems(_ cues: [ReadCue]) -> [String] {
        var problems: [String] = []
        var previousEnd = 0
        for (index, cue) in cues.enumerated() {
            let name = "sous-titre \(index + 1)"
            if cue.start < previousEnd { problems.append("\(name) : commence avant la fin du précédent") }
            let duration = cue.end - cue.start
            if duration < 1000 || duration > 6000 { problems.append("\(name) : dure \(duration) ms") }
            if cue.lines.isEmpty || cue.lines.count > 2 { problems.append("\(name) : \(cue.lines.count) lignes") }
            for line in cue.lines {
                if line.trimmingCharacters(in: .whitespaces).isEmpty { problems.append("\(name) : ligne vide") }
                if line.count > 42 { problems.append("\(name) : ligne de \(line.count) caractères : \(line)") }
            }
            previousEnd = max(previousEnd, cue.end)
        }
        return problems
    }
}

/// Générateur pseudo-aléatoire reproductible (SplitMix64), propre aux tests de l'export.
nonisolated struct ExportRandom: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
