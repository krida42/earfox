import Foundation
import Testing
@testable import Earfox

/// Les cas trouvés par la relecture indépendante de la mise en forme, un test (au moins) par point.
@Suite("Mise en forme : cas de la relecture")
struct FormattingFixesTests {
    typealias F = FormattingFixtures

    func format(
        _ transcript: Transcript,
        review: Review? = nil,
        previous: FormattedTranscript? = nil,
        options: FormattingOptions = FormattingOptions(),
        client: FormattingFakeLLM?
    ) async throws -> FormattedTranscript {
        var engine = FormattingEngine(client: client, options: options)
        engine.retryDelay = .zero
        return try await engine.format(transcript: transcript, review: review, previous: previous, createdAt: F.createdAt)
    }

    func reference(_ transcript: Transcript, options: FormattingOptions = FormattingOptions()) -> FormattedTranscript {
        FormattingEngine.rulesOnly(transcript: transcript, review: nil, options: options, createdAt: F.createdAt)
    }

    /// Réponse de Scribe, ponctuation en mots à part (comme dans ElevenLabsScribeTests).
    nonisolated static let scribeJSON = """
    {"language_code": "fra", "language_probability": 0.98, "text": "", "words": [
      {"text": "Salut", "start": 0.1, "end": 0.4, "type": "word", "speaker_id": "speaker_0"},
      {"text": " ", "start": 0.4, "end": 0.5, "type": "spacing", "speaker_id": "speaker_0"},
      {"text": "Julie,", "start": 0.5, "end": 0.9, "type": "word", "speaker_id": "speaker_0"},
      {"text": "on", "start": 0.95, "end": 1.1, "type": "word", "speaker_id": "speaker_0"},
      {"text": "avance", "start": 1.12, "end": 1.5, "type": "word", "speaker_id": "speaker_0"},
      {"text": "sur", "start": 1.52, "end": 1.7, "type": "word", "speaker_id": "speaker_0"},
      {"text": "Earfox", "start": 1.72, "end": 2.2, "type": "word", "speaker_id": "speaker_0"},
      {"text": " ", "start": 2.2, "end": 2.22, "type": "spacing", "speaker_id": "speaker_0"},
      {"text": "?", "start": 2.22, "end": 2.3, "type": "word", "speaker_id": "speaker_0"},
      {"text": "Oui", "start": 2.4, "end": 2.6, "type": "word", "speaker_id": "speaker_0"},
      {"text": " ", "start": 2.6, "end": 2.62, "type": "spacing", "speaker_id": "speaker_0"},
      {"text": "!", "start": 2.62, "end": 2.7, "type": "word", "speaker_id": "speaker_0"}
    ]}
    """

    /// Transcription au format Whisper (`mergeWordPieces` : « ? » précédé d'une espace reste un mot à part).
    nonisolated static func whisperTranscript() -> Transcript {
        let raw = [" Tu", " viens", " ?", " Oui", " !", " C'est", " quoi", " :", " un", " test", " ?"]
        let pieces = raw.enumerated().map {
            LocalWhisperEngine.WordPiece(raw: $1, start: Double($0) * 0.4, end: Double($0) * 0.4 + 0.3, confidence: 0.9)
        }
        let words = LocalWhisperEngine.mergeWordPieces(pieces)
        return Transcript(
            engineID: "local.whisperkit", engineName: "Whisper", languageCode: "fr", createdAt: F.createdAt,
            segments: [TranscriptSegment(speakerID: "S1", words: words)]
        )
    }

    // MARK: - 1. Ponctuation donnée comme un mot à part

    @Test("1. Scribe : « ? » à part, jamais doublé par celui du LLM ; il reste présent, retiré pour la ponctuation")
    func scribePunctuation() async throws {
        let transcript = try ElevenLabsScribeEngine.parse(Data(Self.scribeJSON.utf8), engineID: "scribe", engineName: "Scribe")
        #expect(transcript.segments[0].words.contains { $0.text == "?" })
        // Règles seules : recollé au rendu, avec l'espace insécable du français.
        #expect(F.cleanText(reference(transcript).turns[0]) == "Salut Julie, on avance sur Earfox\u{00A0}? Oui\u{00A0}!")

        let echo = FormattingFakeLLM { turn in turn.text.replacingOccurrences(of: "\u{00A0}", with: " ") }
        let result = try await format(transcript, client: echo)
        #expect(F.cleanText(result.turns[0]) == "Salut Julie, on avance sur Earfox\u{00A0}? Oui\u{00A0}!")
        let question = try #require(result.turns[0].tokens.first { $0.text == "?" })
        #expect(question.removed && question.removalReason == .punctuation)
        #expect(wordDifferences(result, reference: reference(transcript)).isEmpty)
        #expect(!result.turns[0].tokens.contains { $0.text.contains("\u{00A0}") })
    }

    @Test("1. Whisper : « ? » à part, le LLM change la ponctuation sans doublon")
    func whisperPunctuation() async throws {
        let transcript = Self.whisperTranscript()
        #expect(transcript.segments[0].words.map(\.text).contains("?"))
        let client = FormattingFakeLLM { _ in "Tu viens. Oui. C'est quoi ? Un test." }
        let result = try await format(transcript, client: client)
        #expect(F.cleanText(result.turns[0]) == "Tu viens. Oui. C'est quoi\u{00A0}? Un test.")
        #expect(wordDifferences(result, reference: reference(transcript)).isEmpty)
    }

    @Test("1. Règles seules : majuscule après « ? » à part ; jamais « :… »")
    func punctuationRulesOnly() {
        #expect(F.clean("Oui ? Euh non.") == "Oui\u{00A0}? Non.")
        let colon = F.clean("Il a dit : euh | bon.")
        #expect(colon == "Il a dit\u{00A0}: bon.")
        #expect(!colon.contains(":…"))
        #expect(F.clean("C'est ça , euh") == "C'est ça")
        // En anglais, la ponctuation seule est recollée sans espace.
        #expect(F.clean("Are you there ?", languageCode: "en") == "Are you there?")
    }

    // MARK: - 2. Trois points

    @Test("2. « euh... » : pas une fin de phrase")
    func asciiEllipsis() {
        #expect(F.clean("Je pense euh... que c'est bien.") == "Je pense que c'est bien.")
        #expect(F.clean("Je pense euh... | que c'est bien.") == "Je pense… que c'est bien.")
        #expect(FormattingText.finalStop("euh...") == nil)
        #expect(FormattingText.endsSentence("Alors..."))
    }

    // MARK: - 3. Faux remplissages

    @Test("3. Sigles, unités après un nombre, langue inconnue : aucun mot perdu")
    func falseFillers() {
        for (text, language) in [
            ("Il mesure 5 mm de large.", "fr"), ("Le trou fait 3 mm.", "fr"), ("MM. Dupont et Durand sont là.", "fr"),
            ("I went to the ER yesterday.", "en"), ("We met at UM last year.", "en"), ("The ER was full all night.", "en"),
            ("Er hat gesagt dass er kommt.", nil), ("Eu tenho um carro e um gato.", nil),
        ] as [(String, String?)] {
            #expect(F.clean(text, languageCode: language) == text, "\(text)")
        }
        // Les vrais sons restent retirés.
        #expect(F.clean("Il a dit mmm non.") == "Il a dit non.")
        #expect(F.clean("Er hat euh gesagt.", languageCode: nil) == "Er hat gesagt.")
    }

    // MARK: - 4. Réponse partielle

    @Test("4. Toute la fin du bloc manque : redécoupé en deux, tout finit ponctué")
    func missingTailSplits() async throws {
        let transcript = F.transcript([("S1", (1...100).map { "mot\($0)" }.joined(separator: " "))])
        let client = FormattingFakeLLM { request, _ in
            let words = FormattingFakeLLM.turns(in: request.prompt)[0].text.split(separator: " ")
            return "[1]\n" + words.prefix(62).map { $0.uppercased() }.joined(separator: " ") + "."
        }
        var engine = FormattingEngine(client: client)
        engine.retryDelay = .zero
        engine.minimumWordsPerSplit = 10
        let result = try await engine.format(transcript: transcript, review: nil, createdAt: F.createdAt)
        #expect(client.requests.count > 1)
        #expect(result.turns[0].status == .punctuated)
        #expect(result.turns[0].tokens.allSatisfy { $0.text.hasPrefix("MOT") })
        #expect(result.llmIssue == nil)
    }

    @Test("4. Trop de mots manquent dans un tour : il garde les règles fixes, avec une raison")
    func incompleteTurn() async throws {
        let transcript = F.transcript([
            ("S1", "un deux trois quatre cinq six sept huit neuf dix"),
            ("S2", "onze douze treize quatorze quinze seize dix-sept dix-huit dix-neuf vingt"),
        ])
        let client = FormattingFakeLLM { turn in
            turn.number == 1 ? "Un deux trois quatre cinq six sept huit neuf dix." : "Onze treize seize dix-sept dix-huit dix-neuf vingt."
        }
        let result = try await format(transcript, client: client)
        #expect(result.turns.map(\.status) == [.punctuated, .rulesOnly])
        #expect(F.cleanText(result.turns[1]) == "onze douze treize quatorze quinze seize dix-sept dix-huit dix-neuf vingt")
        #expect(result.llmIssue?.contains("sauté") == true)
    }

    // MARK: - 5. Balise de son écrite comme un mot

    @Test("5. « (rires) » écrit comme un mot : jamais la forme du LLM")
    func bracketedTag() async throws {
        let words = ["il", "a", "dit", "ça", "(rires)", "et", "puis", "voilà"].enumerated().map {
            TranscriptWord(text: $1, start: Double($0) * 0.4, end: Double($0) * 0.4 + 0.3)
        }
        let transcript = Transcript(engineID: "w", engineName: "w", languageCode: "fr", createdAt: F.createdAt,
                                    segments: [TranscriptSegment(speakerID: "S1", words: words)])
        for response in ["Il a dit ça [rires] et puis voilà.", "Il a dit ça *rires* et puis voilà.", "Il a dit ça RIRES et puis voilà."] {
            let result = try await format(transcript, client: FormattingFakeLLM { _ in response })
            #expect(F.cleanText(result.turns[0]) == "Il a dit ça (rires) et puis voilà.", "\(response)")
        }
    }

    // MARK: - 6. Tics

    @Test("6. Tics avec l'option : phrases du relecteur gardées")
    func ticsFromReviewer() {
        let options = FormattingOptions(removeLexicalTics: true)
        for text in [
            "Mon frère en fait partie.", "Paul en fait trop.", "Le comité en fait partie aussi.", "Marie en fait autant.",
            "J'ai mal à cause du coup reçu hier.", "Il est mort du coup porté à la tête.",
            "Tu sais, toi, ce qu'il faut faire ?",
        ] {
            #expect(F.clean(text, options: options).replacingOccurrences(of: "\u{00A0}", with: " ") == text, "\(text)")
        }
        #expect(F.clean("Du coup on y va.", options: options) == "On y va.")
        #expect(F.clean("Je pense en fait que oui.", options: options) == "Je pense que oui.")
        #expect(F.clean("Tu sais, c'est compliqué.", options: options) == "C'est compliqué.")
    }

    // MARK: - 7. Mise à jour partielle

    @Test("7. Mise à jour : seuls les tours à mettre à jour repartent au LLM")
    func partialUpdate() async throws {
        let transcript = F.transcript([("S1", "salut camil tu vas bien"), ("S2", "oui très bien merci")])
        let first = try await format(transcript, client: FormattingFakeLLM { turn in turn.text.uppercased() })
        let segment = transcript.segments[0].id
        let review = Review(modelID: "m", modelName: "m", transcriptCreatedAt: transcript.createdAt, items: [
            ReviewItem(level: .correction, segmentID: segment, wordRange: 1..<2, original: "camil", replacement: "Camille", reason: ""),
        ])
        let client = FormattingFakeLLM { turn in turn.text.capitalized }
        let updated = try await format(transcript, review: review, previous: first, client: client)
        #expect(client.requests.count == 1)
        #expect(client.requests[0].prompt.contains("[1]"))
        #expect(!client.requests[0].prompt.contains("[2]"))
        #expect(updated.turns.map(\.status) == [.punctuated, .punctuated])
        #expect(F.cleanText(updated.turns[0]) == "Salut Camille Tu Vas Bien")
        #expect(F.cleanText(updated.turns[1]) == "OUI TRÈS BIEN MERCI")
        #expect(updated.modelID == client.model.id)

        // Options changées : tout repart.
        let all = FormattingFakeLLM { turn in turn.text }
        _ = try await format(transcript, review: review, previous: first, options: FormattingOptions(removeLexicalTics: true), client: all)
        #expect(all.requests.first?.prompt.contains("[2]") == true)

        // Sans LLM : les tours ponctués sont gardés ; celui à mettre à jour reprend sa mise en forme d'avant (il reste
        // « à mettre à jour », avec la ponctuation reportée) au lieu de perdre celle du LLM.
        let offline = try await format(transcript, review: review, previous: first, client: nil)
        #expect(offline.turns.map(\.status) == [.punctuated, .punctuated])
        #expect(offline.turns[0] == first.turns[0])
        #expect(offline.modelID == first.modelID)
        let shown = try #require(offline.reconciled(with: transcript, review: review))
        #expect(shown.turns.map(\.status) == [.outdated, .punctuated])
        #expect(F.cleanText(shown.turns[0]) == "SALUT Camille TU VAS BIEN")

        // Un tour encore aux règles fixes, sans LLM : il y reste.
        let rulesOnly = try await format(transcript, client: nil)
        let offlineRules = try await format(transcript, review: review, previous: rulesOnly, client: nil)
        #expect(offlineRules.turns.map(\.status) == [.rulesOnly, .rulesOnly])
    }

    // MARK: - 8. Répétitions

    @Test("8. Répétitions réduites par le LLM : majuscule sur la première, ponctuation de fin sur la dernière")
    func repetitions() async throws {
        let cases: [(String, String, String)] = [
            ("non non non", "Non.", "Non non non."),
            ("je je pense que que c'est bien", "Je pense que c'est bien.", "Je je pense que que c'est bien."),
            ("oui oui oui", "Oui, oui.", "Oui, oui, oui."),
        ]
        for (input, response, expected) in cases {
            let transcript = F.transcript([("S1", input)])
            let result = try await format(transcript, client: FormattingFakeLLM { _ in response })
            #expect(F.cleanText(result.turns[0]) == expected, "\(input)")
            #expect(wordDifferences(result, reference: reference(transcript)).isEmpty)
        }
    }

    // MARK: - 9. Performance

    @Test("9. Après une décision, seuls les tours touchés sont recalculés (30 000 mots)")
    func reconcilePerformance() throws {
        let vocabulary = ["je", "pense", "que", "c'est", "bien", "euh", "alors", "on", "va", "faire", "ça", "demain",
                          "du", "coup", "projet", "avance", "équipe", "client", "mmh", "genre", "tu", "vois", "voilà"]
        var random = SeededGenerator(seed: 42)
        let turns = (0..<1500).map { turn -> (speaker: String, text: String) in
            let words = (0..<20).map { index -> String in
                let word = vocabulary.randomElement(using: &random)!
                return index % 12 == 11 ? word + "." : word
            }
            return (turn % 2 == 0 ? "S1" : "S2", words.joined(separator: " "))
        }
        let transcript = F.transcript(turns)
        let items = transcript.segments.enumerated().compactMap { index, segment -> ReviewItem? in
            index % 2 == 0 ? ReviewItem(level: .suggestion, segmentID: segment.id, wordRange: 0..<1, original: segment.words[0].text, replacement: "X", reason: "") : nil
        }
        var review = Review(modelID: "m", modelName: "m", transcriptCreatedAt: transcript.createdAt, items: items)
        let formatted = FormattingEngine.rulesOnly(transcript: transcript, review: review, options: FormattingOptions(removeLexicalTics: true))

        var cache = FormattingCache()
        _ = formatted.reconciled(with: transcript, review: review, cache: &cache)
        review.items[10].decision = .accepted
        let clock = ContinuousClock()
        var result: FormattedTranscript?
        let duration = clock.measure { result = formatted.reconciled(with: transcript, review: review, cache: &cache) }
        let reconciled = try #require(result)
        #expect(reconciled.outdatedTurnCount == 1)
        #expect(reconciled.turns[20].status == .outdated)
        #expect(duration < .milliseconds(20), "\(duration)")
    }

    // MARK: - 11. Propositions recopiées

    @Test("11. Relecture relancée à l'identique : les jetons portent les nouvelles propositions")
    func reviewItemIDsRefreshed() throws {
        let transcript = F.transcript([("S1", "Salut Camil tu vas bien")])
        let segment = transcript.segments[0].id
        func review() -> Review {
            Review(modelID: "m", modelName: "m", transcriptCreatedAt: transcript.createdAt, items: [
                ReviewItem(level: .correction, segmentID: segment, wordRange: 1..<2, original: "Camil", replacement: "Camille", reason: ""),
            ])
        }
        let formatted = FormattingEngine.rulesOnly(transcript: transcript, review: review(), options: FormattingOptions())
        let second = review()
        let reconciled = try #require(formatted.reconciled(with: transcript, review: second))
        #expect(reconciled.turns[0].tokens[1].reviewItemID == second.items[0].id)
        #expect(reconciled.turns[0].status == .rulesOnly)
    }

    // MARK: - 12. Petites pertes

    @Test("12. Signe du LLM après un son gardé")
    func soundKeepsMark() async throws {
        let transcript = F.transcript([("S1", "c'est super (rires)")])
        let result = try await format(transcript, client: FormattingFakeLLM { _ in "C'est super (rires) !" })
        #expect(F.cleanText(result.turns[0]) == "C'est super (rires)\u{00A0}!")
    }

    @Test("12. « [3] » prononcé : pas un numéro de tour, pas de coupure")
    func spokenBracketNumber() async throws {
        let transcript = F.transcript([("S1", "voir l'article [3] de la loi")])
        let result = try await format(transcript, client: FormattingFakeLLM { _ in "Voir l'article [3] de la loi." })
        #expect(FormattingRenderer.paragraphs(of: result.turns[0].tokens, languageCode: "fr") == ["Voir l'article [3] de la loi."])
    }

    @Test("12. « ¶ » sans fin de phrase avant : refusé")
    func paragraphNeedsSentenceEnd() async throws {
        let transcript = F.transcript([("S1", "un deux trois quatre cinq six")])
        let refused = try await format(transcript, client: FormattingFakeLLM { _ in "Un deux trois\n¶\nquatre cinq six." })
        #expect(FormattingRenderer.paragraphs(of: refused.turns[0].tokens, languageCode: "fr").count == 1)
        let kept = try await format(transcript, client: FormattingFakeLLM { _ in "Un deux trois.\n¶\nQuatre cinq six." })
        #expect(FormattingRenderer.paragraphs(of: kept.turns[0].tokens, languageCode: "fr") == ["Un deux trois.", "Quatre cinq six."])
    }

    @Test("12. Guillemet ou parenthèse sans son pendant : retiré")
    func unbalancedQuotes() async throws {
        let transcript = F.transcript([("S1", "il a dit bonjour et puis voilà")])
        let open = try await format(transcript, client: FormattingFakeLLM { _ in "Il a dit : « bonjour et puis voilà." })
        #expect(F.cleanText(open.turns[0]) == "Il a dit\u{00A0}: bonjour et puis voilà.")
        let paired = try await format(transcript, client: FormattingFakeLLM { _ in "Il a dit : « bonjour » et puis voilà." })
        #expect(F.cleanText(paired.turns[0]) == "Il a dit\u{00A0}: «\u{00A0}bonjour\u{00A0}» et puis voilà.")
        let paren = try await format(transcript, client: FormattingFakeLLM { _ in "Il a dit bonjour) et puis voilà." })
        #expect(F.cleanText(paren.turns[0]) == "Il a dit bonjour et puis voilà.")
    }
}

/// Branchement du coordinateur : options changées, transcription changée pendant une mise en forme, mise à jour.
@Suite("Mise en forme : coordinateur, cas de la relecture")
@MainActor
struct FormattingCoordinatorFixesTests {
    typealias F = FormattingFixtures

    final class OptionsBox: @unchecked Sendable {
        var options = FormattingOptions()
    }

    func services(_ client: FormattingFakeLLM, box: OptionsBox) -> FormattingServices {
        var services = FormattingServices()
        services.selectedModel = { client.model }
        services.hasKey = { _ in true }
        services.apiKey = { _ in "cle-de-test" }
        services.makeClient = { _, _ in client }
        services.options = { box.options }
        services.retryDelay = .zero
        return services
    }

    @Test("10. Options changées : signalées, et la mise à jour refait tout")
    func optionsChanged() async throws {
        let library = FormattingTestLibrary()
        defer { library.cleanUp() }
        let transcript = F.transcript([("S1", "du coup on y va"), ("S2", "d'accord")])
        let id = try library.addRecording(transcript: transcript)
        let box = OptionsBox()
        let client = FormattingFakeLLM { turn in turn.text.uppercased() }
        let coordinator = FormattingCoordinator(library: library.store, services: services(client, box: box))
        coordinator.start(id)
        try await waitUntilFormatting { !coordinator.state(for: id).isRunning && coordinator.formatted(for: id) != nil }
        #expect(!coordinator.needsUpdate(for: id))
        #expect(!coordinator.optionsChanged(for: id))

        box.options = FormattingOptions(removeLexicalTics: true)
        #expect(coordinator.optionsChanged(for: id))
        #expect(coordinator.needsUpdate(for: id))

        coordinator.update(id)
        try await waitUntilFormatting { coordinator.formatted(for: id)?.options.removeLexicalTics == true }
        #expect(!coordinator.needsUpdate(for: id))
        #expect(F.cleanText(coordinator.formatted(for: id)?.turns[0]) == "ON Y VA")
        #expect(client.requests.count == 2)
    }

    @Test("7. « Mettre à jour » : seul le tour touché repart")
    func updateSendsOutdatedOnly() async throws {
        let library = FormattingTestLibrary()
        defer { library.cleanUp() }
        let transcript = F.transcript([("S1", "salut camil tu vas bien"), ("S2", "oui très bien merci")])
        let review = Review(modelID: "m", modelName: "m", transcriptCreatedAt: transcript.createdAt, items: [])
        let id = try library.addRecording(transcript: transcript, review: review)
        let client = FormattingFakeLLM { turn in turn.text.uppercased() }
        let coordinator = FormattingCoordinator(library: library.store, services: services(client, box: OptionsBox()))
        coordinator.start(id)
        try await waitUntilFormatting { !coordinator.state(for: id).isRunning && coordinator.formatted(for: id) != nil }

        var changed = review
        changed.items = [ReviewItem(level: .correction, segmentID: transcript.segments[0].id, wordRange: 1..<2, original: "camil", replacement: "camille", reason: "")]
        try library.store.saveReview(changed, for: id)
        #expect(coordinator.needsUpdate(for: id))
        coordinator.update(id)
        try await waitUntilFormatting { client.requests.count == 2 && !coordinator.state(for: id).isRunning }
        try await waitUntilFormatting { coordinator.formatted(for: id)?.needsUpdate == false }
        #expect(!client.requests[1].prompt.contains("[2]"))
        #expect(F.cleanText(coordinator.formatted(for: id)?.turns[0]) == "SALUT CAMILLE TU VAS BIEN")
    }

    @Test("10. Nouvelle transcription pendant une mise en forme : annulée, rien d'enregistré")
    func transcriptChangeCancels() async throws {
        let library = FormattingTestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: F.transcript([("S1", "bonjour à tous")]))
        let gate = FormattingGate()
        let client = FormattingFakeLLM { _, _ in
            try await gate.wait()
            return "[1]\nBonjour à tous."
        }
        let coordinator = FormattingCoordinator(library: library.store, services: services(client, box: OptionsBox()))
        coordinator.start(id)
        try await waitUntilFormatting { !client.requests.isEmpty }
        coordinator.transcriptDidChange(id)
        #expect(coordinator.state(for: id) == .idle)
        gate.open()
        try await Task.sleep(for: .milliseconds(100))
        #expect(!library.formattedFileExists(id))
        #expect(coordinator.formatted(for: id) == nil)
    }
}
