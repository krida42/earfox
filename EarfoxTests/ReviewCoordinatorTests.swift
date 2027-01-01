import Foundation
import Testing
@testable import Earfox

/// Coordinateur de la relecture et branchement sur la transcription, avec un faux LLM
/// et une bibliothèque temporaire.
@Suite("Relecture : coordinateur")
@MainActor
struct ReviewCoordinatorTests {
    static let transcript = TestTranscripts.make([
        ("S1", "Salut Camil, tu as vu élevant l'ab ?"),
        ("S2", "Oui, leur outil Scribe est bien."),
    ])

    static let camilleJSON = reviewJSON([
        ["segment": 1, "quote": "Camil,", "replacement": "Camille,", "level": "correction", "reason": "Prénom", "glossary_term": "Camille"],
        ["segment": 1, "quote": "élevant l'ab", "replacement": "ElevenLabs", "level": "suggestion", "glossary_term": "ElevenLabs"],
    ])

    func services(_ client: FakeLLMClient?, autoRun: Bool = false) -> ReviewServices {
        var services = ReviewServices()
        services.selectedModel = { TestModels.gpt }
        services.hasKey = { _ in client != nil }
        services.apiKey = { _ in client == nil ? nil : "cle-de-test" }
        services.makeClient = { _, _ in client ?? FakeLLMClient(responses: [reviewJSON([])]) }
        services.autoRun = { autoRun }
        services.retryDelay = .zero
        return services
    }

    func run(_ reviewer: ReviewCoordinator, _ id: UUID) async throws {
        reviewer.start(id)
        try await waitUntil { !reviewer.state(for: id).isRunning }
    }

    // MARK: - Lancement

    @Test("Sans clé : échec avec le message de la clé manquante, aucun appel")
    func missingKey() throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: services(nil))
        #expect(!reviewer.isReady)
        reviewer.start(id)
        #expect(reviewer.state(for: id) == .failed(LLMError.missingAPIKey(.openAI).localizedDescription))
    }

    @Test("Relecture enregistrée : propositions, modèle, version de la transcription, contexte")
    func savesReview() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript, context: "  Point avec Camille sur ElevenLabs  ")
        library.glossary.add(term: "Scribe", source: .manual)
        let client = FakeLLMClient(responses: [Self.camilleJSON])
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: services(client))
        #expect(reviewer.isReady)

        try await run(reviewer, id)
        #expect(reviewer.state(for: id) == .idle)
        let review = try #require(library.store.cachedReview(for: id))
        #expect(review.modelID == TestModels.gpt.id)
        #expect(review.modelName == "GPT test")
        #expect(review.transcriptCreatedAt == Self.transcript.createdAt)
        #expect(review.context == "Point avec Camille sur ElevenLabs")
        #expect(review.items.map(\.replacement) == ["Camille,", "ElevenLabs"])
        #expect(library.hasReviewFile(id))
        // Le contexte et le glossaire sont partis au LLM.
        let system = try #require(client.requests.first?.system)
        #expect(system.contains("<context>\nPoint avec Camille sur ElevenLabs\n</context>"))
        #expect(system.contains("- Scribe"))
        #expect(review.unreviewedSegmentIDs == nil)
        // Relue depuis le disque par une autre bibliothèque : identique.
        let reopened = LibraryStore(rootURL: library.store.rootURL)
        #expect(await reopened.loadReview(for: id)?.items.map(\.id) == review.items.map(\.id))
    }

    @Test("Échec du LLM : état en échec avec le message")
    func failure() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        let client = FakeLLMClient { _, _ in throw LLMError.noCredit(.openAI) }
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: services(client))
        try await run(reviewer, id)
        #expect(reviewer.state(for: id) == .failed(LLMError.noCredit(.openAI).localizedDescription))
        #expect(library.store.cachedReview(for: id) == nil)
    }

    @Test("Pas de transcription : échec clair")
    func noTranscript() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: nil)
        let client = FakeLLMClient(responses: [reviewJSON([])])
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: services(client))
        try await run(reviewer, id)
        #expect(reviewer.state(for: id) == .failed(ReviewError.noTranscript.localizedDescription))
        #expect(client.requests.isEmpty)
    }

    @Test("Annulation : rien d'enregistré, état au repos")
    func cancel() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        let gate = TestGate()
        let json = Self.camilleJSON
        let client = FakeLLMClient { _, _ in
            try await gate.wait()
            return json
        }
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: services(client))
        reviewer.start(id)
        try await waitUntil { !client.requests.isEmpty }
        reviewer.cancel(id)
        #expect(reviewer.state(for: id) == .idle)
        gate.open()
        try await Task.sleep(for: .milliseconds(100))
        #expect(library.store.cachedReview(for: id) == nil)
        #expect(!library.hasReviewFile(id))
    }

    @Test("Transcription changée pendant la relecture : résultat ignoré")
    func transcriptChangedDuringRun() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        let gate = TestGate()
        let json = Self.camilleJSON
        let client = FakeLLMClient { _, _ in
            try await gate.wait()
            return json
        }
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: services(client))
        reviewer.start(id)
        try await waitUntil { !client.requests.isEmpty }
        var newer = Self.transcript
        newer.createdAt = newer.createdAt.addingTimeInterval(60)
        try library.store.saveRawTranscript(newer, for: id)
        gate.open()
        try await waitUntil { !reviewer.state(for: id).isRunning }
        #expect(reviewer.state(for: id) == .idle)
        #expect(library.store.cachedReview(for: id) == nil)
        #expect(!library.hasReviewFile(id))
    }

    @Test("Enregistrement supprimé pendant la relecture : résultat ignoré")
    func recordingDeletedDuringRun() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        let gate = TestGate()
        let json = Self.camilleJSON
        let client = FakeLLMClient { _, _ in
            try await gate.wait()
            return json
        }
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: services(client))
        reviewer.start(id)
        try await waitUntil { !client.requests.isEmpty }
        // Comme une mise à la Corbeille, sans toucher à la vraie Corbeille.
        try FileManager.default.removeItem(at: library.store.folderURL(for: id))
        library.store.reload()
        gate.open()
        try await waitUntil { !reviewer.state(for: id).isRunning }
        #expect(reviewer.state(for: id) == .idle)
        #expect(library.store.cachedReview(for: id) == nil)
        #expect(!FileManager.default.fileExists(atPath: library.store.folderURL(for: id).path))
    }

    // MARK: - Relance

    @Test("Relance sur la même transcription : décisions reprises, ancienne relecture archivée")
    func rerunKeepsDecisions() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        let second = reviewJSON([
            // Même mots, même remplacement : la décision est reprise.
            ["segment": 1, "quote": "Camil,", "replacement": "Camille,", "level": "correction", "reason": "Prénom (bis)"],
            // Même mots, autre remplacement : nouvelle proposition, en attente.
            ["segment": 1, "quote": "élevant l'ab", "replacement": "Eleven Labs", "level": "suggestion"],
            ["segment": 2, "quote": "Scribe", "replacement": "Scribe v3", "level": "suggestion"],
        ])
        let client = FakeLLMClient(responses: [Self.camilleJSON, second])
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: services(client))

        try await run(reviewer, id)
        let first = try #require(library.store.cachedReview(for: id))
        reviewer.decide(first.items[0].id, in: id, decision: .rejected)
        reviewer.decide(first.items[1].id, in: id, decision: .accepted)

        try await run(reviewer, id)
        let rerun = try #require(library.store.cachedReview(for: id))
        #expect(library.archivedReviews(id).count == 1)

        let camille = try #require(rerun.items.first { $0.replacement == "Camille," })
        #expect(camille.decision == .rejected)
        #expect(camille.reason == "Prénom (bis)")
        #expect(camille.decidedAt != nil)
        // La suggestion acceptée n'est pas revenue telle quelle : gardée, et la nouvelle sur les mêmes mots écartée.
        let eleven = try #require(rerun.items.first { $0.wordRange == first.items[1].wordRange })
        #expect(eleven.replacement == "ElevenLabs")
        #expect(eleven.decision == .accepted)
        #expect(!rerun.items.contains { $0.replacement == "Eleven Labs" })
        #expect(rerun.items.contains { $0.replacement == "Scribe v3" && $0.decision == .pending })
    }

    @Test("Reprise des décisions : règles")
    func carryOverRules() {
        let segmentID = UUID()
        func item(_ range: Range<Int>, _ replacement: String, _ decision: ReviewItem.Decision = .pending, text: String? = nil) -> ReviewItem {
            ReviewItem(level: .suggestion, segmentID: segmentID, wordRange: range, original: "x", replacement: replacement,
                       reason: "", decision: decision, userText: text, decidedAt: decision == .pending ? nil : .now)
        }
        let previous = Review(modelID: "m", modelName: "M", transcriptCreatedAt: .now, items: [
            item(0..<1, "A", .accepted),
            item(2..<3, "B", .edited, text: "Bé"),
            item(4..<5, "C", .rejected),
            item(6..<7, "D"),
            item(8..<9, "E", .rejected),
            item(10..<11, "F", .accepted),
        ])
        let fresh = [
            item(0..<1, "A"), item(2..<4, "B2"), item(4..<5, "C2"), item(6..<7, "D"),
            // Même mots, texte semblable (casse, ponctuation) : décision reprise, nouvelle raison.
            item(10..<11, "f,"),
            item(12..<13, "G"),
        ]
        let merged = ReviewCoordinator.carryingOverDecisions(from: previous, into: fresh, keepingAllIn: [])

        #expect(merged.first { $0.replacement == "A" }?.decision == .accepted)
        // Le texte écrit par l'utilisateur passe avant la nouvelle proposition qui le chevauche.
        #expect(!merged.contains { $0.replacement == "B2" })
        #expect(merged.first { $0.replacement == "B" }?.userText == "Bé")
        // Mots refusés : la nouvelle proposition est écartée, le refus reste (il bloque les suivantes).
        #expect(!merged.contains { $0.replacement == "C2" })
        #expect(merged.first { $0.replacement == "C" }?.decision == .rejected)
        // Refus sans nouvelle proposition : gardé aussi.
        #expect(merged.first { $0.replacement == "E" }?.decision == .rejected)
        #expect(merged.first { $0.replacement == "f," }?.decision == .accepted)
        #expect(!merged.contains { $0.replacement == "F" })
        #expect(merged.first { $0.replacement == "D" }?.decision == .pending)
        #expect(merged.first { $0.replacement == "G" }?.decision == .pending)
        #expect(ReviewCoordinator.carryingOverDecisions(from: nil, into: fresh) == fresh)
    }

    @Test("Correction refusée, puis relance où le LLM cite « Salut Camil, » : rien n'est réappliqué")
    func rejectedCorrectionStaysRejected() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        let second = reviewJSON([
            ["segment": 1, "quote": "Salut Camil,", "replacement": "Salut Camille,", "level": "correction"],
        ])
        let client = FakeLLMClient(responses: [Self.camilleJSON, second])
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: services(client))
        try await run(reviewer, id)
        let camille = try #require(library.store.cachedReview(for: id)?.items.first { $0.replacement == "Camille," })
        reviewer.decide(camille.id, in: id, decision: .rejected)

        try await run(reviewer, id)
        let rerun = try #require(library.store.cachedReview(for: id))
        #expect(!rerun.items.contains { $0.replacement == "Salut Camille," })
        #expect(rerun.item(camille.id)?.decision == .rejected)
        #expect(rerun.revisedText(of: Self.transcript.segments[0]).hasPrefix("Salut Camil, tu as vu"))
    }

    @Test("Sur les tours non relus, les propositions en attente de la relecture précédente restent")
    func keepsPendingOnUnreviewedTurns() {
        let reviewed = UUID(), unreviewed = UUID()
        func item(_ segment: UUID, _ range: Range<Int>, _ replacement: String) -> ReviewItem {
            ReviewItem(level: .suggestion, segmentID: segment, wordRange: range, original: "x", replacement: replacement, reason: "")
        }
        let previous = Review(modelID: "m", modelName: "M", transcriptCreatedAt: .now, items: [
            item(reviewed, 0..<1, "ancienne relue"), item(unreviewed, 0..<1, "ancienne non relue"),
        ])
        let merged = ReviewCoordinator.carryingOverDecisions(
            from: previous, into: [item(reviewed, 2..<3, "nouvelle")], keepingAllIn: [unreviewed]
        )
        #expect(Set(merged.map(\.replacement)) == ["nouvelle", "ancienne non relue"])
    }

    // MARK: - Décisions et glossaire

    @Test("Accepter ajoute au glossaire ; revenir en arrière n'en retire rien")
    func acceptAddsToGlossary() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: services(FakeLLMClient(responses: [Self.camilleJSON])))
        try await run(reviewer, id)
        let review = try #require(library.store.cachedReview(for: id))
        let camille = review.items[0]

        reviewer.decide(camille.id, in: id, decision: .accepted)
        let decided = try #require(library.store.cachedReview(for: id)?.item(camille.id))
        #expect(decided.decision == .accepted)
        #expect(decided.decidedAt != nil)
        #expect(reviewer.lastSaveError == nil)
        let entry = try #require(library.glossary.entry(matching: "Camille"))
        #expect(entry.misheard == ["Camil"])
        #expect(entry.source == .review)

        reviewer.undoDecision(camille.id, in: id)
        let undone = try #require(library.store.cachedReview(for: id)?.item(camille.id))
        #expect(undone.decision == .pending)
        #expect(undone.decidedAt == nil)
        #expect(library.glossary.entry(matching: "Camille") != nil)

        // Refuser n'ajoute rien.
        reviewer.decide(review.items[1].id, in: id, decision: .rejected)
        #expect(library.glossary.entry(matching: "ElevenLabs") == nil)
        // Décision enregistrée sur le disque.
        let reopened = LibraryStore(rootURL: library.store.rootURL)
        #expect(await reopened.loadReview(for: id)?.item(review.items[1].id)?.decision == .rejected)
    }

    @Test("Texte écrit à la main : gardé, et c'est lui qui entre au glossaire")
    func editedText() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: services(FakeLLMClient(responses: [Self.camilleJSON])))
        try await run(reviewer, id)
        let eleven = try #require(library.store.cachedReview(for: id)?.items[1])

        // Sans texte : rien ne change.
        reviewer.decide(eleven.id, in: id, decision: .edited)
        #expect(library.store.cachedReview(for: id)?.item(eleven.id)?.decision == .pending)

        reviewer.decide(eleven.id, in: id, decision: .edited, text: " Eleven Labs ")
        let edited = try #require(library.store.cachedReview(for: id)?.item(eleven.id))
        #expect(edited.decision == .edited)
        #expect(edited.userText == "Eleven Labs")
        #expect(edited.displayText == "Eleven Labs")
        let entry = try #require(library.glossary.entry(matching: "Eleven Labs"))
        #expect(entry.misheard == ["élevant l'ab"])
        #expect(library.glossary.entry(matching: "ElevenLabs") == nil)
    }

    @Test("Texte réécrit vide ou de plus de 5 mots : rien n'entre au glossaire, même pas le terme du LLM")
    func editedTextNotATerm() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: services(FakeLLMClient(responses: [Self.camilleJSON])))
        try await run(reviewer, id)
        let review = try #require(library.store.cachedReview(for: id))

        reviewer.decide(review.items[1].id, in: id, decision: .edited, text: "  ")
        #expect(library.store.cachedReview(for: id)?.item(review.items[1].id)?.userText == "")
        reviewer.decide(review.items[0].id, in: id, decision: .edited, text: "elle vend des labos à Paris ce matin,")
        #expect(library.glossary.entries.isEmpty)
    }

    @Test("Acceptation : orthographe d'un terme existant mise à jour ; formes courtes ou courantes écartées")
    func acceptanceUpdatesGlossary() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let transcript = TestTranscripts.make([("S1", "Je suis allé à la mer avec Tu m'as, puis chez Chloe.")])
        let id = try library.addRecording(transcript: transcript)
        library.glossary.add(term: "chloe", source: .manual)
        let json = reviewJSON([
            ["segment": 1, "quote": "mer", "replacement": "maire", "level": "suggestion", "glossary_term": "Maire"],
            ["segment": 1, "quote": "Tu m'as,", "replacement": "Thomas,", "level": "correction", "glossary_term": "Thomas"],
            ["segment": 1, "quote": "Chloe.", "replacement": "Chloé.", "level": "correction", "glossary_term": "Chloé"],
        ])
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: services(FakeLLMClient(responses: [json])))
        try await run(reviewer, id)
        let items = try #require(library.store.cachedReview(for: id)?.items)
        #expect(items.count == 3)
        for item in items { reviewer.decide(item.id, in: id, decision: .accepted) }

        // « mer » : 3 lettres ; « Tu m'as » : mots courants. Les termes entrent, pas ces formes.
        #expect(library.glossary.entry(matching: "Maire")?.misheard == [])
        #expect(library.glossary.entry(matching: "Thomas")?.misheard == [])
        // « chloe » existait : son orthographe devient celle acceptée.
        #expect(library.glossary.entries.filter { GlossaryStore.key($0.term) == "chloe" }.map(\.term) == ["Chloé"])
    }

    @Test("Formes retenues pour le glossaire : sans les mots communs ni la ponctuation de la phrase")
    func glossaryForms() {
        let forms = ReviewCoordinator.glossaryForms(original: "chez Eleven Lab,", chosen: "chez ElevenLabs,")
        #expect(forms.original == "Eleven Lab")
        #expect(forms.chosen == "ElevenLabs")
        let single = ReviewCoordinator.glossaryForms(original: "Camil,", chosen: "Camille,")
        #expect(single.original == "Camil")
        #expect(single.chosen == "Camille")
        // La ponctuation du terme lui-même reste.
        #expect(ReviewCoordinator.glossaryForms(original: "point net", chosen: ".NET").chosen == ".NET")
        #expect(ReviewCoordinator.glossaryForms(original: "Yahoo", chosen: "Yahoo!").chosen == "Yahoo!")
    }

    // MARK: - Écriture de la relecture

    @Test("Relance dont l'écriture échoue : relecture active, décisions et cache intacts")
    func replaceFailureKeepsPrevious() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        let second = reviewJSON([["segment": 2, "quote": "Scribe", "replacement": "Scribe v3", "level": "suggestion"]])
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: services(FakeLLMClient(responses: [Self.camilleJSON, second])))
        try await run(reviewer, id)
        let first = try #require(library.store.cachedReview(for: id))
        reviewer.decide(first.items[0].id, in: id, decision: .rejected)
        let decided = try #require(library.store.cachedReview(for: id))

        // review.pending.json est un dossier : la nouvelle relecture ne peut pas être écrite.
        let pending = library.store.folderURL(for: id).appending(path: "review.pending.json")
        try FileManager.default.createDirectory(at: pending.appending(path: "bloque"), withIntermediateDirectories: true)
        try await run(reviewer, id)

        guard case .failed = reviewer.state(for: id) else {
            Issue.record("La relance aurait dû échouer")
            return
        }
        #expect(reviewer.lastSaveError != nil)
        #expect(library.store.cachedReview(for: id) == decided)
        #expect(library.archivedReviews(id).isEmpty)
        // Sur le disque aussi (les dates y sont arrondies à la seconde : on compare le reste).
        let reopened = try #require(await LibraryStore(rootURL: library.store.rootURL).loadReview(for: id))
        #expect(reopened.items.map(\.id) == decided.items.map(\.id))
        #expect(reopened.items.map(\.decision) == decided.items.map(\.decision))
    }

    @Test("Lecture du disque plus ancienne qu'un archivage : elle ne remet pas l'ancienne relecture en cache")
    func staleReadAfterArchive() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        // Une grosse relecture sur le disque, pour que sa lecture prenne du temps.
        let segmentID = Self.transcript.segments[0].id
        let items = (0..<40_000).map { index in
            ReviewItem(level: .suggestion, segmentID: segmentID, wordRange: index..<(index + 1),
                       original: "mot\(index)", replacement: "remplacement\(index)", reason: "raison assez longue \(index)")
        }
        try library.store.saveReview(Review(modelID: "m", modelName: "M", transcriptCreatedAt: Self.transcript.createdAt, items: items), for: id)

        let store = LibraryStore(rootURL: library.store.rootURL)
        let load = Task { await store.loadReview(for: id) }
        try await Task.sleep(for: .milliseconds(5))
        store.archiveReview(for: id)
        _ = await load.value
        #expect(store.cachedReview(for: id) == nil)
    }

    // MARK: - Relecture partielle

    @Test("Un bloc en échec : relecture partielle enregistrée, tours non relus listés, état en échec")
    func partialReviewSaved() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let transcript = TestTranscripts.make((0..<3).map { ("S1", TestTranscripts.words(10, prefix: "t\($0)m")) })
        let id = try library.addRecording(transcript: transcript)
        let client = FakeLLMClient { request, _ in
            if request.prompt.contains("[2] Speaker 1 00:05\n") { throw LLMError.refused }
            return reviewJSON([])
        }
        var config = services(client)
        config.targetWordsPerChunk = 10
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: config)
        try await run(reviewer, id)

        let review = try #require(library.store.cachedReview(for: id))
        #expect(review.unreviewedSegmentIDs == [transcript.segments[1].id])
        #expect(review.isPartial)
        guard case .failed(let message) = reviewer.state(for: id) else {
            Issue.record("État attendu : échec")
            return
        }
        #expect(message == ReviewError.incomplete(unreviewedTurns: 1, reason: LLMError.refused.localizedDescription).localizedDescription)
    }

    @Test("Aucun bloc relu : la relecture précédente reste en place")
    func nothingReviewedKeepsPrevious() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        let json = Self.camilleJSON
        let client = FakeLLMClient { _, index in
            if index == 0 { return json }
            throw LLMError.invalidAPIKey(.openAI)
        }
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: services(client))
        try await run(reviewer, id)
        let first = try #require(library.store.cachedReview(for: id))
        try await run(reviewer, id)
        #expect(reviewer.state(for: id) == .failed(LLMError.invalidAPIKey(.openAI).localizedDescription))
        #expect(library.store.cachedReview(for: id) == first)
        #expect(library.archivedReviews(id).isEmpty)
    }

    @Test("Enregistrement supprimé entre deux blocs : la relecture s'arrête")
    func recordingDeletedBetweenChunks() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let transcript = TestTranscripts.make((0..<3).map { ("S1", TestTranscripts.words(10, prefix: "t\($0)m")) })
        let id = try library.addRecording(transcript: transcript)
        let gate = TestGate()
        let client = FakeLLMClient { _, _ in
            try await gate.wait()
            return reviewJSON([])
        }
        var config = services(client)
        config.targetWordsPerChunk = 10
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: config)
        reviewer.start(id)
        try await waitUntil { !client.requests.isEmpty }
        try FileManager.default.removeItem(at: library.store.folderURL(for: id))
        library.store.reload()
        gate.open()
        try await waitUntil { !reviewer.state(for: id).isRunning }
        #expect(client.requests.count == 1)
        #expect(reviewer.state(for: id) == .idle)
    }

    @Test("Écriture impossible : erreur exposée, décision non appliquée")
    func saveErrorOnDecision() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: services(FakeLLMClient(responses: [Self.camilleJSON])))
        try await run(reviewer, id)
        let camille = try #require(library.store.cachedReview(for: id)?.items[0])

        // review.json remplacé par un dossier : l'écriture échoue.
        let reviewURL = library.store.folderURL(for: id).appending(path: "review.json")
        try FileManager.default.removeItem(at: reviewURL)
        try FileManager.default.createDirectory(at: reviewURL.appending(path: "bloque"), withIntermediateDirectories: true)

        reviewer.decide(camille.id, in: id, decision: .accepted)
        #expect(reviewer.lastSaveError != nil)
        #expect(library.store.cachedReview(for: id)?.item(camille.id)?.decision == .pending)
        #expect(library.glossary.entry(matching: "Camille") == nil)
    }

    // MARK: - Branchement sur la transcription

    func transcription(_ library: TestLibrary, reviewer: ReviewCoordinator, engine: FakeTranscriptionEngine) -> TranscriptionCoordinator {
        let models = LocalModelManager(
            root: library.root.appending(path: "Models", directoryHint: .isDirectory),
            defaults: UserDefaults(suiteName: "earfox-review-tests-\(UUID().uuidString)")!
        )
        return TranscriptionCoordinator(
            store: library.store, engines: EngineRegistry(models: models),
            glossary: library.glossary, reviewer: reviewer,
            engineFactory: { _ in engine }
        )
    }

    @Test("Retranscription : relecture archivée, glossaire envoyé au moteur sans doublon")
    func retranscriptionArchivesReview() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: services(FakeLLMClient(responses: [Self.camilleJSON]), autoRun: false))
        try await run(reviewer, id)
        #expect(library.hasReviewFile(id))
        library.glossary.add(term: "Camille", source: .manual)
        library.glossary.add(term: "ElevenLabs", source: .review)

        var newer = Self.transcript
        newer.createdAt = newer.createdAt.addingTimeInterval(3600)
        let engine = FakeTranscriptionEngine(transcript: newer)
        let coordinator = transcription(library, reviewer: reviewer, engine: engine)
        coordinator.start(id, engineID: "test.fake", options: TranscriptionOptions(keyterms: ["camille", "Earfox"]))
        try await waitUntil { !coordinator.isRunning(id) }

        #expect(library.store.cachedRawTranscript(for: id)?.createdAt == newer.createdAt)
        #expect(!library.hasReviewFile(id))
        #expect(library.archivedReviews(id).count == 1)
        #expect(library.store.cachedReview(for: id) == nil)
        // Relecture automatique coupée : rien ne repart.
        #expect(reviewer.state(for: id) == .idle)
        // Mots clés choisis d'abord, puis le glossaire (plus récent d'abord), sans doublon.
        #expect(engine.receivedKeyterms == ["camille", "Earfox", "ElevenLabs"])
    }

    @Test("Retranscription avec relecture automatique : relue aussitôt, sur la nouvelle version")
    func retranscriptionStartsReview() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        let client = FakeLLMClient(responses: [Self.camilleJSON])
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: services(client, autoRun: true))
        #expect(reviewer.runsAutomatically)

        var newer = Self.transcript
        newer.createdAt = newer.createdAt.addingTimeInterval(3600)
        let coordinator = transcription(library, reviewer: reviewer, engine: FakeTranscriptionEngine(transcript: newer))
        coordinator.start(id, engineID: "test.fake")
        try await waitUntil { !coordinator.isRunning(id) && library.store.cachedReview(for: id) != nil }
        try await waitUntil { !reviewer.state(for: id).isRunning }
        #expect(library.store.cachedReview(for: id)?.transcriptCreatedAt == newer.createdAt)
        #expect(client.requests.count == 1)
    }

    @Test("Mots clés : limite du moteur et doublons")
    func keytermsMerge() {
        let merged = TranscriptionCoordinator.mergedKeyterms(["Chloé", " "], glossary: ["chloe", "Scribe", "Camille"], limit: 2)
        #expect(merged == ["Chloé", "Scribe"])
        #expect(TranscriptionCoordinator.keytermLimit(EngineRegistry.scribeID) == 1000)
        #expect(TranscriptionCoordinator.keytermLimit(EngineRegistry.localWhisperID) == 25)
    }
}

/// Faux moteur de transcription : renvoie la transcription donnée et garde les mots clés reçus.
nonisolated final class FakeTranscriptionEngine: TranscriptionEngine, @unchecked Sendable {
    let id = "test.fake"
    let displayName = "Faux moteur"
    let transcript: Transcript
    private let lock = NSLock()
    private var keyterms: [String] = []

    init(transcript: Transcript) { self.transcript = transcript }

    var receivedKeyterms: [String] { lock.withLock { keyterms } }

    func transcribe(
        audioURL: URL,
        options: TranscriptionOptions,
        progress: @escaping @Sendable (TranscriptionProgress) -> Void
    ) async throws -> Transcript {
        lock.withLock { keyterms = options.keyterms }
        return transcript
    }
}
