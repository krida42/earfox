import Foundation
import Testing
@testable import Earfox

/// Tours « à mettre à jour » (`.outdated`) après une décision de relecture : ils gardent la ponctuation et la casse
/// du LLM sur les mots inchangés, celles du moteur ailleurs, sans perdre ni inventer de mot. Partout où le texte
/// propre est montré : rendu, vue Propre, export texte, Markdown, SRT, JSON.
@Suite("Mise en forme : tours à mettre à jour")
nonisolated struct FormattingOutdatedTests {
    typealias F = FormattingFixtures

    /// Le tour de Julie de la capture « 26-export » : moteur sans ponctuation, « Marc Hello » à trancher.
    static let unpunctuated = F.transcript([
        ("S1", "salut Julie"),
        ("S2", "avec plaisir euh Marc Hello m'a dit que la transcription marchait déjà en local c'est ça"),
    ])

    /// Le même, ponctué par le moteur à la façon de Scribe (« ! » et « ? » donnés comme des mots à part).
    static let detached = F.transcript([
        ("S1", "salut Julie"),
        ("S2", "Avec plaisir ! euh Marc Hello m'a dit que la transcription marchait déjà en local , c'est ça ?"),
    ])

    /// Ponctuation du faux LLM, pour chaque texte de tour reçu (mêmes mots).
    static let punctuated = [
        "Salut Julie !",
        "Avec plaisir ! Marc Hello m'a dit que la transcription marchait déjà en local, c'est ça ?",
    ]

    static func llm() -> FormattingFakeLLM {
        FormattingFakeLLM(transforming: { turn in
            punctuated.first { FormattingText.keys($0) == FormattingText.keys(turn.text) } ?? turn.text
        })
    }

    static func range(of phrase: String, in segment: TranscriptSegment) -> Range<Int> {
        let target = phrase.split(separator: " ").map(String.init)
        let texts = segment.words.map(\.text)
        let start = (0...(texts.count - target.count)).first { Array(texts[$0..<$0 + target.count]) == target }!
        return start..<start + target.count
    }

    /// Une question sur « Marc Hello » (ou une autre plage), décidée ou non.
    static func review(
        _ transcript: Transcript,
        original: String = "Marc Hello",
        replacement: String = "Marc Hélou",
        decision: ReviewItem.Decision = .pending,
        id: UUID = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    ) -> Review {
        let segment = transcript.segments[1]
        let item = ReviewItem(
            id: id, level: .question, segmentID: segment.id, wordRange: range(of: original, in: segment),
            original: original, replacement: replacement, reason: "Nom propre inconnu.", decision: decision
        )
        return Review(modelID: "m", modelName: "M", transcriptCreatedAt: transcript.createdAt, items: [item])
    }

    static func format(_ transcript: Transcript, review: Review) async throws -> FormattedTranscript {
        var engine = FormattingEngine(client: llm())
        engine.retryDelay = .zero
        let formatted = try await engine.format(transcript: transcript, review: review, createdAt: F.createdAt)
        #expect(formatted.turns.map(\.status) == [.punctuated, .punctuated])
        return formatted
    }

    static func exportSource(_ transcript: Transcript, review: Review, formatted: FormattedTranscript) -> ExportSource {
        var recording = Recording(title: "Point produit", audioFileName: "audio.m4a", status: .transcribed)
        recording.speakers = [Speaker(id: "S1", name: "Alex", colorIndex: 0), Speaker(id: "S2", name: "Julie", colorIndex: 1)]
        recording.languageCode = "fr"
        return ExportSource(recording: recording, transcript: transcript, review: review, formatted: formatted)
    }

    /// Le texte attendu, avec les espaces insécables du français.
    static func french(_ text: String) -> String {
        FormattingText.joinedForDisplay(text.split(separator: " ").map(String.init), french: true)
    }

    // MARK: - Reproduction de la capture

    @Test("Question tranchée après la mise en forme : le tour garde la ponctuation du LLM (rendu et vue Propre)")
    func outdatedKeepsLLMPunctuation() async throws {
        let transcript = Self.unpunctuated
        let formatted = try await Self.format(transcript, review: Self.review(transcript))
        #expect(F.cleanText(formatted.turns[1]) == Self.french("Avec plaisir ! Marc Hello m'a dit que la transcription marchait déjà en local, c'est ça ?"))

        let decided = Self.review(transcript, decision: .accepted)
        let stale = try #require(formatted.reconciled(with: transcript, review: decided))
        #expect(stale.turns.map(\.status) == [.punctuated, .outdated])
        #expect(stale.needsUpdate)
        let expected = Self.french("Avec plaisir ! Marc Hélou m'a dit que la transcription marchait déjà en local, c'est ça ?")
        #expect(F.cleanText(stale.turns[1]) == expected)
        // Aucun mot perdu ni inventé : mêmes mots, mêmes retraits que les règles fixes du texte relu actuel.
        let reference = FormattingEngine.rulesOnly(transcript: transcript, review: decided, options: FormattingOptions())
        #expect(wordDifferences(stale, reference: reference).isEmpty, "\(wordDifferences(stale, reference: reference))")
        // Les mots de la proposition gardent leur lien vers la carte.
        let item = decided.items[0].id
        #expect(stale.turns[1].tokens.filter { $0.reviewItemID == item }.map(\.text) == ["Marc", "Hélou"])

        // Vue Propre à l'écran : même texte.
        let blocks = CleanTextLayout.blocks(of: stale.turns[1].tokens, languageCode: "fr", showsRemoved: false)
        #expect(CleanTextLayout.paragraphs(of: blocks) == [expected])
        // Avec ⌥, le « euh » revient à sa place, rien d'autre.
        let withRemoved = CleanTextLayout.blocks(of: stale.turns[1].tokens, languageCode: "fr", showsRemoved: true)
        #expect(CleanTextLayout.paragraphs(of: withRemoved).first?.contains("plaisir\u{00A0}! euh Marc") == true)

        // Texte copié (rendu) : tous les tours.
        let speakers = [Speaker(id: "S1", name: "Alex", colorIndex: 0), Speaker(id: "S2", name: "Julie", colorIndex: 1)]
        let text = FormattingRenderer.cleanText(stale, transcript: transcript, speakers: speakers, review: decided)
        #expect(text == "Alex\n" + Self.french("Salut Julie !") + "\n\nJulie\n" + expected)

        // Retour sur la décision : le tour retrouve sa mise en forme, ponctuée.
        let reverted = try #require(formatted.reconciled(with: transcript, review: Self.review(transcript)))
        #expect(reverted.turns.map(\.status) == [.punctuated, .punctuated])
    }

    @Test("Question tranchée : export Propre en texte, Markdown, SRT et JSON avec la ponctuation")
    func outdatedExports() async throws {
        let transcript = Self.unpunctuated
        let formatted = try await Self.format(transcript, review: Self.review(transcript))
        let decided = Self.review(transcript, decision: .accepted)
        let expected = Self.french("Avec plaisir ! Marc Hélou m'a dit que la transcription marchait déjà en local, c'est ça ?")

        // La mise en forme enregistrée, telle quelle, et celle déjà réconciliée (comme la donne le coordinateur).
        let reconciled = try #require(formatted.reconciled(with: transcript, review: decided))
        for given in [formatted, reconciled] {
            let source = Self.exportSource(transcript, review: decided, formatted: given)
            let options = ExportOptions(includeTimestamps: false)

            let plain = try TranscriptExporter.export(.plainText, version: .clean, options: options, source: source)
            #expect(plain.text.contains(expected), "\(plain.text)")

            let markdown = try TranscriptExporter.export(.markdown, version: .clean, options: options, source: source)
            #expect(markdown.text.contains(expected), "\(markdown.text)")

            let srt = try TranscriptExporter.export(.srt, version: .clean, options: options, source: source)
            let subtitles = srt.text.replacingOccurrences(of: "\n", with: " ")
            for fragment in ["Avec plaisir", "Marc Hélou", "local,"] {
                #expect(subtitles.contains(fragment), "« \(fragment) » dans \(srt.text)")
            }
            #expect(subtitles.contains("ça?") || subtitles.contains("ça\u{00A0}?"), "\(srt.text)")
            #expect(!subtitles.contains("avec plaisir"))

            let json = try TranscriptExporter.export(.json, version: .clean, options: options, source: source)
            let object = try #require(JSONSerialization.jsonObject(with: Data(json.text.utf8)) as? [String: Any])
            let turns = try #require(object["turns"] as? [[String: Any]])
            #expect(turns.count == 2)
            #expect(turns[1]["text"] as? String == expected)
            let words = try #require(turns[1]["words"] as? [[String: Any]]).compactMap { $0["text"] as? String }
            #expect(words.first == "Avec")
            #expect(words.last == "ça?")
            #expect(words.count == 15, "\(words)")
        }
    }

    // MARK: - Ponctuation du moteur

    @Test("Ponctuation du moteur donnée à part (« ! », « ? ») : gardée en règles fixes, jamais doublée ni perdue")
    func engineDetachedPunctuation() async throws {
        let transcript = Self.detached
        let decided = Self.review(transcript, decision: .accepted)
        let expected = Self.french("Avec plaisir ! Marc Hélou m'a dit que la transcription marchait déjà en local, c'est ça ?")

        // Règles fixes seules : la ponctuation et les majuscules du moteur restent.
        let rules = FormattingEngine.rulesOnly(transcript: transcript, review: decided, options: FormattingOptions())
        #expect(rules.turns[1].status == .rulesOnly)
        #expect(F.cleanText(rules.turns[1]) == expected)

        // Mise en forme, puis décision : « ! » et « ? » fondus dans les mots restent retirés, une seule fois.
        let formatted = try await Self.format(transcript, review: Self.review(transcript))
        #expect(formatted.turns[1].tokens.contains { $0.removalReason == .punctuation })
        let stale = try #require(formatted.reconciled(with: transcript, review: decided))
        #expect(stale.turns[1].status == .outdated)
        #expect(F.cleanText(stale.turns[1]) == expected)
        #expect(wordDifferences(stale, reference: rules).isEmpty, "\(wordDifferences(stale, reference: rules))")

        // Le mot qui portait le « ? » change : le nouveau mot le reprend, sans double.
        let changedEnd = Self.review(transcript, original: "ça", replacement: "cela", decision: .accepted)
        let staleEnd = try #require(formatted.reconciled(with: transcript, review: changedEnd))
        #expect(F.cleanText(staleEnd.turns[1]) == Self.french("Avec plaisir ! Marc Hello m'a dit que la transcription marchait déjà en local, c'est cela ?"))
        let rulesEnd = FormattingEngine.rulesOnly(transcript: transcript, review: changedEnd, options: FormattingOptions())
        #expect(wordDifferences(staleEnd, reference: rulesEnd).isEmpty, "\(wordDifferences(staleEnd, reference: rulesEnd))")
    }

    // MARK: - Mots changés

    @Test("Mots changés : la ponctuation et la majuscule d'avant passent au nouveau texte")
    func changedWordsTakeEdges() async throws {
        let transcript = Self.unpunctuated
        let formatted = try await Self.format(transcript, review: Self.review(transcript))

        // Le dernier mot change : il garde le « ? » du LLM.
        let end = Self.review(transcript, original: "ça", replacement: "cela", decision: .accepted)
        let staleEnd = try #require(formatted.reconciled(with: transcript, review: end))
        #expect(F.cleanText(staleEnd.turns[1]) == Self.french("Avec plaisir ! Marc Hello m'a dit que la transcription marchait déjà en local, c'est cela ?"))

        // Le premier mot change : il prend la majuscule de début de phrase.
        let start = Self.review(transcript, original: "avec", replacement: "oui avec", decision: .accepted)
        let staleStart = try #require(formatted.reconciled(with: transcript, review: start))
        #expect(F.cleanText(staleStart.turns[1]) == Self.french("Oui avec plaisir ! Marc Hello m'a dit que la transcription marchait déjà en local, c'est ça ?"))

        // Deux mots deviennent un : la ponctuation de fin du dernier passe au nouveau mot.
        let merged = Self.review(transcript, original: "en local", replacement: "localement", decision: .accepted)
        let staleMerged = try #require(formatted.reconciled(with: transcript, review: merged))
        #expect(F.cleanText(staleMerged.turns[1]) == Self.french("Avec plaisir ! Marc Hello m'a dit que la transcription marchait déjà localement, c'est ça ?"))

        // Les mots de fin de phrase supprimés laissent la fin de phrase au mot d'avant (c'était une question).
        let removed = Self.review(transcript, original: "c'est ça", replacement: "", decision: .edited)
        var removedReview = removed
        removedReview.items[0].userText = ""
        let staleRemoved = try #require(formatted.reconciled(with: transcript, review: removedReview))
        #expect(F.cleanText(staleRemoved.turns[1]) == Self.french("Avec plaisir ! Marc Hello m'a dit que la transcription marchait déjà en local ?"))

        for (review, stale) in [(end, staleEnd), (start, staleStart), (merged, staleMerged), (removedReview, staleRemoved)] {
            #expect(stale.turns[1].status == .outdated)
            let reference = FormattingEngine.rulesOnly(transcript: transcript, review: review, options: FormattingOptions())
            #expect(wordDifferences(stale, reference: reference).isEmpty, "\(wordDifferences(stale, reference: reference))")
        }
    }

    @Test("Paragraphes du LLM gardés dans un tour à mettre à jour")
    func paragraphsKept() async throws {
        let transcript = F.transcript([("S1", "on a fini la démo alors on passe à Air Fox maintenant")])
        let client = FormattingFakeLLM(transforming: { _ in "On a fini la démo.\n¶\nAlors, on passe à Air Fox maintenant." })
        var engine = FormattingEngine(client: client)
        engine.retryDelay = .zero
        let segment = transcript.segments[0]
        func review(_ decision: ReviewItem.Decision) -> Review {
            let item = ReviewItem(
                id: UUID(uuidString: "00000000-0000-0000-0000-0000000000A2")!, level: .suggestion, segmentID: segment.id,
                wordRange: Self.range(of: "Air Fox", in: segment), original: "Air Fox", replacement: "Earfox", reason: "", decision: decision
            )
            return Review(modelID: "m", modelName: "M", transcriptCreatedAt: transcript.createdAt, items: [item])
        }
        let formatted = try await engine.format(transcript: transcript, review: review(.pending), createdAt: F.createdAt)
        #expect(F.cleanText(formatted.turns[0]) == "On a fini la démo.\n\nAlors, on passe à Air Fox maintenant.")

        let stale = try #require(formatted.reconciled(with: transcript, review: review(.accepted)))
        #expect(stale.turns[0].status == .outdated)
        #expect(F.cleanText(stale.turns[0]) == "On a fini la démo.\n\nAlors, on passe à Earfox maintenant.")
    }

    @Test("Mise à jour : le LLM reçoit le texte relu des règles fixes, pas l'ancienne forme")
    func updateSendsFreshRules() async throws {
        let transcript = Self.unpunctuated
        let formatted = try await Self.format(transcript, review: Self.review(transcript))
        let decided = Self.review(transcript, decision: .accepted)
        let client = FormattingFakeLLM(transforming: { turn in turn.text })
        var engine = FormattingEngine(client: client)
        engine.retryDelay = .zero
        let updated = try await engine.format(transcript: transcript, review: decided, previous: formatted, createdAt: F.createdAt)
        #expect(updated.turns.map(\.status) == [.punctuated, .punctuated])
        let sent = FormattingFakeLLM.turns(in: try #require(client.requests.first).prompt)
        #expect(sent.map(\.text) == ["avec plaisir Marc Hélou m'a dit que la transcription marchait déjà en local c'est ça"])
    }
}
