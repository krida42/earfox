import Foundation

/// Le format JSON de l'export, version 1 (`earfoxExportVersion`).
///
/// Encodage stable : clés triées, indentation de deux espaces, dates ISO 8601 en UTC à la seconde
/// (« 2026-12-11T13:30:00Z »), temps en secondes depuis le début de l'audio, arrondis à la milliseconde. Un champ
/// facultatif (« ? » ci-dessous) est absent quand il n'a pas de valeur. Une version suivante n'ajoutera que des
/// champs facultatifs ; tout autre changement changera `earfoxExportVersion`.
///
/// ```
/// {
///   "earfoxExportVersion": 1,
///   "version": "raw" | "reviewed" | "clean",      // version du texte exportée (brute, relue, propre)
///   "recording": {
///     "id": UUID, "title": String, "createdAt": date,
///     "duration": secondes?,                     // durée de l'audio (sinon fin du dernier mot)
///     "languageCode": String?,                   // ISO 639-1 si possible
///     "engineID": String, "engineName": String   // moteur de transcription
///   },
///   "speakers": [                                // ordre de première prise de parole
///     { "id": "S1", "name": "Julie", "isNamed": true }   // nom par défaut (« Speaker 2 ») si isNamed est faux
///   ],
///   "turns": [                                   // tours de parole non vides, dans l'ordre
///     {
///       "id": UUID, "speakerID": "S1", "start": secondes, "end": secondes,
///       "text": String,                          // texte de la version exportée ; paragraphes séparés d'une ligne
///                                                // vide ; passages non transcrits écrits « [passage non transcrit
///                                                // 0:03–0:16] »
///       "words": [                               // mots visibles dans cette version (sans les « euh » retirés)
///         {
///           "text": String,                      // vide pour un passage non transcrit
///           "kind": "word" | "audioEvent" | "untranscribed",
///           "start": secondes, "end": secondes,
///           "confidence": 0…1?,                  // mot brut que rien n'a changé, si le moteur la donne
///           "reviewItemID": UUID?,               // proposition de la relecture d'où vient ce mot
///           "startsParagraph": true?             // version propre : un paragraphe commence ici
///         }
///       ]
///     }
///   ],
///   "review": {                                  // absent sans relecture de cette transcription
///     "modelID": String, "modelName": String, "createdAt": date,
///     "partial": Bool,                           // des tours n'ont pas pu être relus
///     "items": [                                 // toutes les propositions, dans l'ordre du texte
///       {
///         "id": UUID, "turnID": UUID,
///         "level": "correction" | "suggestion" | "question",
///         "decision": "pending" | "accepted" | "rejected" | "edited",
///         "inEffect": Bool,                      // le texte relu montre la proposition, pas l'original
///         "original": String, "replacement": String, "userText": String?,
///         "alternatives": [String], "reason": String, "question": String?,
///         "start": secondes?, "end": secondes?,  // plage des mots d'origine
///         "decidedAt": date?
///       }
///     ]
///   }
/// }
/// ```
nonisolated struct EarfoxExportDocument: Codable, Hashable, Sendable {
    static let currentVersion = 1

    var earfoxExportVersion: Int
    var version: ExportVersion
    var recording: RecordingInfo
    var speakers: [SpeakerInfo]
    var turns: [TurnInfo]
    var review: ReviewInfo?

    struct RecordingInfo: Codable, Hashable, Sendable {
        var id: UUID
        var title: String
        var createdAt: Date
        var duration: Double?
        var languageCode: String?
        var engineID: String
        var engineName: String
    }

    struct SpeakerInfo: Codable, Hashable, Sendable {
        var id: String
        var name: String
        var isNamed: Bool
    }

    struct TurnInfo: Codable, Hashable, Sendable {
        var id: UUID
        var speakerID: String
        var start: Double
        var end: Double
        var text: String
        var words: [WordInfo]
    }

    struct WordInfo: Codable, Hashable, Sendable {
        var text: String
        var kind: TranscriptWord.Kind
        var start: Double
        var end: Double
        var confidence: Double?
        var reviewItemID: UUID?
        var startsParagraph: Bool?
    }

    struct ReviewInfo: Codable, Hashable, Sendable {
        var modelID: String
        var modelName: String
        var createdAt: Date
        var partial: Bool
        var items: [ReviewItemInfo]
    }

    struct ReviewItemInfo: Codable, Hashable, Sendable {
        var id: UUID
        var turnID: UUID
        var level: ReviewItem.Level
        var decision: ReviewItem.Decision
        var inEffect: Bool
        var original: String
        var replacement: String
        var userText: String?
        var alternatives: [String]
        var reason: String
        var question: String?
        var start: Double?
        var end: Double?
        var decidedAt: Date?
    }
}

/// Construction et encodage du JSON.
nonisolated enum ExportJSON {
    static func encode(_ content: TranscriptExporter.Content, source: ExportSource) throws -> String {
        let data = try encoder.encode(document(content, source: source))
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func document(_ content: TranscriptExporter.Content, source: ExportSource) -> EarfoxExportDocument {
        let transcript = source.transcript
        let recording = source.recording
        let duration = TranscriptExporter.duration(of: source)

        let speakers = transcript.speakerIDs.map { id in
            EarfoxExportDocument.SpeakerInfo(
                id: id,
                name: TranscriptExporter.speakerName(id, in: recording),
                isNamed: recording.speaker(id)?.isNamed ?? false
            )
        }

        let turns = content.turns.map { turn in
            EarfoxExportDocument.TurnInfo(
                id: turn.segmentID,
                speakerID: turn.speakerID,
                start: seconds(turn.start),
                end: seconds(turn.end),
                text: turn.paragraphs.joined(separator: "\n\n"),
                words: turn.words.map { word in
                    EarfoxExportDocument.WordInfo(
                        text: word.text,
                        kind: word.kind,
                        start: seconds(word.start),
                        end: seconds(word.end),
                        confidence: word.confidence.flatMap { $0.isFinite ? $0 : nil },
                        reviewItemID: word.reviewItemID,
                        startsParagraph: word.startsParagraph ? true : nil
                    )
                }
            )
        }

        let review = content.review.map { review in
            let segments = Dictionary(transcript.segments.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return EarfoxExportDocument.ReviewInfo(
                modelID: review.modelID,
                modelName: review.modelName,
                createdAt: review.createdAt,
                partial: review.isPartial,
                items: review.ordered(in: transcript).map { item in
                    let range = segments[item.segmentID].flatMap { timeRange(of: item, in: $0) }
                    return EarfoxExportDocument.ReviewItemInfo(
                        id: item.id,
                        turnID: item.segmentID,
                        level: item.level,
                        decision: item.decision,
                        inEffect: item.isInEffect,
                        original: item.original,
                        replacement: item.replacement,
                        userText: item.userText,
                        alternatives: item.alternatives,
                        reason: item.reason,
                        question: item.question,
                        start: range.map { seconds($0.start) },
                        end: range.map { seconds($0.end) },
                        decidedAt: item.decidedAt
                    )
                }
            )
        }

        return EarfoxExportDocument(
            earfoxExportVersion: EarfoxExportDocument.currentVersion,
            version: content.version,
            recording: EarfoxExportDocument.RecordingInfo(
                id: recording.id,
                title: recording.title,
                createdAt: recording.createdAt,
                duration: duration.map(seconds),
                languageCode: transcript.languageCode,
                engineID: transcript.engineID,
                engineName: transcript.engineName
            ),
            speakers: speakers,
            turns: turns,
            review: review
        )
    }

    /// Plage des mots d'origine d'une proposition, nil si elle sort du tour.
    private static func timeRange(of item: ReviewItem, in segment: TranscriptSegment) -> (start: TimeInterval, end: TimeInterval)? {
        let range = item.wordRange
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= segment.words.count else { return nil }
        let start = segment.words[range.lowerBound].start
        return (start, max(start, segment.words[range.upperBound - 1].end))
    }

    /// Secondes arrondies à la milliseconde (un temps infini vaut 0).
    static func seconds(_ value: TimeInterval) -> Double {
        let finite = TranscriptExporter.finite(value)
        return (finite * 1000).rounded() / 1000
    }
}
