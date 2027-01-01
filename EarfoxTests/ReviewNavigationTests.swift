import Foundation
import Testing
@testable import Earfox

/// Logique de l'interface de la relecture : liens des propositions, proposition suivante, marques, passage à réécouter.
@MainActor
struct ReviewNavigationTests {
    private static func segment(_ text: String) -> TranscriptSegment {
        let words = text.split(separator: " ").enumerated().map { index, word in
            TranscriptWord(text: String(word), start: Double(index), end: Double(index) + 0.8)
        }
        return TranscriptSegment(speakerID: "S1", words: words)
    }

    private static func item(_ level: ReviewItem.Level, in segment: TranscriptSegment, _ range: Range<Int>,
                             decision: ReviewItem.Decision = .pending) -> ReviewItem {
        ReviewItem(level: level, segmentID: segment.id, wordRange: range,
                   original: "x", replacement: "y", reason: "", decision: decision)
    }

    @Test func linkRoundTrip() {
        let id = UUID()
        #expect(ReviewLink.itemID(from: ReviewLink.url(for: id)) == id)
        #expect(ReviewLink.itemID(from: URL(string: "https://example.com/\(id.uuidString)")!) == nil)
        #expect(ReviewLink.itemID(from: URL(string: "earfox-review://pas-un-uuid")!) == nil)
    }

    @Test func nextAttentionItemFollowsTextOrderAndWraps() {
        let first = Self.segment("un deux trois quatre")
        let second = Self.segment("cinq six sept")
        let transcript = Transcript(engineID: "t", engineName: "t", languageCode: "fr", segments: [first, second])
        // Volontairement dans le désordre ; une correction et une proposition déjà tranchée ne comptent pas.
        let late = Self.item(.question, in: second, 1..<2)
        let correction = Self.item(.correction, in: first, 0..<1)
        let early = Self.item(.suggestion, in: first, 2..<3)
        let done = Self.item(.suggestion, in: first, 3..<4, decision: .rejected)
        let review = Review(modelID: "m", modelName: "M", transcriptCreatedAt: transcript.createdAt,
                            items: [late, done, correction, early])

        #expect(ReviewNavigation.nextAttentionItem(after: nil, in: review, transcript: transcript)?.id == early.id)
        #expect(ReviewNavigation.nextAttentionItem(after: correction.id, in: review, transcript: transcript)?.id == early.id)
        #expect(ReviewNavigation.nextAttentionItem(after: early.id, in: review, transcript: transcript)?.id == late.id)
        // Depuis la dernière : retour au début.
        #expect(ReviewNavigation.nextAttentionItem(after: late.id, in: review, transcript: transcript)?.id == early.id)
        // Depuis une proposition tranchée : la suivante dans le texte.
        #expect(ReviewNavigation.nextAttentionItem(after: done.id, in: review, transcript: transcript)?.id == late.id)

        var settled = review
        settled.items = settled.items.map { var item = $0; item.decision = .accepted; return item }
        #expect(ReviewNavigation.nextAttentionItem(after: nil, in: settled, transcript: transcript) == nil)
    }

    @Test func marksFollowLevelAndDecision() {
        let segment = Self.segment("a b c")
        #expect(ReviewMark(Self.item(.correction, in: segment, 0..<1)) == .applied)
        #expect(ReviewMark(Self.item(.correction, in: segment, 0..<1, decision: .rejected)) == .dismissed)
        #expect(ReviewMark(Self.item(.suggestion, in: segment, 0..<1)) == .suggested)
        #expect(ReviewMark(Self.item(.suggestion, in: segment, 0..<1, decision: .accepted)) == .applied)
        #expect(ReviewMark(Self.item(.suggestion, in: segment, 0..<1, decision: .rejected)) == .dismissed)
        #expect(ReviewMark(Self.item(.question, in: segment, 0..<1)) == .question)
        #expect(ReviewMark(Self.item(.question, in: segment, 0..<1, decision: .rejected)) == .dismissed)
        var edited = Self.item(.question, in: segment, 0..<1, decision: .edited)
        edited.userText = "z"
        #expect(ReviewMark(edited) == .applied)
    }

    @Test func passageHasHalfSecondMargins() {
        let segment = Self.segment("a b c d")
        let passage = ReviewNavigation.passage(of: Self.item(.question, in: segment, 1..<3), in: segment.words)
        #expect(abs((passage?.lowerBound ?? 0) - 0.5) < 1e-9)
        #expect(abs((passage?.upperBound ?? 0) - 3.3) < 1e-9)
        // Au tout début : pas de temps négatif.
        #expect(ReviewNavigation.passage(of: Self.item(.question, in: segment, 0..<1), in: segment.words)?.lowerBound == 0)
        // Mots hors limites : rien à réécouter.
        #expect(ReviewNavigation.passage(of: Self.item(.question, in: segment, 3..<9), in: segment.words) == nil)
    }

    @Test func contextComparisonIgnoresBlankAndEdges() {
        #expect(ReviewNavigation.normalizedContext(nil) == nil)
        #expect(ReviewNavigation.normalizedContext("  \n ") == nil)
        #expect(ReviewNavigation.normalizedContext(" Démo d'Earfox ") == "Démo d'Earfox")
    }
}
