import Foundation
import Testing
@testable import Earfox

/// Le texte de départ est le texte relu ; un changement de décision rend les tours concernés « à mettre à jour ».
@Suite("Mise en forme : relecture et péremption")
struct FormattingReviewTests {
    typealias F = FormattingFixtures

    // Mots du premier tour : 0 Salut, 1 Camil, 2 tu, 3 as, 4 vu, 5 élevant, 6 l'ab, 7 hier.
    nonisolated static let transcript = F.transcript([
        ("S1", "Salut Camil, tu as vu élevant l'ab hier."),
        ("S2", "Oui, leur outil Scribe est bien."),
    ])

    nonisolated static func review(suggestion: ReviewItem.Decision = .pending, edit: String? = nil) -> Review {
        let segment = transcript.segments[0].id
        var items = [
            ReviewItem(level: .correction, segmentID: segment, wordRange: 1..<2, original: "Camil,", replacement: "Camille,", reason: ""),
            ReviewItem(level: .suggestion, segmentID: segment, wordRange: 5..<7, original: "élevant l'ab", replacement: "ElevenLabs", reason: "", decision: suggestion),
        ]
        if let edit {
            items.append(ReviewItem(level: .suggestion, segmentID: segment, wordRange: 7..<8, original: "hier.", replacement: "hier.", reason: "", decision: .edited, userText: edit))
        }
        return Review(modelID: "test", modelName: "Test", transcriptCreatedAt: transcript.createdAt, items: items)
    }

    @Test("Texte relu : propositions en vigueur appliquées, les autres non")
    func reviewApplied() {
        let review = Self.review()
        let words = ReviewedText.words(of: Self.transcript.segments[0], review: review)
        // Correction sûre en attente : appliquée. Suggestion en attente : non.
        #expect(words.map(\.text) == ["Salut", "Camille,", "tu", "as", "vu", "élevant", "l'ab", "hier."])
        #expect(words[1].reviewItemID == review.items[0].id)
        #expect(words[1].sourceIndices == [1])
        #expect(words[5].reviewItemID == nil)

        let formatted = FormattingEngine.rulesOnly(transcript: Self.transcript, review: review, options: FormattingOptions())
        #expect(F.cleanText(formatted.turns[0]) == "Salut Camille, tu as vu élevant l'ab hier.")
    }

    @Test("Proposition acceptée de deux mots en un : plage et durée reprises")
    func mergedWordsTiming() {
        let segment = Self.transcript.segments[0]
        let review = Self.review(suggestion: .accepted)
        let words = ReviewedText.words(of: segment, review: review)
        #expect(words.map(\.text) == ["Salut", "Camille,", "tu", "as", "vu", "ElevenLabs", "hier."])
        let merged = words[5]
        #expect(merged.sourceIndices == [5, 6])
        #expect(merged.start == segment.words[5].start)
        #expect(merged.end == segment.words[6].end)
        #expect(merged.reviewItemID == review.items[1].id)
    }

    @Test("Mot réécrit en plusieurs : durée répartie au prorata, sans trou")
    func splitWordTiming() {
        let segment = Self.transcript.segments[0]
        let words = ReviewedText.words(of: segment, review: Self.review(edit: "hier soir."))
        let tail = Array(words.suffix(2))
        #expect(tail.map(\.text) == ["hier", "soir."])
        #expect(tail.allSatisfy { $0.sourceIndices == [7] })
        let original = segment.words[7]
        #expect(tail[0].start == original.start)
        #expect(tail[1].end == original.end)
        #expect(tail[0].end == tail[1].start)
        // « hier » (4 lettres) a 4/9 de la durée, « soir. » (5) les 5/9.
        #expect(abs((tail[0].end - tail[0].start) - (original.end - original.start) * 4 / 9) < 1e-9)
    }

    @Test("Relecture d'une autre version de la transcription : ignorée")
    func otherVersionIgnored() {
        var review = Self.review(suggestion: .accepted)
        review.transcriptCreatedAt = Self.transcript.createdAt.addingTimeInterval(3600)
        let formatted = FormattingEngine.rulesOnly(transcript: Self.transcript, review: review, options: FormattingOptions())
        #expect(F.cleanText(formatted.turns[0]) == "Salut Camil, tu as vu élevant l'ab hier.")
    }

    @Test("Décision changée : le tour retombe sur les règles fixes (forme du LLM sur les mots inchangés), « à mettre à jour » ; les autres restent")
    func staleAfterDecisionChange() async throws {
        let client = FormattingFakeLLM { turn in turn.text.uppercased() }
        var engine = FormattingEngine(client: client)
        engine.retryDelay = .zero
        let formatted = try await engine.format(transcript: Self.transcript, review: Self.review(), createdAt: F.createdAt)
        #expect(F.cleanText(formatted.turns[0]) == "SALUT CAMILLE, TU AS VU ÉLEVANT L'AB HIER.")

        // Même relecture : rien à mettre à jour.
        // (Relecture refaite à l'identique : mêmes textes, nouveaux identifiants de propositions, recopiés.)
        let rerun = Self.review()
        let same = try #require(formatted.reconciled(with: Self.transcript, review: rerun))
        #expect(same.turns.map(\.status) == [.punctuated, .punctuated])
        #expect(same.turns.map { $0.tokens.map(\.text) } == formatted.turns.map { $0.tokens.map(\.text) })
        #expect(same.turns[0].tokens[1].reviewItemID == rerun.items[0].id)
        #expect(!same.needsUpdate)
        #expect(same.reviewFingerprint == ReviewedText.fingerprint(of: Self.transcript, review: Self.review()))

        // La suggestion est acceptée : le premier tour est à mettre à jour, le second garde la ponctuation du LLM.
        let accepted = Self.review(suggestion: .accepted)
        let stale = try #require(formatted.reconciled(with: Self.transcript, review: accepted))
        #expect(stale.turns.map(\.status) == [.outdated, .punctuated])
        #expect(stale.outdatedTurnCount == 1)
        #expect(stale.needsUpdate)
        // Les mots bruts inchangés gardent la forme du LLM (ici tout en majuscules) ; les mots relus (« Camille »,
        // correction déjà là, et le mot changé) gardent le texte de la relecture, avec la ponctuation du LLM.
        #expect(F.cleanText(stale.turns[0]) == "SALUT Camille, TU AS VU ElevenLabs HIER.")
        #expect(F.cleanText(stale.turns[1]) == "OUI, LEUR OUTIL SCRIBE EST BIEN.")
        #expect(stale.reviewFingerprint != ReviewedText.fingerprint(of: Self.transcript, review: accepted))

        // Retour en arrière : le tour retrouve sa mise en forme.
        let reverted = try #require(formatted.reconciled(with: Self.transcript, review: Self.review(suggestion: .pending)))
        #expect(reverted.turns.map(\.status) == [.punctuated, .punctuated])

        // Autre version de la transcription : plus rien ne vaut.
        var retranscribed = Self.transcript
        retranscribed.createdAt = retranscribed.createdAt.addingTimeInterval(60)
        #expect(formatted.reconciled(with: retranscribed, review: nil) == nil)
    }

    @Test("Texte brut relu et texte propre pour l'export")
    func exportTexts() async throws {
        let transcript = F.transcript([
            ("S1", "Euh | bonjour je pense euh | que c'est prêt"),
            ("S2", "mmh"),
        ])
        let speakers = [Speaker(id: "S1", name: "Julie", colorIndex: 0), Speaker(id: "S2", colorIndex: 1)]
        #expect(FormattingRenderer.reviewedText(transcript: transcript, review: nil, speakers: speakers)
            == "Julie\nEuh bonjour je pense euh que c'est prêt\n\n\(speakers[1].displayName)\nmmh")

        let client = FormattingFakeLLM { turn in
            turn.number == 1 ? "Bonjour.\n¶\nJe pense… que c'est prêt." : turn.text
        }
        var engine = FormattingEngine(client: client)
        engine.retryDelay = .zero
        let formatted = try await engine.format(transcript: transcript, review: nil)
        #expect(FormattingRenderer.cleanText(formatted, transcript: transcript, speakers: speakers)
            == "Julie\nBonjour.\n\nJe pense… que c'est prêt.\n\n\(speakers[1].displayName)\nmmh")
    }
}
