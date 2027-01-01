import AppKit
import Foundation
import Testing
@testable import Earfox

/// Mise en forme : rien de perdu ni de payé pour rien. « Mettre à jour » sans clé ou en échec garde la ponctuation
/// d'avant, « Réessayer » refait la même opération, la Corbeille arrête le LLM, une écriture annulée ne revient pas,
/// et le report de ponctuation respecte la casse de la relecture.
@Suite("Mise en forme : mises à jour sûres")
@MainActor
struct FormattingSafetyTests {
    typealias F = FormattingFixtures

    /// Le moteur n'a ni ponctuation ni majuscules ; « marc hello » est à trancher.
    nonisolated static let transcript = F.transcript([
        ("S1", "salut Julie"),
        ("S2", "avec plaisir euh marc hello m'a dit que la transcription marchait déjà en local c'est ça"),
    ])

    /// Ponctuation du faux LLM, pour chaque texte de tour reçu (mêmes mots, « Marc Hello » en majuscules).
    nonisolated static let punctuated = [
        "Salut Julie !",
        "Avec plaisir ! Marc Hello m'a dit que la transcription marchait déjà en local, c'est ça ?",
        "Avec plaisir ! Marc Hélou m'a dit que la transcription marchait déjà en local, c'est ça ?",
    ]

    nonisolated static func llm() -> FormattingFakeLLM {
        FormattingFakeLLM(transforming: { turn in
            punctuated.first { FormattingText.keys($0) == FormattingText.keys(turn.text) } ?? turn.text
        })
    }

    nonisolated static let itemID = UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!

    /// La question « marc hello » → « Marc Hélou », décidée ou non.
    nonisolated static func review(_ decision: ReviewItem.Decision = .pending) -> Review {
        let segment = transcript.segments[1]
        let start = segment.words.firstIndex { $0.text == "marc" }!
        let item = ReviewItem(
            id: itemID, level: .question, segmentID: segment.id, wordRange: start..<start + 2,
            original: "marc hello", replacement: "Marc Hélou", reason: "Nom propre inconnu.", decision: decision
        )
        return Review(modelID: "m", modelName: "M", transcriptCreatedAt: transcript.createdAt, items: [item])
    }

    nonisolated static func french(_ text: String) -> String {
        FormattingText.joinedForDisplay(text.split(separator: " ").map(String.init), french: true)
    }

    nonisolated static let expectedAfterDecision = french("Avec plaisir ! Marc Hélou m'a dit que la transcription marchait déjà en local, c'est ça ?")

    func formattedWithLLM() async throws -> FormattedTranscript {
        var engine = FormattingEngine(client: Self.llm())
        engine.retryDelay = .zero
        let formatted = try await engine.format(transcript: Self.transcript, review: Self.review(), createdAt: F.createdAt)
        #expect(formatted.turns.map(\.status) == [.punctuated, .punctuated])
        return formatted
    }

    /// Réglages du coordinateur, avec une clé qu'on peut retirer en cours de test.
    final class Key {
        var present = true
    }

    func services(_ client: FormattingFakeLLM, key: Key = Key()) -> FormattingServices {
        var services = FormattingServices()
        services.selectedModel = { client.model }
        services.hasKey = { _ in key.present }
        services.apiKey = { _ in key.present ? "cle-de-test" : nil }
        services.makeClient = { _, _ in client }
        services.options = { FormattingOptions() }
        services.retryDelay = .zero
        return services
    }

    // MARK: - 1. « Mettre à jour » sans clé ou en échec

    @Test("« marc hello » → « Marc Hélou », puis Mettre à jour sans clé : la ponctuation du LLM reste")
    func updateWithoutKeyKeepsPunctuation() async throws {
        let formatted = try await formattedWithLLM()
        let decided = Self.review(.accepted)
        let stale = try #require(formatted.reconciled(with: Self.transcript, review: decided))
        #expect(stale.turns[1].status == .outdated)
        #expect(F.cleanText(stale.turns[1]) == Self.expectedAfterDecision)

        // Mise à jour sans client : le tour à mettre à jour reprend sa mise en forme d'avant, telle quelle.
        let updated = try await FormattingEngine(client: nil).format(
            transcript: Self.transcript, review: decided, previous: formatted, createdAt: F.createdAt.addingTimeInterval(60)
        )
        #expect(updated.turns[1] == formatted.turns[1], "ancienne empreinte, `.punctuated`")
        #expect(updated.turns.map(\.status) == [.punctuated, .punctuated])
        #expect(updated.modelName == formatted.modelName)
        #expect(updated.reviewFingerprint == formatted.reviewFingerprint)

        // Réconciliée : toujours « à mettre à jour », avec la ponctuation reportée.
        let shown = try #require(updated.reconciled(with: Self.transcript, review: decided))
        #expect(shown.turns.map(\.status) == [.punctuated, .outdated])
        #expect(shown.needsUpdate)
        #expect(F.cleanText(shown.turns[1]) == Self.expectedAfterDecision)
        let reference = FormattingEngine.rulesOnly(transcript: Self.transcript, review: decided, options: FormattingOptions())
        #expect(wordDifferences(shown, reference: reference).isEmpty, "\(wordDifferences(shown, reference: reference))")
    }

    @Test("Mettre à jour quand le LLM échoue : le tour garde sa mise en forme d'avant")
    func updateWithFailingLLMKeepsPunctuation() async throws {
        let formatted = try await formattedWithLLM()
        let decided = Self.review(.accepted)
        let failing = FormattingFakeLLM { _, _ in throw LLMError.http(status: 503, message: "Service indisponible") }
        var engine = FormattingEngine(client: failing)
        engine.retryDelay = .zero
        let updated = try await engine.format(transcript: Self.transcript, review: decided, previous: formatted)
        #expect(!failing.requests.isEmpty)
        #expect(updated.llmIssue != nil)
        #expect(updated.turns[1] == formatted.turns[1])
        let shown = try #require(updated.reconciled(with: Self.transcript, review: decided))
        #expect(shown.turns[1].status == .outdated)
        #expect(F.cleanText(shown.turns[1]) == Self.expectedAfterDecision)
    }

    @Test("Avec le coordinateur : clé retirée après la décision, « Mettre à jour » n'est pas proposé et rien n'est perdu")
    func coordinatorUpdateWithoutKey() async throws {
        let library = FormattingTestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript, review: Self.review())
        let key = Key()
        let client = Self.llm()
        let formatter = FormattingCoordinator(library: library.store, services: services(client, key: key))
        formatter.start(id)
        try await waitUntilFormatting { !formatter.state(for: id).isRunning }
        #expect(formatter.formatted(for: id)?.turns.map(\.status) == [.punctuated, .punctuated])

        try library.store.saveReview(Self.review(.accepted), for: id)
        key.present = false
        formatter.keysRevision += 1
        #expect(!formatter.isLLMReady)
        let status = FormattingStatus(
            state: formatter.state(for: id), formatted: formatter.formatted(for: id),
            optionsChanged: false, readiness: formatter.llmReadiness
        )
        #expect(status.update == .outdatedTurns(1))
        #expect(!status.canUpdate, "sans modèle prêt, le bandeau dit ce qui manque au lieu de proposer la mise à jour")
        #expect(status.readinessIssue != nil)

        // Lancée quand même (ancienne version de l'interface) : la ponctuation du tour reste, enregistrée.
        let requests = client.requests.count
        formatter.update(id)
        try await waitUntilFormatting { !formatter.state(for: id).isRunning }
        #expect(client.requests.count == requests)
        let shown = try #require(formatter.formatted(for: id))
        #expect(shown.turns[1].status == .outdated)
        #expect(F.cleanText(shown.turns[1]) == Self.expectedAfterDecision)
        let reloaded = FormattingCoordinator(library: library.store, services: services(client, key: key))
        let fromDisk = try #require(await reloaded.load(id))
        #expect(F.cleanText(fromDisk.turns[1]) == Self.expectedAfterDecision)

        // Clé revenue : la mise à jour ne renvoie que ce tour, et il est ponctué.
        key.present = true
        formatter.keysRevision += 1
        formatter.update(id)
        try await waitUntilFormatting { !formatter.state(for: id).isRunning }
        let sent = FormattingFakeLLM.turns(in: try #require(client.requests.last).prompt)
        #expect(sent.map(\.number) == [2])
        #expect(formatter.formatted(for: id)?.turns.map(\.status) == [.punctuated, .punctuated])
    }

    // MARK: - 4. Report de ponctuation et casse de la relecture

    /// Jetons d'un tour, avec une proposition sur les mots `reviewed` (indices).
    static func tokens(_ text: String, reviewed: Set<Int>, texts: [String]? = nil) -> [FormattedToken] {
        var tokens = F.rules(text)
        for index in reviewed { tokens[index].reviewItemID = itemID }
        if let texts {
            for index in tokens.indices { tokens[index].text = texts[index] }
        }
        return tokens
    }

    @Test("Mot relu : son texte (casse comprise) est gardé, seule la ponctuation de bord vient d'avant")
    func reviewedWordKeepsItsCase() {
        // « écrire soi-même » n'a changé que la casse : « Iphone » (forme du LLM) → « iPhone ».
        let previous = Self.tokens("on parle de iphone demain", reviewed: [3], texts: ["On", "parle", "de", "Iphone,", "demain."])
        let rules = Self.tokens("on parle de iPhone demain", reviewed: [3])
        let carried = FormattingCarryOver.apply(from: previous, to: rules)
        #expect(carried.map(\.text) == ["On", "parle", "de", "iPhone,", "demain."])

        // En début de phrase : majuscule seulement pour un mot tout en minuscules.
        for (word, expected) in [("earfox", "Earfox"), ("EarFox", "EarFox"), ("iPhone", "iPhone")] {
            let before = Self.tokens("bonjour \(word) est prêt", reviewed: [1], texts: ["Bonjour.", "Earfox", "est", "prêt."])
            let after = Self.tokens("bonjour \(word) est prêt", reviewed: [1])
            #expect(FormattingCarryOver.apply(from: before, to: after).map(\.text) == ["Bonjour.", expected, "est", "prêt."], "\(word)")
        }

        // Le mot qui suit un passage changé et ouvre une phrase : « iPhone » reste tel quel.
        let previousGap = Self.tokens("oui alors iPhone demain", reviewed: [], texts: ["Oui,", "alors.", "iPhone", "demain."])
        let rulesGap = Self.tokens("oui ok iPhone demain", reviewed: [1])
        #expect(FormattingCarryOver.apply(from: previousGap, to: rulesGap).map(\.text) == ["Oui,", "ok.", "iPhone", "demain."])
    }

    @Test("Report de ponctuation au hasard : un mot relu garde sa casse, sauf la majuscule d'un début de phrase")
    func carryOverFuzz() {
        var random = SeededGenerator(seed: 42)
        let vocabulary = ["alors", "on", "va", "voir", "le", "budget", "iPhone", "macOS", "Paris", "demain", "?", "!", "euh", "chez", "EarFox"]
        let marks = ["", "", ",", ".", "?", "!", "…"]
        for _ in 0..<2_000 {
            let count = Int.random(in: 3...10, using: &random)
            let words = (0..<count).map { _ in vocabulary.randomElement(using: &random)! }
            var newWords = words
            let changed = Int.random(in: 0..<count, using: &random)
            let original = newWords[changed]
            if original != "?" && original != "!" {
                newWords[changed] = original == original.lowercased() ? FormattingText.capitalizingFirstLetter(original) : original.lowercased()
            }
            let reviewed: Set<Int> = [changed]
            var previous = Self.tokens(words.joined(separator: " "), reviewed: reviewed)
            for index in previous.indices where !previous[index].removed && !FormattingText.isPunctuationOnly(previous[index].text) {
                previous[index].text += marks.randomElement(using: &random)!
                if Bool.random(using: &random) { previous[index].text = FormattingText.capitalizingFirstLetter(previous[index].text) }
            }
            let rules = Self.tokens(newWords.joined(separator: " "), reviewed: reviewed)
            let carried = FormattingCarryOver.apply(from: previous, to: rules)
            #expect(carried.count == rules.count)
            for (token, rule) in zip(carried, rules) where rule.reviewItemID != nil && !rule.removed {
                let core = FormattingText.parts(of: token.text).core
                let expected = FormattingText.parts(of: rule.text).core
                let capitalized = expected == expected.lowercased() && core == FormattingText.capitalizingFirstLetter(String(expected))
                #expect(core == expected || capitalized, "« \(rule.text) » devenu « \(token.text) »")
            }
        }
    }

    // MARK: - 8. Réessayer

    /// `formatted.json` remplacé par un dossier non vide : l'écriture échoue.
    func blockWrites(_ library: FormattingTestLibrary, _ id: UUID) throws {
        let url = FormattingStore(library: library.store).fileURL(for: id)
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url.appending(path: "bloque"), withIntermediateDirectories: true)
    }

    func unblockWrites(_ library: FormattingTestLibrary, _ id: UUID) throws {
        try FileManager.default.removeItem(at: FormattingStore(library: library.store).fileURL(for: id))
    }

    @Test("Réessayer refait la même opération : mise en forme complète, ou mise à jour (sans repayer le reste)")
    func retryRepeatsTheFailedOperation() async throws {
        let library = FormattingTestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript, review: Self.review())
        let client = Self.llm()
        let formatter = FormattingCoordinator(library: library.store, services: services(client))

        // Première mise en forme : écriture impossible, message dans la ligne d'état.
        try blockWrites(library, id)
        formatter.start(id)
        try await waitUntilFormatting { !formatter.state(for: id).isRunning }
        guard case .failed = formatter.state(for: id) else {
            Issue.record("échec attendu")
            return
        }
        #expect(formatter.saveError(for: id) != nil)
        #expect(FormattingStatus(state: .idle, formatted: nil, optionsChanged: false, readiness: .ready,
                                 saveError: formatter.saveError(for: id)).failure != nil)
        #expect(client.requests.count == 1)

        // Réessayer : la même mise en forme complète (rien n'était enregistré).
        try unblockWrites(library, id)
        formatter.retry(id)
        try await waitUntilFormatting { !formatter.state(for: id).isRunning }
        #expect(formatter.state(for: id) == .idle)
        #expect(formatter.saveError(for: id) == nil)
        #expect(client.requests.count == 2)
        #expect(FormattingFakeLLM.turns(in: client.requests[1].prompt).map(\.number) == [1, 2])

        // Une décision, puis « Mettre à jour » qui échoue à l'écriture : Réessayer ne renvoie que le tour changé.
        try library.store.saveReview(Self.review(.accepted), for: id)
        try blockWrites(library, id)
        formatter.update(id)
        try await waitUntilFormatting { !formatter.state(for: id).isRunning }
        #expect(formatter.saveError(for: id) != nil)
        try unblockWrites(library, id)
        formatter.retry(id)
        try await waitUntilFormatting { !formatter.state(for: id).isRunning }
        #expect(formatter.state(for: id) == .idle)
        #expect(FormattingFakeLLM.turns(in: try #require(client.requests.last).prompt).map(\.number) == [2])

        // Sans trace de l'opération (app relancée) : une mise à jour, qui ne renvoie rien de déjà ponctué.
        let relaunched = FormattingCoordinator(library: library.store, services: services(client))
        _ = await relaunched.load(id)
        let before = client.requests.count
        relaunched.retry(id)
        try await waitUntilFormatting { !relaunched.state(for: id).isRunning }
        #expect(client.requests.count == before)
        #expect(relaunched.formatted(for: id)?.turns.map(\.status) == [.punctuated, .punctuated])
    }

    // MARK: - 13. Corbeille pendant une mise en forme

    @Test("Moteur : `shouldContinue` faux entre deux blocs arrête tout, sans autre appel")
    func engineStopsWhenToldTo() async throws {
        let transcript = F.transcript((0..<4).map { ("S\($0 % 2 + 1)", "bloc \($0) avec quelques mots de plus pour remplir") })
        let client = FormattingFakeLLM(transforming: { $0.text })
        var engine = FormattingEngine(client: client)
        engine.retryDelay = .zero
        engine.targetWordsPerBlock = 8
        let calls = Counter()
        await #expect(throws: CancellationError.self) {
            _ = try await engine.format(transcript: transcript, review: nil, shouldContinue: {
                calls.increment() <= 1
            })
        }
        #expect(client.requests.count == 1)
    }

    nonisolated final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() -> Int { lock.withLock { value += 1; return value } }
        var count: Int { lock.withLock { value } }
    }

    @Test("Enregistrement supprimé pendant la mise en forme : plus aucun bloc envoyé, caches vidés")
    func trashStopsFormatting() async throws {
        let library = FormattingTestLibrary()
        defer { library.cleanUp() }
        let transcript = F.transcript((0..<4).map { ("S\($0 % 2 + 1)", "bloc \($0) avec quelques mots de plus pour remplir") })
        let id = try library.addRecording(transcript: transcript)
        let gate = FormattingGate()
        // Un modèle à petite fenêtre : un bloc par tour ou presque.
        let small = LLMModel(provider: .openAI, modelID: "petit", displayName: "Petit", detail: "", maxWordsPerRequest: 8)
        let client = FormattingFakeLLM(model: small) { request, _ in
            try await gate.wait()
            return FormattingFakeLLM.turns(in: request.prompt).map { "[\($0.number)]\n\($0.text)" }.joined(separator: "\n\n")
        }
        let formatter = FormattingCoordinator(library: library.store, services: services(client))
        formatter.start(id)
        try await waitUntilFormatting { !client.requests.isEmpty }

        try FileManager.default.removeItem(at: library.store.folderURL(for: id))
        library.store.reload()
        gate.open()
        try await waitUntilFormatting { !formatter.state(for: id).isRunning }
        #expect(client.requests.count == 1, "aucun bloc envoyé après la suppression")
        #expect(!library.formattedFileExists(id))
        formatter.recordingRemoved(id)
        #expect(formatter.state(for: id) == .idle)
        #expect(formatter.formatted(for: id) == nil)
        #expect(formatter.saveError(for: id) == nil)
    }

    // MARK: - 14. Écriture après « Annuler »

    @Test("Mise en forme annulée pendant l'écriture : fichier archivé, celle d'avant remise, pas d'erreur montrée")
    func writeAfterCancelIsArchived() async throws {
        let library = FormattingTestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript, review: Self.review())
        let client = Self.llm()
        var config = services(client)
        var cancelDuringWrite = false
        var formatter: FormattingCoordinator!
        config.beforeSave = { recordingID in
            if cancelDuringWrite { formatter.cancel(recordingID) }
        }
        formatter = FormattingCoordinator(library: library.store, services: config)
        let store = FormattingStore(library: library.store)

        // Une première mise en forme, enregistrée.
        formatter.start(id)
        try await waitUntilFormatting { !formatter.state(for: id).isRunning }
        let first = try #require(formatter.formatted(for: id))
        #expect(store.archivedFiles(for: id).isEmpty)

        // Mise à jour annulée juste avant la fin de l'écriture : son fichier est archivé, la première est remise.
        try library.store.saveReview(Self.review(.accepted), for: id)
        cancelDuringWrite = true
        formatter.update(id)
        try await waitUntilFormatting { store.archivedFiles(for: id).count == 1 && store.hasFile(for: id) }
        #expect(formatter.state(for: id) == .idle)
        let reloaded = FormattingCoordinator(library: library.store, services: services(client))
        let onDisk = try #require(await reloaded.load(id))
        // Sur le disque, la première (le tour décidé y est « à mettre à jour »), pas celle de la mise à jour annulée.
        #expect(onDisk.turns.map(\.status) == [.punctuated, .outdated])
        #expect(first.turns[1].status == .punctuated)

        // Annulée pendant une écriture qui échoue : aucune erreur n'est montrée.
        try blockWrites(library, id)
        formatter.update(id)
        try await waitUntilFormatting { !formatter.state(for: id).isRunning }
        #expect(formatter.saveError(for: id) == nil)
        #expect(formatter.state(for: id) == .idle)
    }

    // MARK: - 5. Disponibilité réévaluée

    @Test("L'app redevient active : relecture et mise en forme réévaluent le modèle (Apple Intelligence)")
    func readinessRefreshedOnActivation() async throws {
        let library = FormattingTestLibrary()
        defer { library.cleanUp() }
        let formatter = FormattingCoordinator(library: library.store, services: services(Self.llm()))
        let glossary = GlossaryStore(fileURL: library.root.appending(path: "glossary.json"))
        let reviewer = ReviewCoordinator(store: library.store, glossary: glossary, services: ReviewServices())
        let (formatting, review) = (formatter.keysRevision, reviewer.keysRevision)
        let observed = Counter()
        withObservationTracking { _ = formatter.llmReadiness } onChange: { _ = observed.increment() }
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #expect(formatter.keysRevision > formatting)
        #expect(reviewer.keysRevision > review)
        #expect(observed.count > 0, "l'interface qui lit la disponibilité est redessinée")
    }
}
