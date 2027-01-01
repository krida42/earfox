import AppKit
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import Earfox

/// Étape 4, interface : vue Brut / Relu / Propre, export et copie, états des boutons, message du glossaire.
@Suite("Interface : vues, export, copie")
@MainActor
struct TranscriptViewsExportTests {
    typealias F = FormattingFixtures

    nonisolated static let transcript = F.transcript([
        ("S1", "euh bonjour Julie on se voit euh | demain"),
        ("S2", "mmh"),
        ("S1", "tu viens avec Air Fox c'est ça"),
    ])

    /// Réglages à part, effacés à la fin : jamais ceux de l'utilisateur.
    final class Defaults {
        let name = "earfox-ui-tests-\(UUID().uuidString)"
        var defaults: UserDefaults { UserDefaults(suiteName: name)! }
        func cleanUp() { UserDefaults.standard.removePersistentDomain(forName: name) }
    }

    /// Presse-papiers à part : jamais celui de l'utilisateur.
    static func pasteboard() -> NSPasteboard {
        NSPasteboard(name: NSPasteboard.Name("earfox-tests-\(UUID().uuidString)"))
    }

    func correction(in transcript: Transcript) -> ReviewItem {
        let segment = transcript.segments[2]
        let start = segment.words.firstIndex { $0.text == "Air" }!
        return ReviewItem(
            level: .correction, segmentID: segment.id, wordRange: start..<start + 2,
            original: "Air Fox", replacement: "Earfox", reason: "Nom de l'app", glossaryTerm: "Earfox"
        )
    }

    func review(_ items: [ReviewItem], for transcript: Transcript) -> Review {
        Review(modelID: LLMCatalog.defaultModelID, modelName: "Claude Opus 5.5", transcriptCreatedAt: transcript.createdAt, items: items)
    }

    func formatted(_ transcript: Transcript, review: Review?) async throws -> FormattedTranscript {
        let client = FormattingFakeLLM { turn in turn.text.prefix(1).uppercased() + turn.text.dropFirst() + "." }
        var engine = FormattingEngine(client: client, options: FormattingOptions())
        engine.retryDelay = .zero
        return try await engine.format(transcript: transcript, review: review, createdAt: F.createdAt)
    }

    func source(review: Review? = nil, formatted: FormattedTranscript? = nil) -> ExportSource {
        var recording = Recording(title: "Point produit", audioFileName: "audio.m4a", status: .transcribed)
        recording.speakers = TranscriptBuilder.makeSpeakers(for: Self.transcript)
        return ExportSource(recording: recording, transcript: Self.transcript, review: review, formatted: formatted)
    }

    // MARK: - Vue choisie

    @Test("La vue choisie est gardée d'un lancement à l'autre ; Relu par défaut")
    func viewModeIsRemembered() {
        let storage = Defaults()
        defer { storage.cleanUp() }
        #expect(AppState(defaults: storage.defaults).transcriptViewMode == .reviewed)

        let state = AppState(defaults: storage.defaults)
        state.transcriptViewMode = .clean
        #expect(AppState(defaults: storage.defaults).transcriptViewMode == .clean)
        state.transcriptViewMode = .raw
        #expect(AppState(defaults: storage.defaults).transcriptViewMode == .raw)

        storage.defaults.set("inconnue", forKey: TranscriptViewMode.storageKey)
        #expect(AppState(defaults: storage.defaults).transcriptViewMode == .reviewed)
    }

    @Test("Les cartes ne s'ouvrent qu'en vue Relu : ouvrir une carte y ramène, changer de vue la ferme")
    func cardsOnlyInReviewedView() {
        let storage = Defaults()
        defer { storage.cleanUp() }
        let state = AppState(defaults: storage.defaults)
        let item = correction(in: Self.transcript)

        state.transcriptViewMode = .clean
        state.openReviewItem(item, scroll: true)
        #expect(state.transcriptViewMode == .reviewed)
        #expect(state.openReviewItemID == item.id)
        #expect(state.reviewScrollRequest?.segmentID == item.segmentID)

        state.transcriptViewMode = .raw
        #expect(state.openReviewItemID == nil)
        #expect(TranscriptViewMode.stored(in: storage.defaults) == .raw)
    }

    @Test("Version exportée selon la vue")
    func exportVersionOfMode() {
        #expect(TranscriptViewMode.raw.exportVersion == .raw)
        #expect(TranscriptViewMode.reviewed.exportVersion == .reviewed)
        #expect(TranscriptViewMode.clean.exportVersion == .clean)
    }

    // MARK: - Versions proposées à l'export

    @Test("Versions proposées : Brute et Propre toujours, Relue avec une relecture ; départ sur la vue affichée")
    func exportVersions() async throws {
        let storage = Defaults()
        defer { storage.cleanUp() }

        // Vue Relu (par défaut) sans relecture : la version brute ; Propre reste proposée (règles fixes seules).
        let raw = ExportSheetModel(source: source(), defaults: storage.defaults)
        #expect(raw.versions == [.raw, .clean])
        #expect(raw.version == .raw)
        #expect(raw.showsVersionPicker)

        let reviewed = review([correction(in: Self.transcript)], for: Self.transcript)
        let withReview = ExportSheetModel(source: source(review: reviewed), defaults: storage.defaults)
        #expect(withReview.versions == [.raw, .reviewed, .clean])
        #expect(withReview.version == .reviewed)
        #expect(withReview.showsVersionPicker)

        let clean = try await formatted(Self.transcript, review: reviewed)
        let all = ExportSheetModel(source: source(review: reviewed, formatted: clean), version: .clean, defaults: storage.defaults)
        #expect(all.versions == [.raw, .reviewed, .clean])
        #expect(all.version == .clean)
        await all.waitUntilComputed()
        #expect(all.file?.version == .clean)
        #expect(all.file?.text.contains("euh") == false)
        all.version = .raw
        await all.waitUntilComputed()
        #expect(all.file?.text.contains("euh") == true)
        #expect(all.file?.text.contains("Air Fox") == true)

        // Une relecture d'une autre version de la transcription ne compte pas.
        var stale = reviewed
        stale.transcriptCreatedAt = F.createdAt.addingTimeInterval(-600)
        #expect(ExportSheetModel(source: source(review: stale), defaults: storage.defaults).versions == [.raw, .clean])
    }

    @Test("Feuille d'export : version de départ = vue affichée ; Propre sans mise en forme = règles fixes seules")
    func exportStartsFromDisplayedView() async throws {
        let storage = Defaults()
        defer { storage.cleanUp() }
        let reviewed = review([correction(in: Self.transcript)], for: Self.transcript)
        let state = AppState(defaults: storage.defaults)

        for mode in TranscriptViewMode.allCases {
            state.transcriptViewMode = mode
            #expect(ExportSheetModel(source: source(review: reviewed), defaults: storage.defaults).version == mode.exportVersion)
            #expect(ExportSheetModel(source: source(review: reviewed), version: mode.exportVersion, defaults: storage.defaults).version
                == mode.exportVersion)
        }

        // Vue Propre, pas encore de mise en forme : texte des règles fixes, signalé dans la feuille.
        state.transcriptViewMode = .clean
        let model = ExportSheetModel(source: source(review: reviewed), defaults: storage.defaults)
        #expect(model.version == .clean)
        #expect(model.isCleanWithoutFormatting)
        await model.waitUntilComputed()
        let text = try #require(model.file?.text)
        #expect(!text.contains("euh"))
        #expect(text.contains("Earfox"))
        #expect(model.canExport)
        let formattedModel = ExportSheetModel(
            source: source(review: reviewed, formatted: try await formatted(Self.transcript, review: reviewed)),
            defaults: storage.defaults
        )
        #expect(!formattedModel.isCleanWithoutFormatting)
    }

    @Test("Export calculé hors du fil principal ; aperçu borné en lignes et en caractères")
    func exportComputedAsynchronouslyWithBoundedPreview() async throws {
        let storage = Defaults()
        defer { storage.cleanUp() }
        let model = ExportSheetModel(source: source(), version: .raw, defaults: storage.defaults)
        #expect(model.isComputing, "le calcul n'a pas lieu dans l'initialiseur")
        #expect(!model.canExport)
        await model.waitUntilComputed()
        #expect(!model.isComputing)
        #expect(model.canExport)

        // Une très longue réplique sur une seule ligne : l'aperçu s'arrête.
        let long = String(repeating: "mot ", count: 10_000)
        let preview = TranscriptExport.preview(of: long, maxLines: 12, maxCharacters: 2_000)
        #expect(preview.count <= 2_002)
        #expect(preview.hasSuffix("\n…"))
        let lines = (1...100).map { "ligne \($0)" }.joined(separator: "\n")
        let cut = TranscriptExport.preview(of: lines, maxLines: 12, maxCharacters: 2_000)
        #expect(cut.split(separator: "\n").count == 13)
        #expect(cut.hasPrefix("ligne 1\n"))
        #expect(TranscriptExport.preview(of: "court", maxLines: 12, maxCharacters: 2_000) == "court")
    }

    @Test("Format et options gardés ; options montrées selon le format")
    func exportFormatAndOptions() async {
        let storage = Defaults()
        defer { storage.cleanUp() }
        let model = ExportSheetModel(source: source(), defaults: storage.defaults)
        #expect(model.format == .plainText)
        #expect(model.showsTimestampsOption)
        #expect(!model.showsSpeakerNamesOption)

        model.format = .srt
        #expect(!model.showsTimestampsOption)
        #expect(model.showsSpeakerNamesOption)
        await model.waitUntilComputed()
        #expect(model.file?.fileName == "Point produit.srt")
        model.speakerNamesInSubtitles = false
        model.format = .markdown
        model.includeTimestamps = false

        let again = ExportSheetModel(source: source(), defaults: storage.defaults)
        #expect(again.format == .markdown)
        #expect(!again.includeTimestamps)
        #expect(!again.speakerNamesInSubtitles)

        again.format = .json
        #expect(!again.showsTimestampsOption)
        #expect(!again.showsSpeakerNamesOption)
        await again.waitUntilComputed()
        #expect(again.file?.contentType == .json)
    }

    @Test("Aperçu : les premières lignes, « … » s'il y en a d'autres")
    func exportPreview() async {
        let storage = Defaults()
        defer { storage.cleanUp() }
        let model = ExportSheetModel(source: source(), defaults: storage.defaults)
        model.format = .srt
        await model.waitUntilComputed()
        let lines = model.preview.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.count <= ExportSheetModel.previewLineCount + 1)
        #expect(model.preview.hasPrefix("1\n"))
        model.format = .plainText
        await model.waitUntilComputed()
        #expect(model.preview == model.file?.text)
    }

    // MARK: - Copie

    @Test("Copier : le texte du format choisi dans le presse-papiers")
    func copyFromSheet() async {
        let storage = Defaults()
        defer { storage.cleanUp() }
        let pasteboard = Self.pasteboard()
        defer { pasteboard.releaseGlobally() }
        let model = ExportSheetModel(source: source(), defaults: storage.defaults)
        model.format = .vtt
        #expect(!model.copy(to: pasteboard), "rien à copier tant que le fichier se calcule")
        await model.waitUntilComputed()
        #expect(model.copy(to: pasteboard))
        let copied = pasteboard.string(forType: .string)
        #expect(copied == model.file?.text)
        #expect(copied?.hasPrefix("WEBVTT") == true)
    }

    @Test("⇧⌘C copie la version affichée ; rien sans transcription")
    func copyDisplayedVersion() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let storage = Defaults()
        defer { storage.cleanUp() }
        let pasteboard = Self.pasteboard()
        defer { pasteboard.releaseGlobally() }

        let id = try library.addRecording(transcript: Self.transcript)
        _ = await library.store.loadRawTranscript(for: id)
        try library.store.saveReview(review([correction(in: Self.transcript)], for: Self.transcript), for: id)
        var services = FormattingServices()
        services.hasKey = { _ in false }
        services.apiKey = { _ in nil }
        services.options = { FormattingOptions() }
        let formatter = FormattingCoordinator(library: library.store, services: services)

        func copy(_ mode: TranscriptViewMode, _ recordingID: UUID? = nil) async -> String? {
            pasteboard.clearContents()
            let copied = await TranscriptExport.copyDisplayedText(
                of: recordingID ?? id, mode: mode, store: library.store, formatter: formatter,
                defaults: storage.defaults, pasteboard: pasteboard
            )
            return copied ? pasteboard.string(forType: .string) : nil
        }

        let raw = try #require(await copy(.raw))
        #expect(raw.contains("euh"))
        #expect(raw.contains("Air Fox"))
        let reviewed = try #require(await copy(.reviewed))
        #expect(reviewed.contains("Earfox"))
        #expect(reviewed.contains("euh"))
        // Propre sans mise en forme : l'aperçu des règles fixes, comme à l'écran.
        let clean = try #require(await copy(.clean))
        #expect(!clean.contains("euh"))
        #expect(clean.contains("Earfox"))
        #expect(clean.contains("…"))

        // Sans transcription, ou rien de choisi : rien n'est copié, le presse-papiers n'est pas touché.
        let empty = try library.addRecording(transcript: nil)
        #expect(await copy(.raw, empty) == nil)
        #expect(!TranscriptExport.canExport(empty, store: library.store))
        #expect(!TranscriptExport.canExport(nil, store: library.store))
        #expect(!TranscriptExport.canExport(UUID(), store: library.store))
        #expect(TranscriptExport.canExport(id, store: library.store))
        library.store.modify(id) { $0.status = .transcribing }
        #expect(!TranscriptExport.canExport(id, store: library.store), "pendant une retranscription")
    }

    @Test("⌘E et ⇧⌘C : actifs dès que la transcription s'affiche (valeur observée, pas le cache du store)")
    func exportCommandsFollowShownTranscript() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let storage = Defaults()
        defer { storage.cleanUp() }
        let id = try library.addRecording(transcript: Self.transcript)
        _ = await library.store.loadRawTranscript(for: id)
        let state = AppState(defaults: storage.defaults)
        state.mainWindowCount = 1
        state.selection = id
        #expect(!TranscriptExport.canExportSelection(state, store: library.store), "transcription pas encore affichée")

        // Le menu relit son état dès que la vue de détail signale la transcription affichée.
        let changed = FormattingSafetyTests.Counter()
        withObservationTracking { _ = TranscriptExport.canExportSelection(state, store: library.store) } onChange: { _ = changed.increment() }
        state.transcriptShown(id)
        #expect(changed.count > 0)
        #expect(TranscriptExport.canExportSelection(state, store: library.store))

        // Une autre transcription affichée, puis celle d'avant qui disparaît : la nouvelle reste.
        let other = UUID()
        state.transcriptShown(other)
        state.transcriptHidden(id)
        #expect(state.shownTranscriptID == other)
        #expect(!TranscriptExport.canExportSelection(state, store: library.store), "ce n'est pas celle choisie")
        state.transcriptShown(id)
        state.mainWindowCount = 0
        #expect(!TranscriptExport.canExportSelection(state, store: library.store), "fenêtre fermée")
        state.mainWindowCount = 1
        state.transcriptHidden(id)
        #expect(!TranscriptExport.canExportSelection(state, store: library.store))
    }

    // MARK: - États des boutons

    @Test("Ligne de mise en forme : aperçu, en cours, mettre à jour, échec")
    func formattingStatus() async throws {
        let reviewed = review([correction(in: Self.transcript)], for: Self.transcript)
        let clean = try await formatted(Self.transcript, review: reviewed)

        let preview = FormattingStatus(state: .idle, formatted: nil, optionsChanged: false, readiness: .ready)
        #expect(preview.phase == .preview(canPunctuate: true))
        #expect(preview.canStart)
        #expect(!preview.showsUpdate)

        let noKey = FormattingStatus(state: .idle, formatted: nil, optionsChanged: false, readiness: .missingKey(.anthropic))
        #expect(!noKey.canStart, "sans clé, « Ponctuer » est désactivé")
        #expect(noKey.readinessIssue != nil)

        let running = FormattingStatus(state: .running(fraction: 0.5), formatted: clean, optionsChanged: false, readiness: .ready)
        #expect(running.phase == .running(fraction: 0.5))
        #expect(!running.canStart)
        #expect(!running.showsUpdate)

        let done = FormattingStatus(state: .idle, formatted: clean, optionsChanged: false, readiness: .ready)
        #expect(done.phase == .formatted(modelName: "GPT format test", removedWords: clean.removedWordCount))
        #expect(!done.showsUpdate)
        #expect(!done.canStart)

        let options = FormattingStatus(state: .idle, formatted: clean, optionsChanged: true, readiness: .ready)
        #expect(options.update == .optionsChanged)

        var outdated = clean
        outdated.turns[2].status = .outdated
        let changed = FormattingStatus(state: .idle, formatted: outdated, optionsChanged: false, readiness: .ready)
        #expect(changed.update == .outdatedTurns(1))

        // Échec : le message, et la mise en forme précédente reste affichée.
        let failed = FormattingStatus(state: .failed("Disque plein"), formatted: clean, optionsChanged: false, readiness: .ready)
        #expect(failed.failure == "Disque plein")
        #expect(failed.phase == done.phase)
        // Erreur d'écriture gardée par le coordinateur : montrée aussi, sauf pendant une mise en forme.
        #expect(FormattingStatus(state: .idle, formatted: clean, optionsChanged: false, readiness: .ready, saveError: "Disque plein").failure == "Disque plein")
        #expect(FormattingStatus(state: .running(fraction: nil), formatted: clean, optionsChanged: false, readiness: .ready, saveError: "Disque plein").failure == nil)

        // Modèle pas prêt : le bandeau de mise à jour dit ce qui manque au lieu de proposer « Mettre à jour ».
        let blocked = FormattingStatus(state: .idle, formatted: outdated, optionsChanged: false, readiness: .missingKey(.anthropic))
        #expect(blocked.update == .outdatedTurns(1))
        #expect(!blocked.canUpdate)
        #expect(blocked.readinessIssue != nil)
        #expect(changed.canUpdate)

        var issue = clean
        issue.llmIssue = "Crédit épuisé"
        #expect(FormattingStatus(state: .idle, formatted: issue, optionsChanged: false, readiness: .ready).llmIssue == "Crédit épuisé")
    }

    @Test("Avec le vrai coordinateur : décision prise après la mise en forme → « Mettre à jour »")
    func updateAfterDecision() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let question = ReviewItem(
            level: .question, segmentID: Self.transcript.segments[0].id, wordRange: 2..<3,
            original: "Julie", replacement: "Julien", reason: "Prénom"
        )
        let id = try library.addRecording(transcript: Self.transcript)
        _ = await library.store.loadRawTranscript(for: id)
        try library.store.saveReview(review([question], for: Self.transcript), for: id)

        var services = FormattingServices()
        services.selectedModel = { LLMCatalog.model(id: LLMCatalog.defaultModelID)! }
        services.hasKey = { _ in true }
        services.apiKey = { _ in "test" }
        services.makeClient = { _, _ in FormattingFakeLLM { turn in turn.text + "." } }
        services.options = { FormattingOptions() }
        services.retryDelay = .zero
        let formatter = FormattingCoordinator(library: library.store, services: services)
        formatter.start(id)
        try await waitUntil { !formatter.state(for: id).isRunning }
        let before = FormattingStatus(state: formatter.state(for: id), formatted: formatter.formatted(for: id),
                                      optionsChanged: formatter.optionsChanged(for: id), readiness: formatter.llmReadiness)
        #expect(!before.showsUpdate)

        var reviewerServices = ReviewServices()
        reviewerServices.hasKey = { _ in false }
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: reviewerServices)
        reviewer.decide(question.id, in: id, decision: .accepted)
        let after = FormattingStatus(state: formatter.state(for: id), formatted: formatter.formatted(for: id),
                                     optionsChanged: formatter.optionsChanged(for: id), readiness: formatter.llmReadiness)
        #expect(after.update == .outdatedTurns(1))
    }

    // MARK: - Texte propre affiché

    @Test("Vue Propre : même texte que la copie ; avec ⌥, les mots retirés à leur place")
    func cleanLayout() throws {
        let tokens = F.rules("euh bonjour Julie on se voit euh | demain ?")
        let blocks = CleanTextLayout.blocks(of: tokens, languageCode: "fr", showsRemoved: false)
        #expect(CleanTextLayout.paragraphs(of: blocks) == FormattingRenderer.paragraphs(of: tokens, languageCode: "fr"))
        let shown = try #require(CleanTextLayout.paragraphs(of: blocks).first)
        #expect(shown.contains("voit…"))
        #expect(shown.hasSuffix("demain\u{00A0}?"), "espace insécable du français avant « ? »")

        let withRemoved = CleanTextLayout.blocks(of: tokens, languageCode: "fr", showsRemoved: true)
        guard case .paragraph(let pieces) = withRemoved.first else {
            Issue.record("un paragraphe attendu")
            return
        }
        let removed = pieces.filter { $0.style == .removed }
        #expect(removed.map(\.text) == ["euh", "euh"])
        #expect(!CleanTextLayout.text(of: pieces).contains("…"), "avec ⌥, le mot revient à la place de « … »")
        #expect(pieces.first?.words == 0..<1, "chaque morceau garde son mot brut (lecture synchronisée)")
    }

    @Test("Vue Propre : sons, passages non transcrits, paragraphes")
    func cleanLayoutBlocks() {
        let transcript = F.transcript([("S1", "bonjour (rires) […] alors voilà")])
        let tokens = FormattingRules.apply(
            to: ReviewedText.words(of: transcript.segments[0], review: nil), languageCode: "fr", options: FormattingOptions()
        )
        var withBreak = tokens
        withBreak[withBreak.count - 1].paragraphBreakBefore = true
        let blocks = CleanTextLayout.blocks(of: withBreak, languageCode: "fr", showsRemoved: false)
        #expect(blocks.count == 4)
        if case .paragraph(let pieces) = blocks[0] {
            #expect(pieces.map(\.style) == [.word, .sound])
        } else {
            Issue.record("paragraphe attendu")
        }
        if case .untranscribed(let index, _, _) = blocks[1] {
            #expect(index == 2)
        } else {
            Issue.record("passage non transcrit attendu")
        }
        #expect(CleanTextLayout.paragraphs(of: blocks) == ["bonjour (rires)", "alors", "voilà"])
    }

    // MARK: - Glossaire

    @Test("Ajouté au glossaire · Retirer du glossaire : retire seulement un terme créé par la décision")
    func glossaryUndo() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let item = correction(in: Self.transcript)
        var suggestion = item
        suggestion.level = .suggestion
        let id = try library.addRecording(transcript: Self.transcript)
        _ = await library.store.loadRawTranscript(for: id)
        try library.store.saveReview(review([suggestion], for: Self.transcript), for: id)
        var services = ReviewServices()
        services.hasKey = { _ in false }
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: services)

        reviewer.decide(suggestion.id, in: id, decision: .accepted)
        let addition = try #require(reviewer.lastGlossaryAddition)
        #expect(addition.term == "Earfox")
        #expect(library.glossary.entry(matching: "Earfox") != nil)
        reviewer.undoGlossaryAddition(addition)
        #expect(library.glossary.entry(matching: "Earfox") == nil)
        #expect(reviewer.lastGlossaryAddition == nil)
        #expect(library.store.cachedReview(for: id)?.item(suggestion.id)?.decision == .accepted, "la décision reste")

        // Terme déjà là : pas de message, et rien n'est retiré.
        library.glossary.add(term: "Earfox", source: .manual)
        reviewer.undoDecision(suggestion.id, in: id)
        reviewer.decide(suggestion.id, in: id, decision: .accepted)
        #expect(reviewer.lastGlossaryAddition == nil)
        #expect(library.glossary.entry(matching: "Earfox") != nil)
    }

    @Test("Retirer du glossaire après une modification du terme : seule la forme ajoutée part")
    func glossaryUndoAfterChange() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        var suggestion = correction(in: Self.transcript)
        suggestion.level = .suggestion
        let id = try library.addRecording(transcript: Self.transcript)
        _ = await library.store.loadRawTranscript(for: id)
        try library.store.saveReview(review([suggestion], for: Self.transcript), for: id)
        var services = ReviewServices()
        services.hasKey = { _ in false }
        let reviewer = ReviewCoordinator(store: library.store, glossary: library.glossary, services: services)

        reviewer.decide(suggestion.id, in: id, decision: .accepted)
        let addition = try #require(reviewer.lastGlossaryAddition)
        #expect(addition.misheard == "Air Fox")
        let toast = Toast.glossaryAddition(addition, reviewer: reviewer)
        #expect(toast.actionTitle == String(localized: "Retirer du glossaire"))

        // Une autre forme ajoutée depuis (une autre décision, ou à la main) : le terme reste, sans « Air Fox ».
        var entry = try #require(library.glossary.entry(matching: "Earfox"))
        entry.misheard.append("Ear Fox")
        library.glossary.update(entry)
        toast.action?()
        let kept = try #require(library.glossary.entry(matching: "Earfox"), "le terme a changé depuis : il reste")
        #expect(kept.misheard == ["Ear Fox"])
        #expect(reviewer.lastGlossaryAddition == nil)
    }

    // MARK: - Vue Propre

    @Test("Vue Propre : mise en page gardée par tour et par état de ⌥, refaite seulement si le tour change")
    func cleanLayoutCache() {
        let cache = CleanLayoutCache()
        let segment = UUID()
        let tokens = F.rules("euh bonjour Julie on se voit euh | demain")
        let first = cache.blocks(for: segment, tokens: tokens, languageCode: "fr", showsRemoved: false)
        #expect(cache.blocks(for: segment, tokens: tokens, languageCode: "fr", showsRemoved: false) == first)
        #expect(cache.computations == 1)
        // ⌥ : une mise en page de plus, puis les deux sont gardées.
        let withRemoved = cache.blocks(for: segment, tokens: tokens, languageCode: "fr", showsRemoved: true)
        #expect(withRemoved != first)
        _ = cache.blocks(for: segment, tokens: tokens, languageCode: "fr", showsRemoved: false)
        _ = cache.blocks(for: segment, tokens: tokens, languageCode: "fr", showsRemoved: true)
        #expect(cache.computations == 2)
        // Jetons changés (décision, mise en forme) : refaite.
        var changed = tokens
        changed[1].text = "Bonjour"
        let updated = cache.blocks(for: segment, tokens: changed, languageCode: "fr", showsRemoved: false)
        #expect(cache.computations == 3)
        #expect(CleanTextLayout.paragraphs(of: updated).first?.hasPrefix("Bonjour") == true)
        #expect(updated == CleanTextLayout.blocks(of: changed, languageCode: "fr", showsRemoved: false))
    }

    @Test("Vue Propre : un tour fait de « euh » garde sa ligne (vide) et ne coupe pas la suite du speaker")
    func emptyTurnsKeepTheirRow() {
        // Un tour dont tout est retiré : rien à montrer sans ⌥, ses mots avec ⌥.
        let tokens = [FormattedToken(text: "euh", sourceIndices: [0], start: 0, end: 0.3, removed: true, removalReason: .filler)]
        #expect(CleanTextLayout.blocks(of: tokens, languageCode: "fr", showsRemoved: false).isEmpty)
        #expect(!CleanTextLayout.blocks(of: tokens, languageCode: "fr", showsRemoved: true).isEmpty)

        let rows: [(speakerID: String, isEmpty: Bool)] = [("S1", false), ("S2", true), ("S1", false), ("S2", false), ("S2", true), ("S2", false)]
        #expect(TranscriptView.turnStarts(rows) == [true, false, false, true, false, false])
        // Avec ⌥, le tour réapparaît à sa place : les autres lignes gardent leur identité.
        let shown: [(speakerID: String, isEmpty: Bool)] = [("S1", false), ("S2", false), ("S1", false)]
        #expect(TranscriptView.turnStarts(shown) == [true, true, true])
    }

    @Test("⌥ relue à l'apparition, à la fin d'un menu et au retour au premier plan")
    func optionKeyReadFromKeyboard() {
        let monitor = OptionKeyMonitor()
        var flags: NSEvent.ModifierFlags = .option
        monitor.currentFlags = { flags }
        monitor.start()
        #expect(monitor.isPressed, "état du clavier lu à l'apparition")

        // ⌥ relâchée pendant qu'un menu était ouvert : l'événement n'est jamais arrivé.
        flags = []
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: nil)
        #expect(!monitor.isPressed)

        flags = .option
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #expect(monitor.isPressed)
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: nil)
        #expect(!monitor.isPressed)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: nil)
        #expect(monitor.isPressed)

        // Une vue qui réapparaît relit l'état, même si le suivi était déjà en cours.
        flags = [.option, .command]
        monitor.start()
        #expect(!monitor.isPressed, "⌥⌘ est un raccourci, pas une demande de voir les mots retirés")
        monitor.stop()
        flags = .option
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: nil)
        #expect(!monitor.isPressed, "plus suivie une fois arrêtée")
        #expect(OptionKeyMonitor.isOptionOnly(.option))
        #expect(!OptionKeyMonitor.isOptionOnly([.option, .shift]))
    }

    // MARK: - Modèle retiré, écho retiré

    @Test("Réglages : un modèle retiré du catalogue est montré tel quel, jamais remplacé par le défaut")
    func retiredModelShown() {
        let retired = ReviewSettingsView.selectedModel(id: "anthropic/claude-ancien")
        #expect(retired.isRetired)
        #expect(retired.displayName == "claude-ancien")
        #expect(retired.provider == .anthropic)
        #expect(LLMCatalog.readiness(of: retired, hasKey: { _ in true }) == .retired)
        #expect(ReviewSettingsView.pickerLabel(retired, readiness: .retired).contains("claude-ancien"))
        #expect(LLMReadiness.retired.message != nil)
        // Rien de choisi : le défaut ; un modèle du catalogue : lui-même.
        #expect(ReviewSettingsView.selectedModel(id: "").id == LLMCatalog.defaultModelID)
        let known = LLMCatalog.models[0]
        #expect(ReviewSettingsView.selectedModel(id: known.id) == known)
    }

    @Test("Écho retiré : mention, moments et bulle d'aide")
    func echoRemovalNote() {
        #expect(EchoRemovalNote.title(count: 1) == String(localized: "1 mot d'écho retiré"))
        #expect(EchoRemovalNote.title(count: 12).contains("12"))
        #expect(EchoRemovalNote.moment(42...45.5) == "0:42–0:45")
        let removal = EchoRemoval(count: 20, ranges: (0..<10).map { Double($0 * 60)...Double($0 * 60 + 3) })
        let summary = EchoRemovalNote.summary(removal, limit: 3)
        #expect(summary.contains("tracks"))
        #expect(summary.hasSuffix("0:00–0:03, 1:00–1:03, 2:00–2:03, …"))
        #expect(!EchoRemovalNote.summary(EchoRemoval(count: 2, ranges: [])).contains("\n"))
    }

    @Test("Message passager : un plus récent n'est pas masqué par l'ancien")
    func toastDismissal() {
        let storage = Defaults()
        defer { storage.cleanUp() }
        let state = AppState(defaults: storage.defaults)
        let first = Toast(message: "Un", systemImage: "doc")
        let second = Toast(message: "Deux", systemImage: "doc")
        state.showToast(first)
        state.showToast(second)
        state.dismissToast(first.id)
        #expect(state.toast == second)
        state.dismissToast(second.id)
        #expect(state.toast == nil)
        state.showToast(first)
        state.selection = UUID()
        #expect(state.toast == nil, "changer d'enregistrement masque le message")
    }
}
