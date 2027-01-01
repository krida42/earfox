import Foundation
import Testing
@testable import Earfox

/// Ponctuation et paragraphes par un faux LLM, et le garde-fou : aucun mot perdu, aucun mot inventé.
@Suite("Mise en forme : garde-fou du LLM")
struct FormattingAlignmentTests {
    typealias F = FormattingFixtures

    nonisolated static let transcript = F.transcript([
        ("S1", "bonjour je m'appelle julie et euh je travaille chez earfox depuis deux ans"),
        ("S2", "ah c'est super (rires) et tu aimes ça"),
    ])

    nonisolated static let punctuated = [
        1: "Bonjour, je m'appelle Julie et je travaille chez Earfox depuis deux ans.",
        2: "Ah, c'est super (rires) et tu aimes ça ?",
    ]

    nonisolated static let expected = [
        "Bonjour, je m'appelle Julie et je travaille chez Earfox depuis deux ans.",
        "Ah, c'est super (rires) et tu aimes ça\u{00A0}?",
    ]

    func format(
        _ transcript: Transcript = Self.transcript,
        review: Review? = nil,
        options: FormattingOptions = FormattingOptions(),
        targetWords: Int = 1000,
        client: FormattingFakeLLM?
    ) async throws -> FormattedTranscript {
        var engine = FormattingEngine(client: client, options: options)
        engine.retryDelay = .zero
        engine.targetWordsPerBlock = targetWords
        return try await engine.format(transcript: transcript, review: review, createdAt: F.createdAt)
    }

    func reference(_ transcript: Transcript = Self.transcript, options: FormattingOptions = FormattingOptions()) -> FormattedTranscript {
        FormattingEngine.rulesOnly(transcript: transcript, review: nil, options: options, createdAt: F.createdAt)
    }

    func cleanTexts(_ formatted: FormattedTranscript) -> [String] {
        formatted.turns.map { F.cleanText($0) }
    }

    // MARK: - Cas un par un

    @Test("Ponctuation et majuscules du LLM appliquées ; texte nettoyé envoyé")
    func punctuationApplied() async throws {
        let client = FormattingFakeLLM { turn in Self.punctuated[turn.number]! }
        let result = try await format(client: client)
        #expect(cleanTexts(result) == Self.expected)
        #expect(result.turns.allSatisfy { $0.status == .punctuated })
        #expect(result.modelID == client.model.id)
        #expect(result.modelName == "GPT format test")
        #expect(result.llmIssue == nil)
        #expect(wordDifferences(result, reference: reference()).isEmpty)

        // Un seul appel ; le texte envoyé est celui des règles fixes, sans « euh », avec les tours numérotés.
        let request = try #require(client.requests.first)
        #expect(client.requests.count == 1)
        #expect(request.system == FormattingPrompt.system)
        #expect(request.jsonSchema == nil)
        #expect(request.prompt.contains("Language of the text: French."))
        #expect(request.prompt.contains("[1]\nbonjour je m'appelle julie et je travaille chez earfox depuis deux ans"))
        #expect(request.prompt.contains("[2]\nah c'est super (rires) et tu aimes ça"))
        #expect(!request.prompt.contains("euh"))
    }

    @Test("Mot ajouté par le LLM : ignoré")
    func addedWordIgnored() async throws {
        let client = FormattingFakeLLM { turn in
            turn.number == 1 ? "Bonjour, je m'appelle vraiment Julie et je travaille chez Earfox depuis deux ans, voilà." : Self.punctuated[2]!
        }
        let result = try await format(client: client)
        #expect(cleanTexts(result)[0] == "Bonjour, je m'appelle Julie et je travaille chez Earfox depuis deux ans,")
        #expect(wordDifferences(result, reference: reference()).isEmpty)
    }

    @Test("Mot retiré par le LLM : gardé tel qu'à l'entrée")
    func removedWordKept() async throws {
        let client = FormattingFakeLLM { turn in
            turn.number == 1 ? "Bonjour, je m'appelle Julie et je travaille chez Earfox deux ans." : Self.punctuated[2]!
        }
        let result = try await format(client: client)
        #expect(cleanTexts(result)[0] == Self.expected[0])
        #expect(wordDifferences(result, reference: reference()).isEmpty)
    }

    @Test("Mot changé par le LLM : gardé tel qu'à l'entrée ; accent ajouté refusé")
    func changedWordKept() async throws {
        let client = FormattingFakeLLM { turn in
            turn.number == 1
                ? "Bonjour, je m'appelle Julie et je travaille chez Earfox depuis 2 ans."
                : "Ah, c'est super (rires) et tu aimes ca ?"
        }
        let result = try await format(client: client)
        // « 2 » refusé ; « ca » (sans cédille) aussi, avec le « ? » qui s'y accrochait.
        #expect(cleanTexts(result) == [
            "Bonjour, je m'appelle Julie et je travaille chez Earfox depuis deux ans.",
            "Ah, c'est super (rires) et tu aimes ça",
        ])
        #expect(wordDifferences(result, reference: reference()).isEmpty)
    }

    @Test("Coupures de paragraphe replacées dans le tour ; jamais au début d'un tour")
    func paragraphBreaks() async throws {
        let transcript = F.transcript([
            ("S1", "bonjour à tous merci d'être venus on va parler du budget il a augmenté ensuite on parlera des recrutements"),
            ("S2", "d'accord on commence"),
        ])
        let client = FormattingFakeLLM { turn in
            turn.number == 1
                ? "¶\nBonjour à tous, merci d'être venus.\n¶\nOn va parler du budget. Il a augmenté.\n\nEnsuite, on parlera des recrutements.\n¶"
                : "¶ D'accord, on commence."
        }
        let result = try await format(transcript, client: client)
        #expect(FormattingRenderer.paragraphs(of: result.turns[0].tokens, languageCode: "fr") == [
            "Bonjour à tous, merci d'être venus.",
            "On va parler du budget. Il a augmenté.",
            "Ensuite, on parlera des recrutements.",
        ])
        #expect(FormattingRenderer.paragraphs(of: result.turns[1].tokens, languageCode: "fr") == ["D'accord, on commence."])
        #expect(result.turns.flatMap(\.tokens).first?.paragraphBreakBefore == false)
        #expect(wordDifferences(result, reference: reference(transcript)).isEmpty)
    }

    @Test("Premier mot d'un tour retiré par le LLM : pas de coupure parasite")
    func noSpuriousBreakAtTurnStart() async throws {
        let client = FormattingFakeLLM { turn in
            turn.number == 1 ? Self.punctuated[1]! : "C'est super (rires) et tu aimes ça ?"
        }
        let result = try await format(client: client)
        #expect(!result.turns[1].tokens.contains { $0.paragraphBreakBefore })
        #expect(cleanTexts(result)[1] == "ah C'est super (rires) et tu aimes ça\u{00A0}?")
    }

    @Test("Sons et passages non transcrits : jamais touchés par le LLM")
    func soundsLocked() async throws {
        let transcript = F.transcript([("S1", "il a ri (rires) puis […] on a continué")])
        let client = FormattingFakeLLM { _ in "Il a ri [RIRES], puis… on a continué." }
        let result = try await format(transcript, client: client)
        let tokens = result.turns[0].tokens
        // Le son garde son texte ; seule la virgule que le LLM y a mise est prise.
        #expect(tokens.first { $0.kind == .audioEvent }?.text == "(rires),")
        #expect(tokens.first { $0.kind == .untranscribed }?.text == "")
        #expect(client.requests.first?.prompt.contains("il a ri (rires) puis […] on a continué") == true)
        #expect(wordDifferences(result, reference: reference(transcript)).isEmpty)
    }

    @Test("Typographie : espace insécable en français, symboles de l'entrée gardés, « ... » devient « … »")
    func typography() async throws {
        let transcript = F.transcript([("S1", "ça coûte 50% de plus tu crois vraiment")])
        let client = FormattingFakeLLM { _ in "Ça coûte 50 % de plus... Tu crois vraiment?" }
        let result = try await format(transcript, client: client)
        #expect(F.cleanText(result.turns[0]) == "Ça coûte 50% de plus… Tu crois vraiment\u{00A0}?")

        let english = F.transcript([("S1", "it costs 50% more do you really think so")], languageCode: "en")
        let englishClient = FormattingFakeLLM { _ in "It costs 50% more. Do you really think so ?" }
        let englishResult = try await format(english, client: englishClient)
        #expect(F.cleanText(englishResult.turns[0], languageCode: "en") == "It costs 50% more. Do you really think so?")

        // Caractères pleine largeur : même clé, mais ce n'est pas une simple casse ; le mot d'entrée reste.
        let wide = F.transcript([("S1", "bonjour à tous")])
        let wideClient = FormattingFakeLLM { _ in "ＢＯＮＪＯＵＲ à tous." }
        let wideResult = try await format(wide, client: wideClient)
        #expect(F.cleanText(wideResult.turns[0]) == "bonjour à tous.")
    }

    @Test("« … » des hésitations : envoyé au LLM, jamais doublé")
    func ellipsisNotDoubled() async throws {
        let transcript = F.transcript([("S1", "je pense euh | que oui"), ("S2", "il faut euh | voir")])
        let client = FormattingFakeLLM { turn in turn.number == 1 ? "Je pense… que oui." : "Il faut, voir." }
        let result = try await format(transcript, client: client)
        #expect(cleanTexts(result) == ["Je pense… que oui.", "Il faut… voir."])
        #expect(client.requests.first?.prompt.contains("je pense… que oui") == true)
    }

    // MARK: - Tous les cas à la fois

    @Test("Ajout, retrait, changement, ponctuation, paragraphes, tours fusionnés : aucun mot perdu ni inventé")
    func everythingAtOnce() async throws {
        let client = FormattingFakeLLM { _, _ in
            """
            Voici le texte corrigé :
            ```
            [1]
            Bonjour, je m'appelle vraiment Julie.
            ¶
            Et je travaille chez Earfox depuis 2 ans.
            Ah, c'est super ! [rires] Et tu aimes ça ?
            ```
            """
        }
        let result = try await format(client: client)
        #expect(wordDifferences(result, reference: reference()).isEmpty)
        #expect(cleanTexts(result) == [
            "Bonjour, je m'appelle Julie.\n\nEt je travaille chez Earfox depuis deux ans.",
            "Ah, c'est super\u{00A0}! (rires) Et tu aimes ça\u{00A0}?",
        ])
    }

    @Test("Réponses au hasard du LLM : aucun mot perdu ni inventé", arguments: [1000, 6])
    func randomResponses(targetWords: Int) async throws {
        let transcript = F.transcript([
            ("S1", "Euh | bon alors je voulais te dire que euh le projet avance bien du coup on pourra livrer en juin"),
            ("S2", "mmh"),
            ("S3", "ah oui (rires) c'est genre trop bien tu vois euh | moi j'ai […] pas tout suivi"),
            ("S1", "pas de souci je t'envoie le compte rendu demain matin euh"),
        ])
        let options = FormattingOptions(removeLexicalTics: true)
        let expected = reference(transcript, options: options)
        let extras = ["vraiment", "donc", "Bon,", "x", "[3]", "¶", "(rires)", "«", "»", "—"]
        let marks = [",", ".", " ?", "…", " !", ";", ":", "...", " »"]
        var punctuatedRuns = 0
        var changedRuns = 0
        for seed in UInt64(1)...150 {
            let client = FormattingFakeLLM { request, index in
                var random = SeededGenerator(seed: seed &* 7919 &+ UInt64(index))
                var lines: [String] = []
                if Bool.random(using: &random) { lines.append("Voici :") }
                for turn in FormattingFakeLLM.turns(in: request.prompt) {
                    if Int.random(in: 0..<8, using: &random) > 0 { lines.append("[\(turn.number)]") }
                    var words: [String] = []
                    for word in turn.text.split(separator: " ").map(String.init) {
                        switch Int.random(in: 0..<100, using: &random) {
                        case 0..<7: continue
                        case 7..<14: words.append(word + "s")
                        case 14..<22: words += [word, extras.randomElement(using: &random)!]
                        case 22..<40: words.append(word + marks.randomElement(using: &random)!)
                        case 40..<50: words.append(word.uppercased())
                        case 50..<53: words += [word, "\n\n"]
                        default: words.append(word)
                        }
                    }
                    lines.append(words.joined(separator: " "))
                }
                return lines.joined(separator: "\n")
            }
            let result = try await format(transcript, options: options, targetWords: targetWords, client: client)
            let differences = wordDifferences(result, reference: expected)
            #expect(differences.isEmpty, "graine \(seed) : \(differences)")
            if !differences.isEmpty { break }
            if result.turns.contains(where: { $0.status == .punctuated }) { punctuatedRuns += 1 }
            if result.turns.map(\.tokens) != expected.turns.map(\.tokens) { changedRuns += 1 }
        }
        // Le garde-fou n'a pas tout rejeté : la plupart des réponses ont été appliquées.
        #expect(punctuatedRuns > 120)
        #expect(changedRuns > 120)
    }

    // MARK: - Échecs

    @Test("Échec du LLM : repli sur les règles fixes, avec la raison")
    func llmFailureFallsBack() async throws {
        let client = FormattingFakeLLM { _, _ in throw LLMError.network("Connexion perdue.") }
        let result = try await format(client: client)
        let expected = reference()
        #expect(result.turns.map(\.tokens) == expected.turns.map(\.tokens))
        #expect(result.turns.allSatisfy { $0.status == .rulesOnly })
        #expect(result.llmIssue == "Connexion perdue.")
        #expect(result.modelID == nil)
        // Un essai, puis un second.
        #expect(client.requests.count == 2)
    }

    @Test("Crédit épuisé : pas de nouvel essai, les blocs suivants ne sont pas envoyés")
    func noCreditStops() async throws {
        let client = FormattingFakeLLM { _, _ in throw LLMError.noCredit(.openAI) }
        let result = try await format(targetWords: 5, client: client)
        #expect(client.requests.count == 1)
        #expect(result.turns.allSatisfy { $0.status == .rulesOnly })
        #expect(result.llmIssue == LLMError.noCredit(.openAI).localizedDescription)
        #expect(wordDifferences(result, reference: reference()).isEmpty)
    }

    @Test("Réponse sans rapport avec le texte : rejetée, repli sur les règles fixes")
    func unrelatedResponseRejected() async throws {
        let client = FormattingFakeLLM { _, _ in "Désolé, je ne peux pas t'aider avec ça." }
        let result = try await format(client: client)
        #expect(result.turns.allSatisfy { $0.status == .rulesOnly })
        #expect(result.llmIssue?.contains("texte trop différent") == true)
        #expect(result.turns.map(\.tokens) == reference().turns.map(\.tokens))
    }

    @Test("Échec sur un bloc seulement : les autres gardent la ponctuation")
    func partialFailure() async throws {
        let transcript = F.transcript([
            ("S1", "premier tour assez long pour un bloc"),
            ("S2", "deuxième tour assez long pour un bloc"),
            ("S1", "troisième tour assez long pour un bloc"),
        ])
        let client = FormattingFakeLLM { request, _ in
            if request.prompt.contains("[2]") { throw LLMError.unavailable(.openAI) }
            return FormattingFakeLLM.turns(in: request.prompt).map { "[\($0.number)]\n\($0.text.capitalized)." }.joined(separator: "\n\n")
        }
        let result = try await format(transcript, targetWords: 5, client: client)
        #expect(result.turns.map(\.status) == [.punctuated, .rulesOnly, .punctuated])
        #expect(F.cleanText(result.turns[0]) == "Premier Tour Assez Long Pour Un Bloc.")
        #expect(F.cleanText(result.turns[1]) == "deuxième tour assez long pour un bloc")
        #expect(result.modelID == client.model.id)
        #expect(result.llmIssue == LLMError.unavailable(.openAI).localizedDescription)
    }

    @Test("Réponse coupée : le bloc est redécoupé en deux")
    func truncatedResponseSplitsBlock() async throws {
        let words = (1...40).map { "mot\($0)" }.joined(separator: " ")
        let transcript = F.transcript([("S1", words), ("S2", "et la suite du texte ici")])
        let client = FormattingFakeLLM { request, _ in
            let turns = FormattingFakeLLM.turns(in: request.prompt)
            let count = turns.reduce(0) { $0 + $1.text.split(separator: " ").count }
            if count > 15 { throw LLMError.truncated }
            return turns.map { "[\($0.number)]\n\($0.text.uppercased())." }.joined(separator: "\n\n")
        }
        var engine = FormattingEngine(client: client)
        engine.retryDelay = .zero
        engine.minimumWordsPerSplit = 5
        let result = try await engine.format(transcript: transcript, review: nil, createdAt: F.createdAt)
        #expect(result.turns.allSatisfy { $0.status == .punctuated })
        #expect(result.llmIssue == nil)
        #expect(client.requests.count > 3)
        #expect(F.cleanText(result.turns[1]) == "ET LA SUITE DU TEXTE ICI.")
        #expect(wordDifferences(result, reference: reference(transcript)).isEmpty)
    }

    @Test("Annulation : erreur d'annulation, rien de rendu")
    func cancellation() async throws {
        let gate = FormattingGate()
        let client = FormattingFakeLLM { _, _ in
            try await gate.wait()
            return "Bonjour."
        }
        let task = Task { try await format(client: client) }
        while client.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        task.cancel()
        gate.open()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    // MARK: - Blocs

    @Test("Blocs : tours entiers, long tour coupé à une fin de phrase")
    func blocks() {
        let long = (1...30).map { $0 % 10 == 0 ? "mot\($0)." : "mot\($0)" }.joined(separator: " ")
        let transcript = F.transcript([("S1", "un deux trois"), ("S2", long), ("S1", "quatre cinq")])
        let turns = FormattingEngine.rulesOnly(transcript: transcript, review: nil, options: FormattingOptions()).turns
        let blocks = FormattingEngine.blocks(for: turns, targetWords: 10)
        // Le long tour (30 mots) est coupé après « mot10. » et « mot20. » ; chaque bloc fait au plus ~10 mots.
        let parts = blocks.flatMap(\.parts)
        #expect(parts.filter { $0.turn == 1 }.map(\.tokens) == [0..<10, 10..<20, 20..<30])
        #expect(Set(parts.map(\.turn)) == [0, 1, 2])
        #expect(blocks.allSatisfy { FormattingEngine.wordCount($0, turns: turns) <= 13 })
    }

    @Test("Plus longue sous-suite commune")
    func longestCommonSubsequence() {
        let pairs = FormattingAligner.longestCommonSubsequence(
            ["a", "b", "c", "d", "e"], ["x", "a", "c", "y", "d", "e"]
        )
        #expect(pairs.map(\.0) == [0, 2, 3, 4])
        #expect(pairs.map(\.1) == [1, 2, 4, 5])
        #expect(FormattingAligner.longestCommonSubsequence([], ["a"]).isEmpty)
        #expect(FormattingAligner.longestCommonSubsequence(["a", "a"], ["a"]).count == 1)
    }
}
