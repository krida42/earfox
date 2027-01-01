import Foundation
import Testing
@testable import Earfox

/// Couche de relecture : ce qui est affiché, découpage d'un tour, texte relu.
@Suite("Relecture : modèles")
struct ReviewModelsTests {
    private let segment = TranscriptSegment(speakerID: "S1", words: [
        TranscriptWord(text: "Salut", start: 0, end: 0.3),
        TranscriptWord(text: "Camil,", start: 0.3, end: 0.6),
        TranscriptWord(text: "chez", start: 0.6, end: 0.9),
        TranscriptWord(text: "élevant", start: 0.9, end: 1.2),
        TranscriptWord(text: "l'ab.", start: 1.2, end: 1.5),
        .untranscribed(start: 1.5, end: 3),
        TranscriptWord(text: "Fin.", start: 3, end: 3.3),
    ])

    private func item(
        _ range: Range<Int>, _ replacement: String, level: ReviewItem.Level = .correction,
        decision: ReviewItem.Decision = .pending, userText: String? = nil, segmentID: UUID? = nil
    ) -> ReviewItem {
        let original = segment.words[range.clamped(to: 0..<segment.words.count)].map(\.text).joined(separator: " ")
        return ReviewItem(
            level: level, segmentID: segmentID ?? segment.id, wordRange: range,
            original: original, replacement: replacement, reason: "", decision: decision, userText: userText
        )
    }

    private func review(_ items: [ReviewItem]) -> Review {
        Review(modelID: "openai/gpt-test", modelName: "GPT test", transcriptCreatedAt: .now, items: items)
    }

    @Test("En vigueur selon le niveau et la décision")
    func isInEffect() {
        // Correction sûre : appliquée tant qu'elle n'est pas refusée.
        #expect(item(1..<2, "Camille,").isInEffect)
        #expect(item(1..<2, "Camille,", decision: .accepted).isInEffect)
        #expect(!item(1..<2, "Camille,", decision: .rejected).isInEffect)
        // Suggestion et question : seulement acceptées.
        #expect(!item(1..<2, "Camille,", level: .suggestion).isInEffect)
        #expect(item(1..<2, "Camille,", level: .suggestion, decision: .accepted).isInEffect)
        #expect(!item(1..<2, "", level: .question).isInEffect)
        #expect(!item(1..<2, "", level: .question, decision: .accepted).isInEffect)
        // Texte écrit par l'utilisateur.
        #expect(item(1..<2, "", level: .question, decision: .edited, userText: "Camille,").isInEffect)
        #expect(!item(1..<2, "Camille,", decision: .edited, userText: nil).isInEffect)
    }

    @Test("Texte affiché et besoin d'attention")
    func displayAndAttention() {
        #expect(item(1..<2, "Camille,").displayText == "Camille,")
        #expect(item(1..<2, "Camille,", decision: .rejected).displayText == "Camil,")
        #expect(item(1..<2, "Camille,", level: .suggestion).displayText == "Camil,")
        #expect(item(1..<2, "Camille,", decision: .edited, userText: "Kamel,").displayText == "Kamel,")

        #expect(!item(1..<2, "Camille,").needsAttention)
        #expect(item(1..<2, "Camille,", level: .suggestion).needsAttention)
        #expect(item(1..<2, "", level: .question).needsAttention)
        #expect(!item(1..<2, "", level: .question, decision: .rejected).needsAttention)
    }

    @Test("Découpage d'un tour : mots bruts et propositions, dans l'ordre")
    func pieces() {
        let camille = item(1..<2, "Camille,")
        let eleven = item(3..<5, "ElevenLabs.", level: .suggestion)
        let pieces = review([eleven, camille]).pieces(for: segment)
        #expect(pieces == [.word(index: 0), .item(camille), .word(index: 2), .item(eleven), .word(index: 5), .word(index: 6)])
    }

    @Test("Découpage : chevauchement, hors limites, plage vide, passage non transcrit, autre tour ignorés")
    func piecesIgnoresInvalidItems() {
        let first = item(1..<3, "A")
        let overlapping = item(2..<4, "B")
        let outOfBounds = item(6..<9, "C")
        let empty = item(2..<2, "D")
        let untranscribed = item(4..<6, "E")
        let elsewhere = item(0..<1, "F", segmentID: UUID())
        let pieces = review([overlapping, first, outOfBounds, empty, untranscribed, elsewhere]).pieces(for: segment)
        #expect(pieces == [.word(index: 0), .item(first), .word(index: 3), .word(index: 4), .word(index: 5), .word(index: 6)])
    }

    @Test("Texte relu : propositions en vigueur appliquées, passages non transcrits retirés")
    func revisedText() {
        #expect(review([]).revisedText(of: segment) == "Salut Camil, chez élevant l'ab. Fin.")
        let reviewed = review([
            item(1..<2, "Camille,"),
            item(3..<5, "ElevenLabs.", level: .suggestion, decision: .accepted),
        ])
        #expect(reviewed.revisedText(of: segment) == "Salut Camille, chez ElevenLabs. Fin.")
        // Suggestion en attente et correction refusée : l'original reste.
        let untouched = review([
            item(1..<2, "Camille,", decision: .rejected),
            item(3..<5, "ElevenLabs.", level: .suggestion),
        ])
        #expect(untouched.revisedText(of: segment) == "Salut Camil, chez élevant l'ab. Fin.")
        // Texte vide écrit par l'utilisateur : les mots disparaissent.
        let removed = review([item(0..<1, "", level: .question, decision: .edited, userText: "")])
        #expect(removed.revisedText(of: segment) == "Camil, chez élevant l'ab. Fin.")
    }

    @Test("Ordre du texte, compteurs, version de la transcription")
    func orderingAndCounts() {
        let other = TranscriptSegment(speakerID: "S2", words: [TranscriptWord(text: "Oui", start: 4, end: 4.2)])
        let transcript = Transcript(engineID: "test", engineName: "Test", languageCode: "fr", segments: [segment, other])
        let late = item(0..<1, "Ouais", level: .suggestion, segmentID: other.id)
        let middle = item(3..<5, "ElevenLabs.", level: .question)
        let early = item(1..<2, "Camille,")
        let orphan = item(0..<1, "X", level: .suggestion, segmentID: UUID())
        var reviewed = Review(modelID: "m", modelName: "M", transcriptCreatedAt: transcript.createdAt, items: [late, middle, orphan, early])

        #expect(reviewed.ordered(in: transcript).map(\.id) == [early.id, middle.id, late.id])
        #expect(reviewed.attentionItems(in: transcript).map(\.id) == [middle.id, late.id])
        #expect(reviewed.pendingCount == 3)
        #expect(reviewed.appliedCount == 1)
        #expect(reviewed.item(middle.id) == middle)
        #expect(reviewed.matches(transcript))

        reviewed.transcriptCreatedAt = transcript.createdAt.addingTimeInterval(1)
        #expect(!reviewed.matches(transcript))
    }

    @Test("review.json : aller-retour JSON")
    func codable() throws {
        var accepted = item(1..<2, "Camille,", decision: .accepted)
        accepted.glossaryTerm = "Camille"
        accepted.decidedAt = Date(timeIntervalSince1970: 1_800_000_100)
        var question = item(3..<5, "", level: .question)
        question.question = "Qu'est-ce qui a été dit ?"
        question.alternatives = ["ElevenLabs.", "Eleven Labs."]
        let original = Review(
            modelID: "openai/gpt-test", modelName: "GPT test",
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            transcriptCreatedAt: Date(timeIntervalSince1970: 1_799_999_000),
            context: "Réunion", items: [accepted, question]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(Review.self, from: encoder.encode(original))
        #expect(decoded == original)
        #expect(!decoded.isPartial)
    }

    @Test("Relecture partielle : tours non relus gardés ; un review.json d'avant ce champ se lit encore")
    func partialReview() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let partial = Review(
            modelID: "m", modelName: "M",
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            transcriptCreatedAt: Date(timeIntervalSince1970: 1_799_999_000),
            items: [], unreviewedSegmentIDs: [segment.id]
        )
        let decoded = try decoder.decode(Review.self, from: encoder.encode(partial))
        #expect(decoded.unreviewedSegmentIDs == [segment.id])
        #expect(decoded.isPartial)

        let old = #"{"formatVersion":1,"modelID":"m","modelName":"M","createdAt":"2026-12-10T08:00:00Z","transcriptCreatedAt":"2026-12-10T07:00:00Z","items":[]}"#
        let legacy = try decoder.decode(Review.self, from: Data(old.utf8))
        #expect(legacy.unreviewedSegmentIDs == nil)
        #expect(!legacy.isPartial)
    }
}
