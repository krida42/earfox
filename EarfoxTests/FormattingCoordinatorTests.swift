import Foundation
import Testing
@testable import Earfox

/// `formatted.json` : aller-retour, archivage, fichier illisible.
@Suite("Mise en forme : stockage")
@MainActor
struct FormattingStoreTests {
    typealias F = FormattingFixtures

    nonisolated static let transcript = F.transcript([
        ("S1", "Euh | bonjour je pense euh | que c'est prêt (rires)"),
        ("S2", "mmh"),
        ("S1", "on se voit demain […] voilà"),
    ])

    func formatted(_ transcript: Transcript = Self.transcript) async throws -> FormattedTranscript {
        let client = FormattingFakeLLM { turn in turn.text.capitalized + "." }
        var engine = FormattingEngine(client: client, options: FormattingOptions(removeLexicalTics: true))
        engine.retryDelay = .zero
        return try await engine.format(transcript: transcript, review: nil, createdAt: F.createdAt)
    }

    @Test("Aller-retour : identique après lecture")
    func roundTrip() async throws {
        let library = FormattingTestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        let store = FormattingStore(library: library.store)
        let original = try await formatted()
        #expect(original.turns.contains { $0.tokens.contains(where: \.ellipsis) })

        try await store.save(original, for: id)
        #expect(library.formattedFileExists(id))
        let loaded = try #require(await store.load(for: id, transcript: Self.transcript))
        #expect(loaded == original)
        #expect(loaded.options.removeLexicalTics)
        #expect(store.archivedFiles(for: id).isEmpty)
    }

    @Test("Transcription brute changée : mise en forme archivée, jamais supprimée")
    func archivedWhenTranscriptChanges() async throws {
        let library = FormattingTestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        let store = FormattingStore(library: library.store)
        try await store.save(try await formatted(), for: id)

        let newer = F.transcript([("S1", "une autre transcription")], createdAt: F.createdAt.addingTimeInterval(120))
        try library.store.saveRawTranscript(newer, for: id)
        #expect(await store.load(for: id, transcript: newer) == nil)
        #expect(!library.formattedFileExists(id))
        #expect(store.archivedFiles(for: id).count == 1)
    }

    @Test("Fichier illisible : archivé, pas écrasé en silence")
    func unreadableArchived() async throws {
        let library = FormattingTestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        let store = FormattingStore(library: library.store)
        try Data("pas du JSON".utf8).write(to: store.fileURL(for: id))
        #expect(await store.load(for: id, transcript: Self.transcript) == nil)
        #expect(store.archivedFiles(for: id).count == 1)
        #expect(!store.hasFile(for: id))
    }

    @Test("Jetons compacts : valeurs par défaut non écrites, relues par défaut")
    func compactTokens() throws {
        let kept = FormattedToken(text: "bonjour", sourceIndices: [0], start: 0, end: 0.3)
        let json = String(decoding: try JSONEncoder().encode(kept), as: UTF8.self)
        #expect(!json.contains("removed"))
        #expect(!json.contains("kind"))
        let minimal = #"{"text":"euh","sourceIndices":[2],"start":1,"end":1.2,"removed":true,"removalReason":"filler","ellipsis":true}"#
        let decoded = try JSONDecoder().decode(FormattedToken.self, from: Data(minimal.utf8))
        #expect(decoded.removed && decoded.ellipsis && decoded.kind == .word && !decoded.paragraphBreakBefore)
        #expect(decoded.removalReason == .filler)
    }
}

/// Coordinateur : lancement, repli sans LLM, annulation, péremption, chargement.
@Suite("Mise en forme : coordinateur")
@MainActor
struct FormattingCoordinatorTests {
    typealias F = FormattingFixtures

    nonisolated static let transcript = F.transcript([
        ("S1", "bonjour euh je pense que c'est prêt"),
        ("S2", "mmh"),
    ])

    nonisolated static let speakers = [Speaker(id: "S1", name: "Julie", colorIndex: 0), Speaker(id: "S2", name: "Marc", colorIndex: 1)]

    nonisolated static let claude = LLMModel(provider: .anthropic, modelID: "claude-test", displayName: "Claude test", detail: "")

    func services(_ client: FormattingFakeLLM?) -> FormattingServices {
        var services = FormattingServices()
        services.selectedModel = { client?.model ?? Self.claude }
        services.hasKey = { _ in client != nil }
        services.apiKey = { _ in client == nil ? nil : "cle-de-test" }
        services.makeClient = { model, _ in client ?? FormattingFakeLLM(model: model) { _, _ in "" } }
        services.options = { FormattingOptions() }
        services.retryDelay = .zero
        return services
    }

    func run(_ coordinator: FormattingCoordinator, _ id: UUID) async throws {
        coordinator.start(id)
        try await waitUntilFormatting { !coordinator.state(for: id).isRunning }
    }

    @Test("Sans clé : règles fixes seules, enregistrées, avec la raison")
    func withoutKey() async throws {
        let library = FormattingTestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript, speakers: Self.speakers)
        let coordinator = FormattingCoordinator(library: library.store, services: services(nil))
        #expect(!coordinator.isLLMReady)

        try await run(coordinator, id)
        #expect(coordinator.state(for: id) == .idle)
        let formatted = try #require(coordinator.formatted(for: id))
        #expect(formatted.turns.allSatisfy { $0.status == .rulesOnly })
        #expect(formatted.modelID == nil)
        #expect(formatted.llmIssue == LLMError.missingAPIKey(.anthropic).localizedDescription)
        #expect(library.formattedFileExists(id))
        #expect(coordinator.cleanText(for: id) == "Julie\nbonjour je pense que c'est prêt\n\nMarc\nmmh")
        #expect(coordinator.reviewedText(for: id) == "Julie\nbonjour euh je pense que c'est prêt\n\nMarc\nmmh")
    }

    @Test("Avec le LLM : ponctuation enregistrée, modèle de la relecture")
    func withLLM() async throws {
        let library = FormattingTestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript, speakers: Self.speakers)
        let client = FormattingFakeLLM { turn in turn.number == 1 ? "Bonjour, je pense que c'est prêt." : "Mmh." }
        let coordinator = FormattingCoordinator(library: library.store, services: services(client))
        #expect(coordinator.isLLMReady)
        #expect(coordinator.rulesPreview(for: id)?.turns.allSatisfy { $0.status == .rulesOnly } == true)

        try await run(coordinator, id)
        #expect(coordinator.state(for: id) == .idle)
        let formatted = try #require(coordinator.formatted(for: id))
        #expect(formatted.turns.allSatisfy { $0.status == .punctuated })
        #expect(formatted.modelID == client.model.id)
        #expect(formatted.llmIssue == nil)
        #expect(coordinator.cleanText(for: id) == "Julie\nBonjour, je pense que c'est prêt.\n\nMarc\nMmh.")

        // Relue depuis le disque par une autre bibliothèque et un autre coordinateur : identique.
        let reopened = LibraryStore(rootURL: library.store.rootURL)
        let other = FormattingCoordinator(library: reopened, services: services(nil))
        let loaded = try #require(await other.load(id))
        #expect(loaded.turns == formatted.turns)
    }

    @Test("Échec du LLM : pas d'échec, règles fixes enregistrées avec la raison")
    func llmFailure() async throws {
        let library = FormattingTestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript, speakers: Self.speakers)
        let client = FormattingFakeLLM { _, _ in throw LLMError.unavailable(.openAI) }
        let coordinator = FormattingCoordinator(library: library.store, services: services(client))
        try await run(coordinator, id)
        #expect(coordinator.state(for: id) == .idle)
        let formatted = try #require(coordinator.formatted(for: id))
        #expect(formatted.turns.allSatisfy { $0.status == .rulesOnly })
        #expect(formatted.llmIssue == LLMError.unavailable(.openAI).localizedDescription)
        #expect(coordinator.cleanText(for: id) == "Julie\nbonjour je pense que c'est prêt\n\nMarc\nmmh")
    }

    @Test("Annulation : rien d'enregistré, état au repos")
    func cancel() async throws {
        let library = FormattingTestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        let gate = FormattingGate()
        let client = FormattingFakeLLM { _, _ in
            try await gate.wait()
            return "[1]\nBonjour."
        }
        let coordinator = FormattingCoordinator(library: library.store, services: services(client))
        coordinator.start(id)
        try await waitUntilFormatting { !client.requests.isEmpty }
        coordinator.cancel(id)
        #expect(coordinator.state(for: id) == .idle)
        gate.open()
        try await Task.sleep(for: .milliseconds(100))
        #expect(coordinator.formatted(for: id) == nil)
        #expect(!library.formattedFileExists(id))
    }

    @Test("Décision de relecture changée : tour à mettre à jour, sans erreur")
    func staleness() async throws {
        let library = FormattingTestLibrary()
        defer { library.cleanUp() }
        let review = Review(modelID: "test", modelName: "Test", transcriptCreatedAt: Self.transcript.createdAt, items: [])
        let id = try library.addRecording(transcript: Self.transcript, review: review, speakers: Self.speakers)
        let client = FormattingFakeLLM { turn in turn.text.uppercased() }
        let coordinator = FormattingCoordinator(library: library.store, services: services(client))
        try await run(coordinator, id)
        #expect(coordinator.formatted(for: id)?.needsUpdate == false)

        // L'utilisateur corrige « prêt » en « prête » dans la relecture.
        let segment = Self.transcript.segments[0].id
        var changed = review
        changed.items = [ReviewItem(level: .suggestion, segmentID: segment, wordRange: 6..<7, original: "prêt", replacement: "prête", reason: "", decision: .accepted)]
        try library.store.saveReview(changed, for: id)

        let stale = try #require(coordinator.formatted(for: id))
        #expect(stale.turns.map(\.status) == [.outdated, .punctuated])
        #expect(stale.needsUpdate)
        // Les mots inchangés gardent la forme du LLM (tout en majuscules), le mot changé celle de la relecture.
        #expect(F.cleanText(stale.turns[0]) == "BONJOUR JE PENSE QUE C'EST prête")
        #expect(coordinator.state(for: id) == .idle)

        // Relancer remet tout à jour.
        try await run(coordinator, id)
        let updated = try #require(coordinator.formatted(for: id))
        #expect(!updated.needsUpdate)
        #expect(F.cleanText(updated.turns[0]) == "BONJOUR JE PENSE QUE C'EST PRÊTE")
    }

    @Test("Sans transcription : échec clair, aucun appel")
    func noTranscript() async throws {
        let library = FormattingTestLibrary()
        defer { library.cleanUp() }
        let empty = F.transcript([("S1", "[…]")])
        let id = try library.addRecording(transcript: empty)
        let client = FormattingFakeLLM { turn in turn.text }
        let coordinator = FormattingCoordinator(library: library.store, services: services(client))
        try await run(coordinator, id)
        #expect(coordinator.state(for: id) == .failed(FormattingError.emptyTranscript.localizedDescription))
        #expect(client.requests.isEmpty)
        #expect(!library.formattedFileExists(id))
    }

    @Test("Nouvelle transcription : mise en forme archivée")
    func transcriptChange() async throws {
        let library = FormattingTestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        let coordinator = FormattingCoordinator(library: library.store, services: services(nil))
        try await run(coordinator, id)
        #expect(coordinator.formatted(for: id) != nil)

        let newer = F.transcript([("S1", "autre chose")], createdAt: F.createdAt.addingTimeInterval(120))
        try library.store.saveRawTranscript(newer, for: id)
        // Sans prévenir : la mise en forme ne vaut plus, elle n'est plus donnée…
        #expect(coordinator.formatted(for: id) == nil)
        // … et le prochain chargement l'archive.
        #expect(await coordinator.load(id) == nil)
        #expect(!library.formattedFileExists(id))
        #expect(coordinator.store.archivedFiles(for: id).count == 1)

        // En prévenant : archivée tout de suite.
        try await run(coordinator, id)
        #expect(library.formattedFileExists(id))
        coordinator.transcriptDidChange(id)
        #expect(!library.formattedFileExists(id))
        #expect(coordinator.store.archivedFiles(for: id).count == 2)
        #expect(coordinator.formatted(for: id) == nil)
    }
}
