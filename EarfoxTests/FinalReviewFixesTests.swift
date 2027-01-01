import Foundation
import Security
import Testing
@testable import Earfox

// Corrections de la relecture finale (2026-12-15) : quitter pendant un travail payé, retranscrire sans perdre ses
// décisions, appel aux deux pistes vides, clé lue hors du fil principal, écho noté, modèle retiré, récupération
// après un plantage, transcriptions payées retrouvées, clés masquées. Faux moteurs, bibliothèque temporaire :
// aucun vrai moteur, aucun réseau, aucun accès au Trousseau.

@MainActor
private enum Fixes {
    static func coordinator(
        _ library: TestLibrary,
        engine: TrackFakeEngine? = nil,
        engines: EngineRegistry? = nil,
        reviewer: ReviewCoordinator? = nil
    ) -> TranscriptionCoordinator {
        let registry = engines ?? EngineRegistry(models: models(library))
        if let engine {
            return TranscriptionCoordinator(
                store: library.store, engines: registry, reviewer: reviewer,
                engineFactory: { _ in engine }, userFirstName: { nil }, speechEstimate: { _ in nil }
            )
        }
        return TranscriptionCoordinator(
            store: library.store, engines: registry, reviewer: reviewer, userFirstName: { nil }, speechEstimate: { _ in nil }
        )
    }

    static func models(_ library: TestLibrary) -> LocalModelManager {
        LocalModelManager(
            root: library.root.appending(path: "Models", directoryHint: .isDirectory),
            defaults: UserDefaults(suiteName: "earfox-fixes-tests-\(UUID().uuidString)")!
        )
    }

    static func run(_ coordinator: TranscriptionCoordinator, _ id: UUID, engineID: String = "test.tracks", options: TranscriptionOptions = .init()) async throws {
        coordinator.start(id, engineID: engineID, options: options)
        try await waitUntil { !coordinator.isRunning(id) }
    }

    /// Appel avec ses pistes (fichiers factices : le faux moteur ne les lit pas).
    static func addCall(_ library: TestLibrary) throws -> UUID {
        let recording = Recording(title: "Appel", origin: .call, audioFileName: RecordingFiles.mix)
        let folder = library.store.folderURL(for: recording.id)
        try FileManager.default.createDirectory(at: folder.appending(path: RecordingFiles.tracksFolder), withIntermediateDirectories: true)
        try Data("m4a".utf8).write(to: folder.appending(path: RecordingFiles.mix))
        for track in RecordingTrack.allCases {
            try Data("m4a".utf8).write(to: library.store.trackURL(track, for: recording.id))
        }
        library.store.update(recording)
        library.store.reload()
        return recording.id
    }

    static func transcript(_ text: String, from start: TimeInterval = 0, engineID: String = "test.tracks", createdAt: Date = .now) -> Transcript {
        Transcript(
            engineID: engineID, engineName: "Faux moteur", languageCode: "fr", createdAt: createdAt,
            segments: [CallTestData.segment("S1", text, from: start)]
        )
    }

    static func markersOnly(engineID: String = "test.tracks") -> Transcript {
        Transcript(
            engineID: engineID, engineName: "Faux moteur", languageCode: "fr",
            segments: [TranscriptSegment(speakerID: "S1", words: [.untranscribed(start: 3, end: 16)])]
        )
    }

    static func write(_ transcript: Transcript, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(transcript).write(to: url)
    }

    static func read(_ url: URL) throws -> Transcript {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Transcript.self, from: Data(contentsOf: url))
    }

    static func files(_ library: TestLibrary, _ id: UUID, prefix: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: library.store.folderURL(for: id).path)) ?? [])
            .filter { $0.hasPrefix(prefix) }
    }
}

// MARK: - 1. Quitter pendant un travail en cours

@Suite("Quitter : travail en cours signalé")
@MainActor
struct QuitWarningTests {
    @Test("Rien en cours : pas d'alerte ; transcription en ligne : « Une transcription est en cours », résultat facturé")
    func warningText() {
        #expect(QuitWarning.make(PendingWork()) == nil)
        let online = QuitWarning.make(PendingWork(transcriptions: 1, onlineTranscriptions: 1))
        #expect(online?.title == String(localized: "Une transcription est en cours"))
        #expect(PendingWork(transcriptions: 1, onlineTranscriptions: 1).isPaid)
        let count = 2
        let local = QuitWarning.make(PendingWork(transcriptions: count))
        #expect(local?.title == String(localized: "\(count) transcriptions sont en cours"))
        #expect(!PendingWork(transcriptions: count).isPaid)
        // Le message dit si le résultat est peut-être déjà facturé.
        #expect(local?.message != online?.message)
        #expect(QuitWarning.make(PendingWork(reviews: 1, onlineReviews: 1))?.title == String(localized: "Une relecture est en cours"))
        #expect(QuitWarning.make(PendingWork(formattings: 1))?.title == String(localized: "Une mise en forme est en cours"))
    }

    @Test("État réel des coordinateurs : transcription en ligne et relecture en cours comptées, puis plus rien")
    func currentWork() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: nil)
        let gate = TestGate()
        let engine = TrackFakeEngine(replies: ["audio.m4a": .transcript(Fixes.transcript("bonjour à tous"))], gates: ["audio.m4a": gate])
        let transcriber = Fixes.coordinator(library, engine: engine)
        transcriber.start(id, engineID: EngineRegistry.scribeID)
        try await waitUntil { engine.receivedFiles.count == 1 }
        #expect(transcriber.isRunningOnline(id))

        let reviewed = try library.addRecording(transcript: TestTranscripts.make([("S1", "bonjour Camile")]))
        let reviewGate = TestGate()
        var services = ReviewServices()
        services.selectedModel = { TestModels.gpt }
        services.hasKey = { _ in true }
        services.apiKey = { _ in "cle-de-test" }
        services.makeClient = { _, _ in FakeLLMClient { _, _ in try await reviewGate.wait(); return reviewJSON([]) } }
        services.autoRun = { false }
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: services)
        reviewer.start(reviewed)

        let work = PendingWork.current(transcriber: transcriber, reviewer: reviewer, formatter: nil)
        #expect(work == PendingWork(transcriptions: 1, onlineTranscriptions: 1, reviews: 1, onlineReviews: 1))
        #expect(QuitWarning.make(work)?.title == String(localized: "Une transcription est en cours"))

        gate.open()
        reviewGate.open()
        try await waitUntil { !transcriber.isRunning(id) && !reviewer.state(for: reviewed).isRunning }
        #expect(PendingWork.current(transcriber: transcriber, reviewer: reviewer, formatter: nil).isEmpty)

        // En local : pas facturé.
        let local = try library.addRecording(transcript: nil)
        let localGate = TestGate()
        let localEngine = TrackFakeEngine(replies: ["audio.m4a": .transcript(Fixes.transcript("salut"))], gates: ["audio.m4a": localGate])
        let localTranscriber = Fixes.coordinator(library, engine: localEngine)
        localTranscriber.start(local, engineID: EngineRegistry.localWhisperID)
        try await waitUntil { localEngine.receivedFiles.count == 1 }
        #expect(!localTranscriber.isRunningOnline(local))
        #expect(!PendingWork.current(transcriber: localTranscriber, reviewer: nil, formatter: nil).isPaid)
        localGate.open()
        try await waitUntil { !localTranscriber.isRunning(local) }
    }
}

// MARK: - 2. Retranscrire : avertir, reprendre les décisions sûres

@Suite("Retranscription : décisions de relecture")
@MainActor
struct RetranscriptionDecisionTests {
    static let old = Transcript(
        engineID: "test.tracks", engineName: "Faux moteur", languageCode: "fr",
        createdAt: Date(timeIntervalSince1970: 1_800_000_000),
        segments: [
            CallTestData.segment("S1", "bonjour je suis Camile de chez Eleven Lab", from: 0),
            CallTestData.segment("S2", "enchanté moi c'est Jule", from: 5),
            CallTestData.segment("S1", "oui oui", from: 9),
        ]
    )

    /// Nouvelle version : découpée autrement, « Jule » est devenu « Jules », le reste est identique.
    static let new = Transcript(
        engineID: "test.tracks", engineName: "Faux moteur", languageCode: "fr",
        createdAt: Date(timeIntervalSince1970: 1_800_003_600),
        segments: [
            CallTestData.segment("S1", "bonjour je suis Camile", from: 0),
            CallTestData.segment("S1", "de chez Eleven Lab", from: 1.6),
            CallTestData.segment("S2", "enchanté moi c'est Jules", from: 5),
            CallTestData.segment("S1", "oui oui", from: 9),
        ]
    )

    static func item(_ segment: Int, _ range: Range<Int>, _ original: String, _ replacement: String, _ decision: ReviewItem.Decision, in transcript: Transcript = old) -> ReviewItem {
        ReviewItem(
            level: .suggestion, segmentID: transcript.segments[segment].id, wordRange: range,
            original: original, replacement: replacement, reason: "nom propre", decision: decision,
            decidedAt: decision == .pending ? nil : .now
        )
    }

    static var review: Review {
        Review(
            modelID: "openAI/gpt-test", modelName: "GPT test", transcriptCreatedAt: old.createdAt,
            items: [
                item(0, 3..<4, "Camile", "Camille", .accepted),
                item(0, 6..<8, "Eleven Lab", "ElevenLabs", .edited),
                item(1, 3..<4, "Jule", "Jules", .accepted),     // le mot a changé : pas repris
                item(2, 0..<1, "oui", "ouais", .rejected),       // deux « oui » côte à côte : ambigu, pas repris
                item(1, 0..<1, "enchanté", "Enchanté", .pending), // en attente : pas repris
            ]
        )
    }

    @Test("Seules les décisions sur un texte identique, au même moment et à un seul endroit sont reprises")
    func carriesSafeDecisionsOnly() throws {
        var review = Self.review
        review.items[1].userText = "ElevenLabs"
        let carried = ReviewDecisionCarryOver.carriedItems(from: review, previous: Self.old, to: Self.new)
        #expect(carried.map(\.original) == ["Camile", "Eleven Lab"])
        #expect(carried[0].segmentID == Self.new.segments[0].id && carried[0].wordRange == 3..<4)
        #expect(carried[1].segmentID == Self.new.segments[1].id && carried[1].wordRange == 2..<4)
        #expect(carried[1].decision == .edited && carried[1].userText == "ElevenLabs")

        // Le même texte décalé de plus d'une seconde n'est pas repris.
        var shifted = Self.new
        shifted.segments[0] = CallTestData.segment("S1", "bonjour je suis Camile", from: 1.5)
        #expect(!ReviewDecisionCarryOver.carriedItems(from: review, previous: Self.old, to: shifted).contains { $0.original == "Camile" })

        let full = try #require(ReviewDecisionCarryOver.review(from: review, previous: Self.old, to: Self.new))
        #expect(full.matches(Self.new))
        #expect(full.unreviewedSegmentIDs == Self.new.segments.map(\.id))
        #expect(full.items.count == 2)
        // Rien de repris : pas de relecture.
        let undecided = Review(modelID: "m", modelName: "m", transcriptCreatedAt: Self.old.createdAt, items: [Self.item(0, 3..<4, "Camile", "Camille", .pending)])
        #expect(ReviewDecisionCarryOver.review(from: undecided, previous: Self.old, to: Self.new) == nil)
    }

    @Test("Retranscription : relecture archivée, décisions sûres reprises sur la nouvelle version")
    func retranscriptionCarriesDecisions() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.old)
        try library.store.saveReview(Self.review, for: id)

        let engine = TrackFakeEngine(replies: ["audio.m4a": .transcript(Self.new)])
        try await Fixes.run(Fixes.coordinator(library, engine: engine), id)

        #expect(library.store.cachedRawTranscript(for: id)?.createdAt == Self.new.createdAt)
        #expect(library.archivedReviews(id).count == 1)
        let carried = try #require(await library.store.loadReview(for: id))
        #expect(carried.matches(Self.new))
        #expect(carried.items.map(\.original) == ["Camile", "Eleven Lab"])
        #expect(carried.items.allSatisfy { item in Self.new.segments.contains { $0.id == item.segmentID } })
        #expect(carried.isPartial)
        // Relu depuis le disque, la relecture reprise vaut toujours pour la nouvelle version.
        let reopened = LibraryStore(rootURL: library.store.rootURL)
        let transcript = try #require(await reopened.loadRawTranscript(for: id))
        #expect(await reopened.loadReview(for: id)?.matches(transcript) == true)
    }

    @Test("Avertissement de la feuille : décisions, relecture et mise en forme mises de côté")
    func warningText() {
        #expect(RetranscribeWarning.text(decisions: 0, hasReview: false, hasFormatting: false) == nil)
        let count = 3
        let many = RetranscribeWarning.text(decisions: count, hasReview: true, hasFormatting: true)
        #expect(many?.hasPrefix(String(localized: "Tes \(count) décisions de relecture et la mise en forme seront mises de côté (gardées dans le dossier).")) == true)
        #expect(RetranscribeWarning.text(decisions: 1, hasReview: true, hasFormatting: false)?.contains(String(localized: "Ta décision de relecture")) == true)
        #expect(RetranscribeWarning.text(decisions: 0, hasReview: true, hasFormatting: true) == String(localized: "La relecture et la mise en forme seront mises de côté (gardées dans le dossier)."))
        #expect(RetranscribeWarning.text(decisions: 0, hasReview: false, hasFormatting: true) == String(localized: "La mise en forme sera mise de côté (gardée dans le dossier)."))
    }
}

// MARK: - 3. Pistes vides, passages non transcrits

@Suite("Appel vide et passages non transcrits")
@MainActor
struct EmptyTracksTests {
    @Test("Appel aux deux pistes vides : un nouvel essai avec le même moteur les retranscrit")
    func emptyCallIsRetryable() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try Fixes.addCall(library)
        let silent = TrackFakeEngine(replies: ["mic.m4a": .failure(.emptyTranscript), "system.m4a": .failure(.emptyTranscript)])
        try await Fixes.run(Fixes.coordinator(library, engine: silent), id, options: TranscriptionOptions(languageCode: "fr"))
        #expect(library.store.recording(id)?.status == .failed)

        let retry = TrackFakeEngine(replies: [
            "mic.m4a": .transcript(Fixes.transcript("salut c'est moi")),
            "system.m4a": .transcript(Fixes.transcript("bonjour", from: 2)),
        ])
        try await Fixes.run(Fixes.coordinator(library, engine: retry), id, options: TranscriptionOptions(languageCode: "fr"))
        #expect(Set(retry.receivedFiles) == ["mic.m4a", "system.m4a"])
        #expect(library.store.recording(id)?.status == .transcribed)
        #expect(TranscriptionCoordinator.allEmpty([Transcript(engineID: "e", engineName: "e", languageCode: nil, segments: [])]))
        #expect(!TranscriptionCoordinator.allEmpty([Fixes.markersOnly()]))
        #expect(!TranscriptionCoordinator.allEmpty([]))
    }

    @Test("Seulement des passages non transcrits : gardés (pas d'échec global), pas de relecture automatique")
    func markersOnlyAreKept() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        var services = ReviewServices()
        services.selectedModel = { TestModels.gpt }
        services.hasKey = { _ in true }
        services.apiKey = { _ in "cle" }
        services.makeClient = { _, _ in FakeLLMClient(responses: [reviewJSON([])]) }
        services.autoRun = { true }
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: services)

        let single = try library.addRecording(transcript: nil)
        let engine = TrackFakeEngine(replies: ["audio.m4a": .transcript(Fixes.markersOnly())])
        try await Fixes.run(Fixes.coordinator(library, engine: engine, reviewer: reviewer), single)
        let recording = try #require(library.store.recording(single))
        #expect(recording.status == .transcribed)
        #expect(recording.lastError == nil)
        #expect(library.store.cachedRawTranscript(for: single)?.untranscribedPassages.count == 1)
        #expect(reviewer.state(for: single) == .idle)

        // Appel : les repères des deux pistes sont gardés.
        let call = try Fixes.addCall(library)
        let callEngine = TrackFakeEngine(replies: ["mic.m4a": .transcript(Fixes.markersOnly()), "system.m4a": .failure(.emptyTranscript)])
        try await Fixes.run(Fixes.coordinator(library, engine: callEngine), call, options: TranscriptionOptions(languageCode: "fr"))
        #expect(library.store.recording(call)?.status == .transcribed)
        #expect(library.store.cachedRawTranscript(for: call)?.untranscribedPassages.count == 1)
    }
}

// MARK: - 4. Clé du moteur de transcription

@Suite("Clé du moteur : lue dans la tâche, refus du Trousseau dit tel quel")
@MainActor
struct EngineKeyTests {
    @Test("Accès refusé : APIKeyError (pas « ajoute ta clé ») ; clé absente : « ajoute ta clé »")
    func keyErrors() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let refused = EngineRegistry(models: Fixes.models(library), loadKey: { provider in
            throw APIKeyError.unreadable(provider, errSecUserCanceled)
        })
        await #expect(throws: APIKeyError.unreadable(.elevenLabs, errSecUserCanceled)) {
            _ = try await refused.makeEngine(EngineRegistry.scribeID)
        }
        let missing = EngineRegistry(models: Fixes.models(library), loadKey: { _ in nil })
        do {
            _ = try await missing.makeEngine(EngineRegistry.openAIID)
            Issue.record("une erreur était attendue")
        } catch TranscriptionError.missingAPIKey(let provider) {
            #expect(provider == .openAI)
        }

        // Par le coordinateur : le message enregistré est celui du Trousseau.
        let id = try library.addRecording(transcript: nil)
        try await Fixes.run(Fixes.coordinator(library, engines: refused), id, engineID: EngineRegistry.scribeID)
        let recording = try #require(library.store.recording(id))
        #expect(recording.status == .failed)
        #expect(recording.lastError == APIKeyError.unreadable(.elevenLabs, errSecUserCanceled).localizedDescription)
        #expect(recording.lastError != TranscriptionError.missingAPIKey(.elevenLabs).localizedDescription)
    }
}

// MARK: - 5. Écho retiré : noté

@Suite("Écho retiré : noté dans recording.json")
@MainActor
struct EchoRemovalTraceTests {
    static let call = EchoFilterTests.callSentences
    static let mic = [CallTestData.segment("S1", "Bonjour", from: 0)] + EchoFilterTests.echo(lag: 0.1)
        + [CallTestData.segment("S1", "parfait à demain", from: 13.5)]

    @Test("Fusion : nombre de mots retirés et un passage par phrase répétée")
    func mergeReportsRemoval() throws {
        let merged = CallTranscriptMerger.merge(microphone: Self.mic, system: Self.call)
        let removal = try #require(merged.echoRemoval)
        let repeated = Self.call.reduce(0) { $0 + $1.words.count }
        #expect(removal.count == repeated)
        #expect(removal.ranges.count == 3)
        #expect(abs(removal.ranges[0].lowerBound - 10.1) < 0.001)
        #expect(removal.ranges.allSatisfy { $0.upperBound > $0.lowerBound })
        // Sans écho : rien de noté.
        #expect(CallTranscriptMerger.merge(microphone: [CallTestData.segment("S1", "Bonjour", from: 0)], system: Self.call).echoRemoval == nil)
    }

    @Test("Transcription d'un appel : `recording.echoRemoval` écrit et relu du disque ; effacé par une retranscription sans écho")
    func storedInRecording() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try Fixes.addCall(library)
        let engine = TrackFakeEngine(replies: [
            "mic.m4a": .transcript(CallTestData.transcript(Self.mic)),
            "system.m4a": .transcript(CallTestData.transcript(Self.call)),
        ])
        try await Fixes.run(Fixes.coordinator(library, engine: engine), id, options: TranscriptionOptions(languageCode: "fr"))
        let removal = try #require(library.store.recording(id)?.echoRemoval)
        #expect(removal.count == 24)
        #expect(LibraryStore(rootURL: library.store.rootURL).recording(id)?.echoRemoval == removal)

        let clean = TrackFakeEngine(replies: [
            "mic.m4a": .transcript(CallTestData.transcript([CallTestData.segment("S1", "Bonjour", from: 0)])),
            "system.m4a": .transcript(CallTestData.transcript(Self.call)),
        ])
        try await Fixes.run(Fixes.coordinator(library, engine: clean), id, options: TranscriptionOptions(languageCode: "fr"))
        #expect(library.store.recording(id)?.echoRemoval == nil)
    }
}

// MARK: - 6. Modèle retiré du catalogue

@Suite("Modèle de relecture retiré du catalogue")
@MainActor
struct RetiredModelTests {
    @Test("Gardé tel quel, jamais prêt, jamais remplacé par Opus ; rien choisi : Opus")
    func retiredModelIsNeverReady() {
        let defaults = UserDefaults(suiteName: "earfox-retired-\(UUID().uuidString)")!
        #expect(ReviewSettings.selectedModel(in: defaults).id == LLMCatalog.defaultModelID)
        defaults.set("anthropic/claude-sonnet-5-5", forKey: ReviewSettings.modelKey)
        #expect(ReviewSettings.selectedModel(in: defaults).id == "anthropic/claude-sonnet-5-5")
        #expect(!ReviewSettings.selectedModel(in: defaults).isRetired)

        defaults.set("openAI/gpt-5.5", forKey: ReviewSettings.modelKey)
        let retired = ReviewSettings.selectedModel(in: defaults)
        #expect(retired.isRetired)
        #expect(retired.id == "openAI/gpt-5.5")
        #expect(retired.id != LLMCatalog.defaultModelID)
        // Même avec la clé : pas prêt, avec un message clair.
        let readiness = LLMCatalog.readiness(of: retired, hasKey: { _ in true })
        #expect(readiness == .retired)
        #expect(readiness.message == String(localized: "Ce modèle n'est plus proposé, choisis-en un autre dans Réglages › Relecture."))
    }

    @Test("Relecture avec un modèle retiré : échec clair, aucune demande envoyée, pas de relecture automatique")
    func reviewNeverSpends() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: TestTranscripts.make([("S1", "bonjour Camile")]))
        let client = FakeLLMClient(responses: [reviewJSON([])])
        var services = ReviewServices()
        services.selectedModel = { ReviewSettings.retiredModel(id: "anthropic/claude-opus-4-1") }
        services.hasKey = { _ in true }
        services.apiKey = { _ in "cle" }
        services.makeClient = { _, _ in client }
        services.autoRun = { true }
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: services)
        #expect(!reviewer.runsAutomatically)
        reviewer.start(id)
        try await waitUntil { !reviewer.state(for: id).isRunning }
        #expect(reviewer.state(for: id) == .failed(LLMReadiness.retired.message!))
        #expect(client.requests.isEmpty)
    }
}

// MARK: - 7. Récupération après un plantage (par la bibliothèque)

@Suite("Récupération : cas terminal sans bandeau, piste abîmée listée")
@MainActor
struct RecoveryListingTests {
    @Test("Capture sans son : rangée sans échec listé ; piste abîmée seule : listée à chaque lancement")
    func terminalAndDamaged() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let store = library.store
        let empty = store.folderURL(for: UUID())
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try CAFWriter(url: empty.appending(path: "mic.caf"), sampleRate: RecordingFiles.sampleRate).close()

        let damaged = store.folderURL(for: UUID())
        try FileManager.default.createDirectory(at: damaged, withIntermediateDirectories: true)
        try Data(repeating: 3, count: 500).write(to: damaged.appending(path: "mic.caf"))

        #expect(await store.recoverInterruptedCaptures(appVersion: "1.0 (1)").isEmpty)
        #expect(!FileManager.default.fileExists(atPath: empty.path))
        #expect(store.failedRecoveries.map(\.lastPathComponent) == [damaged.lastPathComponent])
        #expect(await store.recoverInterruptedCaptures(appVersion: "1.0 (1)").isEmpty)
        #expect(store.failedRecoveries.map(\.lastPathComponent) == [damaged.lastPathComponent])
    }
}

// MARK: - 8. Transcriptions payées retrouvées

@Suite("Transcription payée retrouvée : reprise au lieu de repayer")
@MainActor
struct OrphanTranscriptTests {
    @Test("Dossier non inscriptible : copie de secours (à côté de la bibliothèque) citée par l'erreur, reprise au nouvel essai")
    func rescueCopyIsReused() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: nil)
        // Dossier de l'enregistrement en lecture seule : la transcription ne peut pas y être écrite.
        let folder = library.store.folderURL(for: id)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }

        let paid = Fixes.transcript("bonjour à tous merci d'être là")
        let engine = TrackFakeEngine(replies: ["audio.m4a": .transcript(paid)])
        try await Fixes.run(Fixes.coordinator(library, engine: engine), id)
        let rescue = library.store.rescueCopyURL(for: id)
        #expect(rescue.path.hasPrefix(library.root.path))
        #expect(FileManager.default.fileExists(atPath: rescue.path))
        let failed = try #require(library.store.recording(id))
        #expect(failed.status == .failed)
        #expect(failed.lastError?.contains("Rescue") == true)
        #expect(failed.lastError?.contains(rescue.lastPathComponent) == true)
        #expect(await library.store.loadOrphanTranscript(for: id)?.source == .rescue)

        // Nouvel essai, même moteur : le service n'est pas rappelé.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        let retry = TrackFakeEngine(replies: ["audio.m4a": .failure(.http(status: 402, message: "ne doit pas être appelé"))])
        try await Fixes.run(Fixes.coordinator(library, engine: retry), id)
        #expect(retry.receivedFiles.isEmpty)
        #expect(library.store.recording(id)?.status == .transcribed)
        #expect(library.store.cachedRawTranscript(for: id)?.segments == paid.segments)
        #expect(!FileManager.default.fileExists(atPath: rescue.path))
        #expect(await library.store.loadOrphanTranscript(for: id) == nil)
    }

    @Test("transcript.raw.pending.json laissé par un plantage : repris avec le même moteur, archivé sinon")
    func pendingFileAfterCrash() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: nil)
        let orphan = Fixes.transcript("la réunion commence", engineID: "test.tracks", createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        try Fixes.write(orphan, to: library.store.pendingTranscriptURL(id))
        #expect(await library.store.loadOrphanTranscript(for: id)?.source == .pending)

        // Un autre moteur : appelé ; la transcription retrouvée est archivée, jamais écrasée.
        let other = TrackFakeEngine(replies: ["audio.m4a": .transcript(Fixes.transcript("autre chose", engineID: "autre.moteur"))])
        try await Fixes.run(Fixes.coordinator(library, engine: other), id, engineID: "autre.moteur")
        #expect(other.receivedFiles == ["audio.m4a"])
        let archives = Fixes.files(library, id, prefix: "transcript.raw-")
        #expect(archives.count == 1)
        let archived = try Fixes.read(library.store.folderURL(for: id).appending(path: try #require(archives.first)))
        #expect(archived.segments == orphan.segments)
        #expect(!FileManager.default.fileExists(atPath: library.store.pendingTranscriptURL(id).path))

        // Même moteur : reprise, sans appel.
        let second = try library.addRecording(transcript: nil)
        try Fixes.write(orphan, to: library.store.pendingTranscriptURL(second))
        let same = TrackFakeEngine(replies: [:])
        try await Fixes.run(Fixes.coordinator(library, engine: same), second)
        #expect(same.receivedFiles.isEmpty)
        #expect(library.store.cachedRawTranscript(for: second)?.segments == orphan.segments)
        #expect(Fixes.files(library, second, prefix: "transcript.raw-").isEmpty)
    }

    @Test("« Reprendre » : quel que soit le moteur ; plus ancienne que la transcription actuelle : ignorée")
    func resumeAndStaleness() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let current = Fixes.transcript("version actuelle", createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        let id = try library.addRecording(transcript: current)
        // Plus ancienne : pas proposée.
        try Fixes.write(Fixes.transcript("vieille", createdAt: Date(timeIntervalSince1970: 1_700_000_000)), to: library.store.pendingTranscriptURL(id))
        #expect(await library.store.loadOrphanTranscript(for: id) == nil)

        // Plus récente (retranscription payée, pas mise en place) : proposée, puis reprise.
        let newer = Fixes.transcript("version plus récente", engineID: EngineRegistry.scribeID, createdAt: Date(timeIntervalSince1970: 1_800_003_600))
        try Fixes.write(newer, to: library.store.pendingTranscriptURL(id))
        #expect(await library.store.loadOrphanTranscript(for: id)?.transcript.segments == newer.segments)
        let engine = TrackFakeEngine(replies: [:])
        let coordinator = Fixes.coordinator(library, engine: engine)
        coordinator.resumeOrphan(id)
        try await waitUntil { !coordinator.isRunning(id) }
        #expect(engine.receivedFiles.isEmpty)
        #expect(library.store.cachedRawTranscript(for: id)?.segments == newer.segments)
        #expect(library.store.recording(id)?.engineID == EngineRegistry.scribeID)
        #expect(Fixes.files(library, id, prefix: "transcript.raw-").count == 1)

        // Plus rien à reprendre : message clair.
        coordinator.resumeOrphan(id)
        try await waitUntil { !coordinator.isRunning(id) }
        #expect(library.store.recording(id)?.lastError == TranscriptionError.nothingToResume.localizedDescription)
    }

    @Test("Messages d'écriture : ils disent où la transcription est gardée")
    func saveErrorMessages() {
        let copy = URL(filePath: "/tmp/Earfox/Rescue/transcript-1.json")
        #expect(LibraryStore.TranscriptSaveError.rescued(reason: "disque plein", copy: copy).localizedDescription.contains(copy.path))
        let pending = URL(filePath: "/tmp/Earfox/Library/x/transcript.raw.pending.json")
        #expect(LibraryStore.TranscriptSaveError.pendingKept(reason: "x", file: pending).localizedDescription.contains("transcript.raw.pending.json"))
    }
}

// MARK: - 9. Clé masquée dans les erreurs des moteurs

@Suite("Erreurs des moteurs : clé masquée")
@MainActor
struct EngineErrorRedactionTests {
    @Test("TranscriptionError.redacting : la clé et les formes « sk-… » / « sk_… » disparaissent")
    func redacting() {
        let key = "sk_0123456789abcdef0123"
        let error = TranscriptionError.http(status: 400, message: "invalid key \(key)").redacting(apiKey: key)
        #expect(!error.localizedDescription.contains(key))
        #expect(!TranscriptionError.redact("bad sk-proj-abcdef123456", apiKey: "").contains("abcdef123456"))
        #expect(!TranscriptionError.redact("bad sk_abcdef123456", apiKey: "").contains("abcdef123456"))
    }

    @Test("Le coordinateur n'écrit jamais une clé dans recording.json")
    func coordinatorRedacts() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: nil)
        let engine = TrackFakeEngine(replies: ["audio.m4a": .failure(.http(status: 400, message: "clé sk-live-abcdef1234567 refusée"))])
        try await Fixes.run(Fixes.coordinator(library, engine: engine), id)
        let stored = try Data(contentsOf: library.store.folderURL(for: id).appending(path: "recording.json"))
        #expect(!String(decoding: stored, as: UTF8.self).contains("abcdef1234567"))
        #expect(library.store.recording(id)?.lastError?.contains("sk-•••") == true)
    }
}
