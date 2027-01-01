import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Earfox

/// Captures d'écran des vues principales, pour relire le design sans accès à l'écran.
/// Lancé seulement avec TEST_RUNNER_EARFOX_SNAPSHOTS=1 ; images écrites dans
/// TEST_RUNNER_EARFOX_SNAPSHOT_DIR (ou un dossier temporaire affiché dans la sortie).
@Suite("Captures d'écran", .serialized)
@MainActor
struct SnapshotTests {
    nonisolated static let enabled = ProcessInfo.processInfo.environment["EARFOX_SNAPSHOTS"] == "1"
    /// Réglages des modèles des captures, effacés à la fin.
    static let defaultsSuite = "earfox-snapshots-\(UUID().uuidString)"

    static var outputFolder: URL {
        if let path = ProcessInfo.processInfo.environment["EARFOX_SNAPSHOT_DIR"] {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.temporaryDirectory.appending(path: "earfox-snapshots", directoryHint: .isDirectory)
    }

    @Test(.enabled(if: SnapshotTests.enabled))
    func mainScreens() async throws {
        try FileManager.default.createDirectory(at: Self.outputFolder, withIntermediateDirectories: true)
        defer { UserDefaults.standard.removePersistentDomain(forName: Self.defaultsSuite) }

        // Bibliothèque vide.
        let empty = try Self.makeEnvironment()
        try await capture(ContentView(), env: empty, name: "1-bibliotheque-vide", size: CGSize(width: 1100, height: 700))

        // Un enregistrement prêt à transcrire.
        let ready = try Self.makeEnvironment()
        let readyRecording = try await ready.store.importAudio(from: Fixtures.dialogue)
        ready.store.rename(readyRecording.id, to: "Point produit avec Julie")
        ready.appState.selection = readyRecording.id
        try await capture(ContentView(), env: ready, name: "2-pret-a-transcrire", size: CGSize(width: 1100, height: 700))

        // Transcription en cours.
        ready.store.modify(readyRecording.id) { $0.status = .transcribing }
        try await capture(ContentView(), env: ready, name: "3-transcription-en-cours", size: CGSize(width: 1100, height: 700))

        // Transcription terminée, un speaker nommé.
        let done = try Self.makeEnvironment()
        let recording = try await done.store.importAudio(from: Fixtures.dialogue)
        done.store.rename(recording.id, to: "Point produit avec Julie")
        let transcript = Self.sampleTranscript()
        try done.store.saveRawTranscript(transcript, for: recording.id)
        done.store.modify(recording.id) {
            $0.status = .transcribed
            $0.engineID = transcript.engineID
            $0.engineName = transcript.engineName
            $0.languageCode = "fr"
            $0.speakers = TranscriptBuilder.makeSpeakers(for: transcript)
        }
        done.store.renameSpeaker("S2", in: recording.id, to: "Julie")
        done.appState.selection = recording.id
        try await capture(ContentView(), env: done, name: "4-transcription", size: CGSize(width: 1100, height: 700))

        // Transcription avec des passages non transcrits (transcription locale).
        let gaps = try Self.makeEnvironment()
        let gapRecording = try await gaps.store.importAudio(from: Fixtures.dialogue)
        gaps.store.rename(gapRecording.id, to: "Point produit avec Julie")
        var gapTranscript = Self.sampleTranscript(untranscribedLines: [1, 3])
        gapTranscript.engineID = EngineRegistry.localWhisperID
        try gaps.store.saveRawTranscript(gapTranscript, for: gapRecording.id)
        gaps.store.modify(gapRecording.id) {
            $0.status = .transcribed
            $0.engineID = EngineRegistry.localWhisperID
            $0.engineName = "Whisper Large v3 Turbo"
            $0.languageCode = "fr"
            $0.speakers = TranscriptBuilder.makeSpeakers(for: gapTranscript)
        }
        gaps.appState.selection = gapRecording.id
        try await capture(ContentView(), env: gaps, name: "4b-transcription-passages-non-transcrits", size: CGSize(width: 1100, height: 700))

        // Réglages.
        try await capture(SettingsView(), env: done, name: "5-reglages", size: CGSize(width: 640, height: 520))

        print("SNAPSHOTS| \(Self.outputFolder.path)")
    }

    // MARK: - Anglais

    /// Transcription et Réglages avec la locale `en` dans l'environnement SwiftUI. Ça suffit pour les textes
    /// SwiftUI (`Text("…")`, `Button("…")`…), pas pour les `String(localized:)` calculés hors de la vue, qui suivent
    /// la langue du processus : pour une capture entièrement en anglais, lancer aussi avec `-testLanguage en`.
    @Test(.enabled(if: SnapshotTests.enabled))
    func englishScreens() async throws {
        try FileManager.default.createDirectory(at: Self.outputFolder, withIntermediateDirectories: true)
        defer { UserDefaults.standard.removePersistentDomain(forName: Self.defaultsSuite) }
        let english = Locale(identifier: "en")
        let suffix = Bundle.main.preferredLocalizations.first ?? "?"

        let env = try Self.makeEnvironment()
        let recording = try await env.store.importAudio(from: Fixtures.dialogue)
        env.store.rename(recording.id, to: "Product sync with Julie")
        let transcript = Self.sampleTranscript()
        try env.store.saveRawTranscript(transcript, for: recording.id)
        env.store.modify(recording.id) {
            $0.status = .transcribed
            $0.engineID = transcript.engineID
            $0.engineName = transcript.engineName
            $0.languageCode = "fr"
            $0.speakers = TranscriptBuilder.makeSpeakers(for: transcript)
        }
        env.store.renameSpeaker("S2", in: recording.id, to: "Julie")
        env.appState.selection = recording.id
        try await capture(ContentView().environment(\.locale, english), env: env,
                          name: "20-en-transcription-app-\(suffix)", size: CGSize(width: 1100, height: 700), appearance: .aqua)

        Self.snapshotDefaults.set(SettingsView.Pane.models.rawValue, forKey: SettingsView.paneKey)
        try await capture(SettingsView().environment(\.locale, english), env: env,
                          name: "21-en-reglages-modeles-app-\(suffix)", size: CGSize(width: 640, height: 640), appearance: .aqua)
        Self.snapshotDefaults.set(SettingsView.Pane.review.rawValue, forKey: SettingsView.paneKey)
        try await capture(SettingsView().environment(\.locale, english), env: env,
                          name: "22-en-reglages-relecture-app-\(suffix)", size: CGSize(width: 640, height: 640), appearance: .aqua)
        print("SNAPSHOTS| \(Self.outputFolder.path)")
    }

    // MARK: - Relecture

    @Test(.enabled(if: SnapshotTests.enabled))
    func reviewScreens() async throws {
        try FileManager.default.createDirectory(at: Self.outputFolder, withIntermediateDirectories: true)
        defer { UserDefaults.standard.removePersistentDomain(forName: Self.defaultsSuite) }

        let env = try Self.makeEnvironment()
        let demo = try await Self.makeReviewDemo(in: env)
        env.appState.selection = demo.recordingID
        let size = CGSize(width: 1100, height: 720)

        // 1. Les trois niveaux dans le texte (et une suggestion ignorée, à peine marquée).
        // Dans un bloc : la fenêtre est libérée à la fin, elle ne suit plus les changements des étapes suivantes.
        do {
            let window = show(ContentView(), env: env, size: size, appearance: .aqua)
            try await Task.sleep(for: .seconds(2.5))
            try snapshot(window, name: "6-relecture-texte")

            // 2. ⌘↩ ouvre la première proposition à vérifier (la question), Échap referme la carte.
            let commandReturn = try #require(Self.keyEvent("\r", keyCode: 36, modifiers: .command, window: window))
            #expect(window.performKeyEquivalent(with: commandReturn), "⌘↩ doit être pris par la transcription")
            try await Task.sleep(for: .seconds(0.3))
            #expect(env.appState.openReviewItemID == demo.questionID, "⌘↩ ouvre la première proposition à vérifier")
            let escape = try #require(Self.keyEvent("\u{1b}", keyCode: 53, modifiers: [], window: window))
            #expect(window.performKeyEquivalent(with: escape), "Échap doit fermer la carte")
            try await Task.sleep(for: .seconds(0.3))
            #expect(env.appState.openReviewItemID == nil, "Échap ferme la carte")

            // 3. Carte ouverte sur la question.
            env.appState.openReviewItem(try #require(env.store.cachedReview(for: demo.recordingID)?.item(demo.questionID)), scroll: false)
            try await Task.sleep(for: .seconds(1.5))
            try snapshot(window, name: "7-relecture-carte-question")

            // Décision prise avec le vrai coordinateur : la question est tranchée (texte en bleu, une de moins à vérifier),
            // puis annulée (retour à l'ambre).
            env.reviewer.decide(demo.questionID, in: demo.recordingID, decision: .accepted)
            try await Task.sleep(for: .seconds(1.2))
            #expect(env.store.cachedReview(for: demo.recordingID)?.pendingCount == 1)
            try snapshot(window, name: "7b-relecture-question-tranchee")
            env.reviewer.undoDecision(demo.questionID, in: demo.recordingID)
            #expect(env.store.cachedReview(for: demo.recordingID)?.item(demo.questionID)?.decision == .pending)
            #expect(env.reviewer.lastSaveError == nil)
            try await Task.sleep(for: .seconds(0.5))

            // ⌘↩ depuis la question : la suggestion suivante.
            #expect(window.performKeyEquivalent(with: commandReturn))
            try await Task.sleep(for: .seconds(0.3))
            #expect(env.appState.openReviewItemID == demo.suggestionID, "⌘↩ passe à la proposition suivante")
            close(window)
        }

        // 4. Inspecteur, avec la carte de la correction ouverte et un contexte modifié depuis la relecture.
        env.store.modify(demo.recordingID) { $0.context = "Démo d'Earfox à Julie, avec Marc Hélou et l'équipe produit." }
        env.appState.openReviewItem(try #require(env.store.cachedReview(for: demo.recordingID)?.item(demo.correctionID)), scroll: false)
        env.appState.isInspectorPresented = true
        try await capture(ContentView(), env: env, name: "8-relecture-inspecteur", size: CGSize(width: 1320, height: 760), appearance: .aqua)
        try await capture(ContentView(), env: env, name: "8b-relecture-inspecteur-sombre", size: CGSize(width: 1320, height: 760), appearance: .darkAqua)
        // Le contenu seul : dans sa colonne, ce mode de capture rend mal les couleurs (fond translucide).
        env.appState.openReviewItem(try #require(env.store.cachedReview(for: demo.recordingID)?.item(demo.questionID)), scroll: false)
        let inspector = ReviewInspector(
            recording: try #require(env.store.recording(demo.recordingID)),
            transcript: demo.transcript,
            review: env.store.cachedReview(for: demo.recordingID)
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
        try await capture(inspector, env: env, name: "8c-inspecteur-contenu", size: CGSize(width: 300, height: 760), appearance: .aqua)
        try await capture(inspector, env: env, name: "8d-inspecteur-contenu-sombre", size: CGSize(width: 300, height: 760), appearance: .darkAqua)

        // 5. Mode sombre.
        env.appState.isInspectorPresented = false
        env.appState.openReviewItem(try #require(env.store.cachedReview(for: demo.recordingID)?.item(demo.suggestionID)), scroll: false)
        try await capture(ContentView(), env: env, name: "6b-relecture-texte-sombre", size: size, appearance: .darkAqua)
        env.appState.closeReviewItem()

        // 6. Les états de la ligne « relecture » de l'en-tête.
        try await capture(Self.statusGallery(review: env.store.cachedReview(for: demo.recordingID)!), env: env,
                          name: "9-relecture-etats", size: CGSize(width: 760, height: 820), appearance: .aqua)

        // 7. Les cartes de chaque niveau, décidées ou non.
        try await capture(Self.cardGallery(review: env.store.cachedReview(for: demo.recordingID)!, transcript: demo.transcript),
                          env: env, name: "10-relecture-cartes", size: CGSize(width: 1100, height: 760), appearance: .aqua)
        try await capture(Self.cardGallery(review: env.store.cachedReview(for: demo.recordingID)!, transcript: demo.transcript),
                          env: env, name: "10b-relecture-cartes-sombre", size: CGSize(width: 1100, height: 760), appearance: .darkAqua)

        // 8. Réglages › Relecture.
        Self.snapshotDefaults.set(SettingsView.Pane.review.rawValue, forKey: SettingsView.paneKey)
        try await capture(SettingsView(), env: env, name: "11-reglages-relecture", size: CGSize(width: 640, height: 640), appearance: .aqua)
        try await capture(ReviewSettingsView(openPane: { _ in }), env: env, name: "11b-reglages-relecture-volet", size: CGSize(width: 600, height: 560), appearance: .aqua)

        // 9. Carte « Transcrire » avec un contexte.
        let ready = try Self.makeEnvironment()
        let readyRecording = try await ready.store.importAudio(from: Fixtures.dialogue)
        ready.store.rename(readyRecording.id, to: "Point produit avec Julie")
        ready.store.modify(readyRecording.id) { $0.context = "Démo d'Earfox à Julie. Noms : Earfox, ElevenLabs, Whisper." }
        ready.appState.selection = readyRecording.id
        try await capture(ContentView(), env: ready, name: "12-pret-a-transcrire-contexte", size: CGSize(width: 1100, height: 760), appearance: .aqua)

        print("SNAPSHOTS| \(Self.outputFolder.path)")
    }

    // MARK: - Mise en forme, export, modèles

    @Test(.enabled(if: SnapshotTests.enabled))
    func formattingScreens() async throws {
        try FileManager.default.createDirectory(at: Self.outputFolder, withIntermediateDirectories: true)
        defer { UserDefaults.standard.removePersistentDomain(forName: Self.defaultsSuite) }

        let llm = FormattingFakeLLM(transforming: { turn in
            Self.punctuatedLines.first { FormattingText.keys($0) == FormattingText.keys(turn.text) } ?? turn.text
        })
        let env = try Self.makeEnvironment(formattingClient: llm)
        let demo = try await Self.makeCleanDemo(in: env)
        env.appState.selection = demo.recordingID
        let size = CGSize(width: 1100, height: 760)

        // 1. Avant toute mise en forme : aperçu des règles fixes, bouton « Ponctuer avec… ».
        env.appState.transcriptViewMode = .clean
        try await capture(ContentView(), env: env, name: "20-propre-apercu", size: size, appearance: .aqua)

        // 2. Mise en forme par le faux LLM (vrai coordinateur), puis vue Propre.
        env.formatter.start(demo.recordingID)
        let deadline = Date.now.addingTimeInterval(10)
        while env.formatter.state(for: demo.recordingID).isRunning, Date.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let formatted = try #require(env.formatter.formatted(for: demo.recordingID))
        #expect(formatted.modelName != nil, "le faux LLM a ponctué")
        #expect(formatted.llmIssue == nil)
        #expect(formatted.unpunctuatedTurnCount == 0, "tous les tours sont ponctués : \(formatted.turns.map(\.status))")
        try await capture(ContentView(), env: env, name: "21-propre", size: size, appearance: .aqua)
        try await capture(ContentView(), env: env, name: "21b-propre-sombre", size: size, appearance: .darkAqua)

        // 3. ⌥ maintenue (simulée) : les mots retirés en gris, à leur place.
        let recording = try #require(env.store.recording(demo.recordingID))
        let transcriptOnly = TranscriptView(
            recording: recording, transcript: demo.transcript,
            review: env.store.cachedReview(for: demo.recordingID),
            player: PlayerModel(), showsRemovedWords: true, onRetranscribe: {}
        )
        .background(Color(nsColor: .textBackgroundColor))
        try await capture(transcriptOnly, env: env, name: "22-propre-option", size: CGSize(width: 860, height: 760), appearance: .aqua)

        // 4. Vue Brute.
        env.appState.transcriptViewMode = .raw
        try await capture(ContentView(), env: env, name: "23-brut", size: size, appearance: .aqua)

        // 5. Une décision change un tour : bandeau « Mettre à jour » (et message passager du glossaire).
        env.appState.transcriptViewMode = .clean
        do {
            let window = show(ContentView(), env: env, size: size, appearance: .aqua)
            try await Task.sleep(for: .seconds(2))
            env.reviewer.decide(demo.questionID, in: demo.recordingID, decision: .accepted)
            try await Task.sleep(for: .seconds(1.5))
            try snapshot(window, name: "24-propre-mettre-a-jour")
            close(window)
        }
        #expect(env.formatter.needsUpdate(for: demo.recordingID))
        let addition = try #require(env.reviewer.lastGlossaryAddition, "« Marc Hélou » est un nouveau terme")
        #expect(addition.term == "Marc Hélou")
        #expect(env.appState.toast != nil, "le message « Ajouté au glossaire » est affiché")
        env.reviewer.undoGlossaryAddition(addition)
        #expect(env.glossary.entry(matching: "Marc Hélou") == nil, "Annuler retire le terme créé")

        // 6. Tous les états de la ligne de mise en forme, et ceux ajoutés à la relecture.
        try await capture(Self.formattingGallery(formatted: formatted), env: env,
                          name: "25-mise-en-forme-etats", size: CGSize(width: 760, height: 700), appearance: .aqua)

        // 7. Feuille d'export (version Propre par défaut), en texte puis en sous-titres.
        let source = try #require(TranscriptExport.source(for: demo.recordingID, store: env.store, formatter: env.formatter))
        let exportModel = ExportSheetModel(
            source: source, version: env.appState.transcriptViewMode.exportVersion, defaults: Self.snapshotDefaults
        )
        #expect(exportModel.versions == [.raw, .reviewed, .clean])
        #expect(exportModel.version == .clean)
        exportModel.format = .plainText
        try await capture(ExportSheet(model: exportModel).background(Color(nsColor: .windowBackgroundColor)),
                          env: env, name: "26-export", size: CGSize(width: 520, height: 560), appearance: .aqua)
        exportModel.format = .srt
        try await capture(ExportSheet(model: exportModel).background(Color(nsColor: .windowBackgroundColor)),
                          env: env, name: "26b-export-srt", size: CGSize(width: 520, height: 560), appearance: .darkAqua)
        exportModel.format = .plainText

        // 8. Réglages › Relecture (section Mise en forme) et Réglages › Modèles.
        Self.snapshotDefaults.set(SettingsView.Pane.review.rawValue, forKey: SettingsView.paneKey)
        try await capture(ReviewSettingsView(openPane: { _ in }), env: env, name: "27-reglages-mise-en-forme",
                          size: CGSize(width: 600, height: 640), appearance: .aqua)
        // Relecture par un serveur local, mise en forme par Apple Intelligence.
        Self.snapshotDefaults.set(LLMCatalog.localServerModelID, forKey: ReviewSettings.modelKey)
        Self.snapshotDefaults.set(LLMCatalog.appleModelID, forKey: FormattingSettings.modelKey)
        try await capture(ReviewSettingsView(openPane: { _ in }), env: env, name: "27b-reglages-serveur-local",
                          size: CGSize(width: 600, height: 720), appearance: .aqua)
        try await capture(ModelsSettingsView(), env: env, name: "28d-reglages-modeles-separes", size: CGSize(width: 620, height: 1500), appearance: .aqua)
        Self.snapshotDefaults.removeObject(forKey: ReviewSettings.modelKey)
        Self.snapshotDefaults.removeObject(forKey: FormattingSettings.modelKey)
        Self.snapshotDefaults.set(SettingsView.Pane.models.rawValue, forKey: SettingsView.paneKey)
        try await capture(SettingsView(), env: env, name: "28-reglages-modeles", size: CGSize(width: 660, height: 740), appearance: .aqua)
        try await capture(ModelsSettingsView(), env: env, name: "28b-reglages-modeles-volet", size: CGSize(width: 620, height: 1200), appearance: .aqua)
        try await capture(ModelsSettingsView(), env: env, name: "28c-reglages-modeles-sombre", size: CGSize(width: 620, height: 1200), appearance: .darkAqua)

        print("SNAPSHOTS| \(Self.outputFolder.path)")
    }

    struct CleanDemo {
        var recordingID: UUID
        var transcript: Transcript
        var questionID: UUID
    }

    /// Un enregistrement à l'oral, avec des « euh », sans ponctuation, relu (une correction, une question).
    static func makeCleanDemo(in env: Environment) async throws -> CleanDemo {
        let recording = try await env.store.importAudio(from: Fixtures.dialogue)
        env.store.rename(recording.id, to: "Point produit avec Julie")
        let transcript = FormattingFixtures.transcript(cleanLines)
        try env.store.saveRawTranscript(transcript, for: recording.id)
        env.store.modify(recording.id) {
            $0.status = .transcribed
            $0.engineID = EngineRegistry.scribeID
            $0.engineName = "ElevenLabs Scribe v3"
            $0.languageCode = "fr"
            $0.speakers = TranscriptBuilder.makeSpeakers(for: transcript)
        }
        env.store.renameSpeaker("S2", in: recording.id, to: "Julie")

        let segments = transcript.segments
        let correction = ReviewItem(
            level: .correction, segmentID: segments[0].id, wordRange: range(of: "Air Fox", in: segments[0]),
            original: "Air Fox", replacement: "Earfox",
            reason: "C'est le nom de l'app.", glossaryTerm: "Earfox"
        )
        let question = ReviewItem(
            level: .question, segmentID: segments[1].id, wordRange: range(of: "Marc Hello", in: segments[1]),
            original: "Marc Hello", replacement: "Marc Hélou", alternatives: ["Marcello"],
            reason: "Un nom propre que je ne connais pas.", question: "Qui Julie cite-t-elle ici ?",
            glossaryTerm: "Marc Hélou"
        )
        let review = Review(
            modelID: LLMCatalog.defaultModelID, modelName: "Claude Opus 5.5",
            transcriptCreatedAt: transcript.createdAt, items: [correction, question]
        )
        try env.store.saveReview(review, for: recording.id)
        _ = await env.store.loadRawTranscript(for: recording.id)
        _ = await env.store.loadReview(for: recording.id)
        await env.formatter.load(recording.id)
        return CleanDemo(recordingID: recording.id, transcript: transcript, questionID: question.id)
    }

    /// Ce que le moteur a entendu : « | » est une vraie pause (« euh | » devient « … »).
    nonisolated static let cleanLines: [(speaker: String, text: String)] = [
        ("S1", "euh salut Julie merci d'avoir pris le temps euh | je voulais te montrer où on en est sur Air Fox"),
        ("S2", "avec plaisir euh Marc Hello m'a dit que la transcription marchait déjà en local c'est ça"),
        ("S1", "oui euh on utilise Whisper pour le texte et un second modèle pour savoir qui parle et du coup ça tourne entièrement sur le Mac sans rien envoyer sur Internet (rires) alors si on préfère on peut euh aussi passer par ElevenLabs c'est plus précis mais l'audio part en ligne"),
        ("S2", "mmh"),
        ("S2", "super on se refait un point vendredi pour voir la démo"),
        ("S1", "parfait vendredi à dix heures euh à bientôt"),
    ]

    /// Ce que le faux LLM rend pour chaque tour (mêmes mots, ponctuation et paragraphes).
    nonisolated static let punctuatedLines: [String] = [
        "Salut Julie, merci d'avoir pris le temps… Je voulais te montrer où on en est sur Earfox.",
        "Avec plaisir ! Marc Hello m'a dit que la transcription marchait déjà en local, c'est ça ?",
        "Avec plaisir ! Marc Hélou m'a dit que la transcription marchait déjà en local, c'est ça ?",
        "Oui, on utilise Whisper pour le texte et un second modèle pour savoir qui parle. Et du coup, ça tourne entièrement sur le Mac, sans rien envoyer sur Internet (rires).\n¶\nAlors, si on préfère, on peut aussi passer par ElevenLabs : c'est plus précis, mais l'audio part en ligne.",
        "Mmh.",
        "Super, on se refait un point vendredi pour voir la démo ?",
        "Parfait, vendredi à dix heures. À bientôt !",
    ]

    /// Chaque état de la ligne de mise en forme (vue Propre), et la relecture partielle.
    static func formattingGallery(formatted: FormattedTranscript) -> some View {
        let model = LLMCatalog.model(id: LLMCatalog.defaultModelID)!
        var outdated = formatted
        outdated.turns[1].status = .outdated
        var withIssue = formatted
        withIssue.modelName = nil
        withIssue.llmIssue = "Ajoute ta clé Anthropic dans Réglages › Clés API."
        func row(_ state: FormattingRunState, _ formatted: FormattedTranscript?, options: Bool = false,
                 readiness: LLMReadiness = .ready) -> FormattingStatusContent {
            FormattingStatusContent(
                status: FormattingStatus(state: state, formatted: formatted, optionsChanged: options, readiness: readiness),
                model: model, onStart: {}, onUpdate: {}, onCancel: {}
            )
        }
        let rows: [(String, AnyView)] = [
            ("Aperçu", AnyView(row(.idle, nil))),
            ("Aperçu, clé manquante", AnyView(row(.idle, nil, readiness: .missingKey(.anthropic)))),
            ("En cours", AnyView(row(.running(fraction: 0.4), nil))),
            ("Ponctué", AnyView(row(.idle, formatted))),
            ("Un passage à mettre à jour", AnyView(row(.idle, outdated))),
            ("Réglages changés", AnyView(row(.idle, formatted, options: true))),
            ("Sans ponctuation (clé manquante)", AnyView(row(.idle, withIssue, readiness: .missingKey(.anthropic)))),
            ("Échec d'écriture", AnyView(row(.failed("Impossible d'enregistrer la mise en forme : disque plein."), formatted))),
            ("Message passager", AnyView(ToastView(toast: Toast(message: "Ajouté au glossaire : Marc Hélou", systemImage: "character.book.closed", actionTitle: "Annuler")) {})),
        ]
        return VStack(alignment: .leading, spacing: 16) {
            ForEach(rows.indices, id: \.self) { index in
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: rows[index].0)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                    rows[index].1
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Enregistrement

    @Test(.enabled(if: SnapshotTests.enabled))
    func recordingScreens() async throws {
        try FileManager.default.createDirectory(at: Self.outputFolder, withIntermediateDirectories: true)
        defer { UserDefaults.standard.removePersistentDomain(forName: Self.defaultsSuite) }
        Self.snapshotDefaults.removeObject(forKey: RecordingPreferences.lastModeKey)

        // 1. Le panneau « Enregistrer » : Appel (dernier choix par défaut), puis Présentiel.
        let apps = ["/System/Applications/FaceTime.app", "/Applications/Safari.app", "/System/Applications/Music.app"].map { path in
            AudibleApp(
                bundleID: "test.\(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent)",
                name: URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent,
                icon: NSWorkspace.shared.icon(forFile: path)
            )
        }
        let panelEnv = try Self.makeEnvironment()
        let panel = RecordPanel(audibleApps: { apps })
            .background(Color(nsColor: .windowBackgroundColor))
        try await capture(panel, env: panelEnv, name: "13-panneau-enregistrer-appel", size: CGSize(width: 330, height: 300), appearance: .aqua)
        try await capture(panel, env: panelEnv, name: "13b-panneau-enregistrer-appel-sombre", size: CGSize(width: 330, height: 300), appearance: .darkAqua)
        Self.snapshotDefaults.set(RecordingMode.inPerson.rawValue, forKey: RecordingPreferences.lastModeKey)
        let meetingPanelEnv = try Self.makeEnvironment()
        try await capture(RecordPanel(audibleApps: { apps }).background(Color(nsColor: .windowBackgroundColor)),
                          env: meetingPanelEnv, name: "13c-panneau-enregistrer-presentiel", size: CGSize(width: 330, height: 190), appearance: .aqua)
        Self.snapshotDefaults.removeObject(forKey: RecordingPreferences.lastModeKey)

        // 2. Barre des menus, au repos.
        let menu = MenuBarPanel().background(Color(nsColor: .windowBackgroundColor))
        try await capture(menu, env: panelEnv, name: "16-barre-des-menus", size: CGSize(width: 270, height: 130), appearance: .aqua)

        // 3. Appel en cours, dans la fenêtre (bibliothèque avec un appel, une réunion et un import).
        let call = try Self.makeEnvironment(sources: Self.speechSources())
        try await Self.addSampleLibrary(to: call)
        await call.recorder.start(RecordingConfiguration(mode: .call))
        #expect(call.recorder.phase == .recording)
        do {
            let window = show(ContentView(), env: call, size: CGSize(width: 1100, height: 720), appearance: .aqua)
            try await Task.sleep(for: .seconds(3))
            // Au milieu d'une seconde : la durée n'est pas en train de changer de chiffre.
            while !(0.45...0.75).contains(call.recorder.session.elapsed.truncatingRemainder(dividingBy: 1)) {
                try await Task.sleep(for: .milliseconds(20))
            }
            try snapshot(window, name: "14-enregistrement-appel")
            close(window)
        }
        try await capture(ContentView(), env: call, name: "14b-enregistrement-appel-sombre", size: CGSize(width: 1100, height: 720), appearance: .darkAqua)
        try await capture(MenuBarPanel().background(Color(nsColor: .windowBackgroundColor)), env: call,
                          name: "16b-barre-des-menus-enregistrement", size: CGSize(width: 270, height: 150), appearance: .aqua)
        try await capture(MenuBarPanel().background(Color(nsColor: .windowBackgroundColor)), env: call,
                          name: "16c-barre-des-menus-enregistrement-sombre", size: CGSize(width: 270, height: 150), appearance: .darkAqua)
        // Le bouton de la barre latérale ramène à l'enregistrement quand on regarde autre chose.
        call.appState.selection = call.store.recordings.first?.id
        try await capture(ContentView(), env: call, name: "14c-enregistrement-autre-selection", size: CGSize(width: 1100, height: 720), appearance: .aqua)
        // La barre latérale seule (dans la fenêtre, ses lignes ne sortent pas sur les captures) : icônes d'origine.
        try await capture(SidebarView().background(Color(nsColor: .windowBackgroundColor)), env: call,
                          name: "14d-barre-laterale", size: CGSize(width: 300, height: 380), appearance: .aqua)
        await call.recorder.discard()
        #expect(call.recorder.phase == .idle)
        try await capture(SidebarView().background(Color(nsColor: .windowBackgroundColor)), env: call,
                          name: "14e-barre-laterale-repos", size: CGSize(width: 300, height: 380), appearance: .aqua)

        // 4. Réunion en présentiel, bibliothèque vide (pas de barre latérale).
        let meeting = try Self.makeEnvironment(sources: Self.speechSources())
        await meeting.recorder.start(RecordingConfiguration(mode: .inPerson))
        #expect(meeting.recorder.phase == .recording)
        try await capture(ContentView(), env: meeting, name: "15-enregistrement-presentiel", size: CGSize(width: 1000, height: 680), appearance: .aqua)
        await meeting.recorder.discard()

        // 5. Finalisation, et un avertissement pendant la capture.
        let stage = RecordingStage(
            phase: .stopping, configuration: RecordingConfiguration(mode: .call), elapsed: 754,
            microphoneLevel: 0, systemLevel: 0, notice: nil
        )
        try await capture(stage, env: panelEnv, name: "15b-enregistrement-finalisation", size: CGSize(width: 900, height: 640), appearance: .aqua)
        let warned = RecordingStage(
            phase: .recording, configuration: RecordingConfiguration(mode: .call), elapsed: 95,
            microphoneLevel: 0.6, systemLevel: 0, notice: RecordingSession.silentSystemAudioNotice
        )
        try await capture(warned, env: panelEnv, name: "15c-enregistrement-avertissement", size: CGSize(width: 900, height: 700), appearance: .aqua)

        // 6. Échec au démarrage : micro refusé.
        let denied = try Self.makeEnvironment(sources: Self.speechSources(microphoneError: .microphoneDenied))
        try await Self.addSampleLibrary(to: denied)
        await denied.recorder.start(RecordingConfiguration(mode: .call))
        #expect(denied.recorder.failure?.settingsURL == RecordingPermissions.microphoneSettingsURL)
        try await capture(ContentView(), env: denied, name: "17-echec-micro", size: CGSize(width: 1100, height: 700), appearance: .aqua)

        // 7. Réglages › Enregistrement.
        Self.snapshotDefaults.set("Alex", forKey: UserSettings.firstNameKey)
        Self.snapshotDefaults.set(SettingsView.Pane.recording.rawValue, forKey: SettingsView.paneKey)
        try await capture(SettingsView(), env: panelEnv, name: "18-reglages-enregistrement", size: CGSize(width: 640, height: 520), appearance: .aqua)
        try await capture(RecordingSettingsView(), env: panelEnv, name: "18b-reglages-enregistrement-volet", size: CGSize(width: 600, height: 440), appearance: .aqua)

        // 8. L'icône de la barre des menus, en grand puis à sa taille, sur barre claire et sombre.
        try await capture(Self.menuBarIconGallery(), env: panelEnv, name: "19-icone-barre-des-menus", size: CGSize(width: 560, height: 300), appearance: .aqua)

        // 9. Raccourci déjà pris : dit dans les Réglages, et pas affiché ailleurs.
        var taken = panelEnv
        taken.shortcuts = Self.makeShortcuts(available: false)
        #expect(taken.shortcuts.activeDisplay == nil)
        try await capture(RecordingSettingsView(), env: taken, name: "18c-reglages-raccourci-pris", size: CGSize(width: 600, height: 480), appearance: .aqua)
        try await capture(MenuBarPanel().background(Color(nsColor: .windowBackgroundColor)), env: taken,
                          name: "16d-barre-des-menus-sans-raccourci", size: CGSize(width: 270, height: 130), appearance: .aqua)

        // 10. Le HUD du raccourci, dans chaque cas, sur fond clair et sombre.
        try await capture(Self.hudGallery(), env: panelEnv, name: "20-hud-raccourci", size: CGSize(width: 520, height: 420), appearance: .aqua)
        try await capture(Self.hudGallery(), env: panelEnv, name: "20b-hud-raccourci-sombre", size: CGSize(width: 520, height: 420), appearance: .darkAqua)

        // 11. Échec à l'arrêt, audio gardé : bandeau au-dessus de l'enregistrement sélectionné, avec « Réessayer ».
        let kept = try Self.makeEnvironment()
        try await Self.addSampleLibrary(to: kept)
        kept.appState.selection = kept.store.recordings.first?.id
        let folder = FileManager.default.temporaryDirectory.appending(path: "earfox-snap-kept-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appending(path: RecordingTrack.microphone.captureFileName))
        kept.recorder.showFailureForSnapshot(.stop(RecordingError.writeFailed("disque plein"), folder: folder))
        try await capture(ContentView(), env: kept, name: "21-echec-arret-bandeau", size: CGSize(width: 1100, height: 700), appearance: .aqua)
        try? FileManager.default.removeItem(at: folder)

        // 12. Captures interrompues non récupérées : bandeau discret.
        let lost = [URL(fileURLWithPath: "/tmp/a"), URL(fileURLWithPath: "/tmp/b")]
        let banners = VStack(spacing: 0) {
            FailedRecoveriesBanner(folders: lost)
            FailedRecoveriesBanner(folders: [lost[0]])
            Spacer()
        }
        .background(Color(nsColor: .windowBackgroundColor))
        try await capture(banners, env: panelEnv, name: "22-recuperation-echouee", size: CGSize(width: 760, height: 200), appearance: .aqua)
        try await capture(banners, env: panelEnv, name: "22b-recuperation-echouee-sombre", size: CGSize(width: 760, height: 200), appearance: .darkAqua)

        print("SNAPSHOTS| \(Self.outputFolder.path)")
    }

    /// Un appel et une réunion enregistrés, et un import : pour voir les icônes d'origine dans la barre latérale.
    static func addSampleLibrary(to env: Environment) async throws {
        let imported = try await env.store.importAudio(from: Fixtures.dialogue)
        env.store.rename(imported.id, to: "Interview podcast")
        for (mode, minutesAgo) in [(RecordingMode.call, 90.0), (.inPerson, 240.0)] {
            let id = UUID()
            let folder = env.store.folderURL(for: id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: Fixtures.dialogue, to: folder.appending(path: RecordingFiles.mix))
            let recording = try env.store.addCapturedRecording(RecordedTracks(
                folder: folder, mode: mode, startedAt: .now.addingTimeInterval(-minutesAgo * 60), duration: 1_260,
                microphone: nil, system: nil, recovered: false
            ))
            env.store.modify(recording.id) { $0.status = .transcribed }
        }
    }

    /// Le renard de la barre des menus : le tracé en grand, puis l'icône réelle sur des barres claire et sombre.
    static func menuBarIconGallery() -> some View {
        let big = NSImage(size: NSSize(width: 144, height: 144), flipped: true) { _ in
            NSGraphicsContext.current?.cgContext.scaleBy(x: 8, y: 8)
            NSColor.black.setFill()
            FoxGlyph.foxPath().fill()
            return true
        }
        func bar(_ dark: Bool) -> some View {
            HStack(spacing: 18) {
                StatusImage(image: FoxGlyph.idle, dark: dark)
                StatusImage(image: FoxGlyph.recording, dark: dark)
                StatusImage(image: FoxGlyph.busy, dark: dark)
                Image(systemName: "wifi")
                Image(systemName: "battery.75percent")
            }
            .padding(.horizontal, 14)
            .frame(height: 24)
            .background(dark ? Color(white: 0.16) : Color(white: 0.93))
            .environment(\.colorScheme, dark ? .dark : .light)
        }
        return HStack(spacing: 30) {
            Image(nsImage: big)
            VStack(spacing: 20) {
                bar(false)
                bar(true)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    /// Le HUD du raccourci global, pour chaque retour.
    static func hudGallery() -> some View {
        let cases: [RecordingController.Feedback] = [.started(.call), .started(.inPerson), .stopped(754), .queued, .cancelled, .failed]
        return VStack(spacing: 0) {
            ForEach(cases.indices, id: \.self) { index in
                RecordingHUDView(feedback: cases[index])
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LinearGradient(colors: [Theme.peach.opacity(0.5), .blue.opacity(0.25)], startPoint: .topLeading, endPoint: .bottomTrailing))
    }

    /// Une image dessinée par AppKit avec l'apparence d'une barre des menus claire ou sombre, comme dans la barre.
    struct StatusImage: NSViewRepresentable {
        let image: NSImage
        let dark: Bool

        func makeNSView(context: Context) -> NSImageView {
            let view = NSImageView(image: image)
            view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            view.contentTintColor = image.isTemplate ? (dark ? .white : .black) : nil
            return view
        }

        func updateNSView(_ view: NSImageView, context: Context) {}
    }

    /// Ouvrir, fermer et rouvrir l'inspecteur avec une carte ouverte, dans une fenêtre dimensionnée comme celle de l'app.
    /// Régression : l'inspecteur posé après la barre de lecture faisait boucler la mise en page (exception AppKit
    /// « Update Constraints in Window »), ce qui fermait l'app.
    @Test(.enabled(if: SnapshotTests.enabled))
    func inspectorToggleKeepsLayoutStable() async throws {
        defer { UserDefaults.standard.removePersistentDomain(forName: Self.defaultsSuite) }
        let env = try Self.makeEnvironment()
        let demo = try await Self.makeReviewDemo(in: env)
        env.appState.selection = demo.recordingID
        let window = show(ContentView(), env: env, size: CGSize(width: 1100, height: 720), appearance: .aqua, fixedFrame: false)
        defer { close(window) }
        try await Task.sleep(for: .seconds(2))
        env.appState.openReviewItem(try #require(env.store.cachedReview(for: demo.recordingID)?.item(demo.questionID)), scroll: false)
        try await Task.sleep(for: .seconds(1))
        for presented in [true, false, true] {
            withAnimation(Theme.spring) { env.appState.isInspectorPresented = presented }
            try await Task.sleep(for: .seconds(1.2))
        }
        // Arrivé ici sans exception : la mise en page est stable.
        #expect(env.appState.isInspectorPresented)
        #expect(env.appState.openReviewItemID == demo.questionID)
    }

    /// Un clic sur une ligne « À vérifier » de l'inspecteur ouvre la carte de la proposition et fait défiler jusqu'à elle.
    /// (Les clics simulés n'atteignent que les boutons : un lien dans le texte ne se teste pas ainsi.)
    @Test(.enabled(if: SnapshotTests.enabled))
    func inspectorRowOpensCard() async throws {
        defer { UserDefaults.standard.removePersistentDomain(forName: Self.defaultsSuite) }
        let env = try Self.makeEnvironment()
        let demo = try await Self.makeReviewDemo(in: env)
        let recording = try #require(env.store.recording(demo.recordingID))
        let review = try #require(env.store.cachedReview(for: demo.recordingID))
        let view = ReviewInspector(recording: recording, transcript: demo.transcript, review: review)
            .frame(width: 300, height: 520, alignment: .top)

        let window = show(view, env: env, size: CGSize(width: 300, height: 520), appearance: .aqua)
        defer { close(window) }
        try await Task.sleep(for: .seconds(1))
        let host = try #require(window.contentView)
        // La première ligne est sous le titre de la section ; on descend jusqu'à elle.
        for y in stride(from: 95.0, through: 150.0, by: 8.0) where env.appState.openReviewItemID == nil {
            await Self.click(at: CGPoint(x: 80, y: y), in: host, window: window)
        }
        #expect(env.appState.openReviewItemID == demo.questionID, "la première ligne ouvre la question")
        #expect(env.appState.reviewScrollRequest?.segmentID == demo.transcript.segments[1].id, "et fait défiler jusqu'à elle")
    }

    /// Fenêtre de capture qui se comporte comme la fenêtre au premier plan (l'app hôte des tests ne l'est pas) :
    /// les clics simulés lui parviennent et les contrôles s'affichent comme dans l'app active.
    final class SnapshotWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var isKeyWindow: Bool { true }
        /// Reste hors de l'écran : sans ça, AppKit ramène une fenêtre à barre de titre sur l'écran visible
        /// et les captures apparaissent au premier plan pendant les tests.
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    /// Clic simulé, passé par la file d'événements de l'app ; `point` est en coordonnées SwiftUI (`.global`),
    /// à partir du coin haut gauche de `view`.
    static func click(at point: CGPoint, in view: NSView, window: NSWindow) async {
        let location = view.convert(NSPoint(x: point.x, y: view.isFlipped ? point.y : view.bounds.height - point.y), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let event = NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ) {
                NSApp.postEvent(event, atStart: false)
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        try? await Task.sleep(for: .milliseconds(250))
    }

    static func keyEvent(_ characters: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags, window: NSWindow) -> NSEvent? {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode
        )
    }

    struct ReviewDemo {
        var recordingID: UUID
        var transcript: Transcript
        var correctionID: UUID
        var questionID: UUID
        var suggestionID: UUID
        var dismissedID: UUID
    }

    /// Un enregistrement transcrit avec une relecture de démonstration : une correction appliquée, une question,
    /// une suggestion en attente et une suggestion ignorée. Glossaire de quelques termes.
    static func makeReviewDemo(in env: Environment) async throws -> ReviewDemo {
        let recording = try await env.store.importAudio(from: Fixtures.dialogue)
        env.store.rename(recording.id, to: "Point produit avec Julie")
        let transcript = sampleTranscript(lines: reviewLines)
        try env.store.saveRawTranscript(transcript, for: recording.id)
        env.store.modify(recording.id) {
            $0.status = .transcribed
            $0.engineID = transcript.engineID
            $0.engineName = transcript.engineName
            $0.languageCode = "fr"
            $0.speakers = TranscriptBuilder.makeSpeakers(for: transcript)
            $0.context = "Démo d'Earfox à Julie."
        }
        env.store.renameSpeaker("S2", in: recording.id, to: "Julie")

        let segments = transcript.segments
        let correction = ReviewItem(
            level: .correction, segmentID: segments[0].id, wordRange: range(of: "Air Fox.", in: segments[0]),
            original: "Air Fox.", replacement: "Earfox.",
            reason: "C'est le nom de l'app, donné dans le contexte.", glossaryTerm: "Earfox"
        )
        let question = ReviewItem(
            level: .question, segmentID: segments[1].id, wordRange: range(of: "Marc Hello", in: segments[1]),
            original: "Marc Hello", replacement: "Marc Hélou", alternatives: ["Marcello", "Marc Ello"],
            reason: "Un nom propre que je ne connais pas.", question: "Qui Julie cite-t-elle ici ?"
        )
        let dismissed = ReviewItem(
            level: .suggestion, segmentID: segments[2].id, wordRange: range(of: "Whisper", in: segments[2]),
            original: "Whisper", replacement: "WhisperKit",
            reason: "Nom exact de la bibliothèque utilisée.", decision: .rejected, decidedAt: .now
        )
        let suggestion = ReviewItem(
            level: .suggestion, segmentID: segments[4].id, wordRange: range(of: "élevant l'abs,", in: segments[4]),
            original: "élevant l'abs,", replacement: "ElevenLabs,",
            reason: "Sans doute le service de transcription ElevenLabs.", glossaryTerm: "ElevenLabs"
        )
        let review = Review(
            modelID: LLMCatalog.defaultModelID, modelName: "Claude Opus 5.5",
            transcriptCreatedAt: transcript.createdAt, context: "Démo d'Earfox à Julie.",
            items: [correction, question, dismissed, suggestion]
        )
        try env.store.saveReview(review, for: recording.id)

        env.glossary.add(term: "Earfox", misheard: ["Air Fox"], source: .review)
        env.glossary.add(term: "ElevenLabs", misheard: ["élevant l'abs", "11 labs"], note: "Transcription en ligne (Scribe)", source: .manual)
        env.glossary.add(term: "WhisperKit", source: .manual)
        env.glossary.add(term: "Scribe", note: "Modèle de transcription d'ElevenLabs", source: .manual)

        return ReviewDemo(
            recordingID: recording.id, transcript: transcript,
            correctionID: correction.id, questionID: question.id,
            suggestionID: suggestion.id, dismissedID: dismissed.id
        )
    }

    static let reviewLines: [(String, String, TimeInterval)] = [
        ("speaker_0", "Salut Julie, merci d'avoir pris le temps. Je voulais te montrer où on en est sur Air Fox.", 0.0),
        ("speaker_1", "Avec plaisir ! Marc Hello m'a dit que la transcription marchait déjà en local, c'est ça ?", 5.9),
        ("speaker_0", "Oui, on utilise Whisper pour le texte et un second modèle pour savoir qui parle.", 11.6),
        ("speaker_1", "Et ça tourne entièrement sur le Mac, sans rien envoyer sur Internet ? (rires)", 17.1),
        ("speaker_0", "Exactement. Si on préfère, on peut aussi passer par élevant l'abs, c'est plus précis.", 22.0),
        ("speaker_1", "D'accord. Et pour la relecture, vous comptez utiliser Claude, non ?", 28.0),
        ("speaker_0", "Oui, c'est prévu pour la prochaine étape, avec un glossaire pour les noms propres.", 32.9),
        ("speaker_1", "Super, on se refait un point vendredi pour voir la démo ?", 38.5),
        ("speaker_0", "Parfait, vendredi à 10 h. À bientôt !", 42.4),
    ]

    /// Indices des mots `phrase` dans le tour de parole.
    static func range(of phrase: String, in segment: TranscriptSegment) -> Range<Int> {
        let target = phrase.split(separator: " ").map(String.init)
        let texts = segment.words.map(\.text)
        for start in 0...(texts.count - target.count) where Array(texts[start..<start + target.count]) == target {
            return start..<start + target.count
        }
        preconditionFailure("« \(phrase) » introuvable")
    }

    /// Chaque état de la ligne de relecture de l'en-tête.
    static func statusGallery(review: Review) -> some View {
        let model = LLMCatalog.model(id: LLMCatalog.defaultModelID)!
        var done = review
        done.items = review.items.map { item in
            var item = item
            if item.needsAttention { item.decision = .accepted }
            return item
        }
        var partial = review
        partial.unreviewedSegmentIDs = [UUID(), UUID(), UUID()]
        let rows: [(String, ReviewStatusContent)] = [
            ("À vérifier", ReviewStatusContent(state: .idle, review: review, model: model, isReady: true, onStart: {}, onCancel: {}, onOpenNext: {})),
            ("Tout vérifié", ReviewStatusContent(state: .idle, review: done, model: model, isReady: true, onStart: {}, onCancel: {}, onOpenNext: {})),
            ("En cours", ReviewStatusContent(state: .running(fraction: 0.4), review: nil, model: model, isReady: true, onStart: {}, onCancel: {}, onOpenNext: {})),
            ("En cours (sans progression)", ReviewStatusContent(state: .running(fraction: nil), review: nil, model: model, isReady: true, onStart: {}, onCancel: {}, onOpenNext: {})),
            ("Échec", ReviewStatusContent(state: .failed("Anthropic ne répond pas pour le moment. Réessaie plus tard."), review: nil, model: model, isReady: true, onStart: {}, onCancel: {}, onOpenNext: {})),
            ("Échec, relecture précédente gardée", ReviewStatusContent(state: .failed("Trop de demandes d'un coup. Réessaie dans un instant."), review: review, model: model, isReady: true, onStart: {}, onCancel: {}, onOpenNext: {})),
            ("Échec, clé manquante", ReviewStatusContent(state: .failed("Ajoute ta clé Anthropic dans Réglages › Clés API."), review: nil, model: model, isReady: false, onStart: {}, onCancel: {}, onOpenNext: {})),
            ("Pas relu", ReviewStatusContent(state: .idle, review: nil, model: model, isReady: true, onStart: {}, onCancel: {}, onOpenNext: {})),
            ("Pas relu, clé manquante", ReviewStatusContent(state: .idle, review: nil, model: model, isReady: false, onStart: {}, onCancel: {}, onOpenNext: {})),
            ("Relecture partielle", ReviewStatusContent(state: .idle, review: partial, model: model, isReady: true, onStart: {}, onCancel: {}, onOpenNext: {})),
        ]
        return VStack(alignment: .leading, spacing: 18) {
            ForEach(rows.indices, id: \.self) { index in
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: rows[index].0)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                    rows[index].1
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    /// Les cartes : correction appliquée, suggestion en attente, question tranchée, correction annulée.
    static func cardGallery(review: Review, transcript: Transcript) -> some View {
        let player = PlayerModel()
        func card(_ item: ReviewItem, hasNext: Bool = true) -> some View {
            let segment = transcript.segments.first { $0.id == item.segmentID }!
            return ReviewCard(
                item: item, recordingID: UUID(), words: segment.words,
                speakerName: segment.speakerID == "S2" ? "Julie" : "Speaker 1",
                player: player, hasNext: hasNext, onNext: {}, onClose: {}
            )
        }
        let items = review.items
        var answered = items.first { $0.level == .question }!
        answered.decision = .edited
        answered.userText = "Marc Hélou"
        var reverted = items.first { $0.level == .correction }!
        reverted.decision = .rejected
        return HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 24) {
                card(items.first { $0.level == .correction }!)
                card(items.first { $0.level == .suggestion && $0.decision == .pending }!)
                card(reverted, hasNext: false)
            }
            VStack(alignment: .leading, spacing: 24) {
                card(answered)
                card(items.first { $0.decision == .rejected }!, hasNext: false)
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Outils

    struct Environment {
        var store: LibraryStore
        var models: LocalModelManager
        var engines: EngineRegistry
        var coordinator: TranscriptionCoordinator
        var glossary: GlossaryStore
        var reviewer: ReviewCoordinator
        var formatter: FormattingCoordinator
        var appState: AppState
        var recorder: RecordingController
        var shortcuts: RecordingShortcutCenter
    }

    /// Faux raccourci inscrit : jamais de vrai raccourci global depuis les tests.
    final class FakeHotKey: HotKeyRegistration {
        func unregister() {}
    }

    /// `sources` : sources factices de l'enregistrement (muettes par défaut). Jamais `CaptureSourceFactory.live`.
    /// `formattingClient` : faux LLM de la mise en forme (sinon, aucun modèle prêt : règles fixes seules).
    static func makeEnvironment(sources: CaptureSourceFactory? = nil, formattingClient: (any LLMClient)? = nil) throws -> Environment {
        let root = FileManager.default.temporaryDirectory.appending(path: "earfox-snap-\(UUID().uuidString)", directoryHint: .isDirectory)
        let store = LibraryStore(rootURL: root)
        // Modèles et réglages à part : jamais les vrais modèles ni le vrai modèle actif de l'utilisateur.
        let models = LocalModelManager(
            root: FileManager.default.temporaryDirectory.appending(path: "earfox-snap-models-\(UUID().uuidString)", directoryHint: .isDirectory),
            defaults: UserDefaults(suiteName: Self.defaultsSuite)!
        )
        let engines = EngineRegistry(models: models)
        // Glossaire à part : jamais celui de l'utilisateur.
        let glossary = GlossaryStore(
            fileURL: FileManager.default.temporaryDirectory.appending(path: "earfox-snap-glossary-\(UUID().uuidString).json")
        )
        // Relecture sans clé ni réseau : aucune capture ne peut appeler un LLM.
        var services = ReviewServices()
        services.hasKey = { _ in false }
        services.apiKey = { _ in nil }
        services.autoRun = { false }
        let reviewer = ReviewCoordinator(store: store, glossary: glossary, services: services)
        let coordinator = TranscriptionCoordinator(store: store, engines: engines, glossary: glossary, reviewer: reviewer)
        // Vue choisie (Brut, Relu, Propre) gardée dans les réglages des captures, jamais ceux de l'utilisateur.
        let appState = AppState(defaults: snapshotDefaults)
        // Enregistrement avec des sources factices, sans transcription automatique.
        let recorder = RecordingController(
            store: store, coordinator: coordinator, appState: appState,
            session: RecordingSession(sources: sources ?? silentSources()),
            defaults: snapshotDefaults,
            readyEngine: { nil }
        )
        return Environment(
            store: store, models: models, engines: engines,
            coordinator: coordinator,
            glossary: glossary,
            reviewer: reviewer,
            formatter: FormattingCoordinator(library: store, services: formattingServices(client: formattingClient)),
            appState: appState,
            recorder: recorder,
            shortcuts: Self.makeShortcuts(available: true)
        )
    }

    /// Mise en forme sans Trousseau ni réseau : le faux LLM donné, ou aucun modèle prêt.
    static func formattingServices(client: (any LLMClient)?) -> FormattingServices {
        var services = FormattingServices()
        services.selectedModel = { LLMCatalog.model(id: LLMCatalog.defaultModelID)! }
        services.hasKey = { _ in client != nil }
        services.apiKey = { _ in client != nil ? "snapshot" : nil }
        services.localReadiness = { _ in .unavailable }
        services.makeClient = { _, _ in client ?? FormattingFakeLLM { _, _ in "" } }
        services.options = { FormattingOptions() }
        services.retryDelay = .zero
        return services
    }

    /// Raccourci factice, activé : inscrit, ou refusé (« déjà pris »).
    static func makeShortcuts(available: Bool) -> RecordingShortcutCenter {
        let center = RecordingShortcutCenter(
            defaults: snapshotDefaults,
            registrar: { _, _ in available ? FakeHotKey() : nil },
            action: {}
        )
        center.activate()
        return center
    }

    /// Sources factices muettes : aucun vrai micro, aucun tap, aucune demande d'autorisation.
    nonisolated static func silentSources() -> CaptureSourceFactory {
        CaptureSourceFactory(
            microphone: { _ in FakeSource(.microphone, segments: [], base: 0) },
            systemAudio: { _ in FakeSource(.system, segments: [], base: 0) }
        )
    }

    /// Sources factices au rythme réel qui « parlent » par bouffées, pour des niveaux vivants.
    nonisolated static func speechSources(duration: TimeInterval = 40, microphoneError: RecordingError? = nil) -> CaptureSourceFactory {
        let base = HostClock.now()
        func source(_ track: RecordingTrack, frequency: Double, seed: UInt64) -> FakeSource {
            var state = seed
            func random() -> Double {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Double(state >> 11) / Double(UInt64(1) << 53)
            }
            var segments: [FakeSegment] = []
            var time = 0.0
            while time < duration {
                let length = 0.08 + random() * 0.22
                if random() < 0.22 {
                    segments.append(.silence(from: time, duration: length))
                } else {
                    segments.append(.sine(frequency, from: time, duration: length, amplitude: Float(0.02 + random() * 0.4)))
                }
                time += length
            }
            return FakeSource(track, segments: segments, pacing: .realtime, base: base,
                              startError: track == .microphone ? microphoneError : nil)
        }
        let microphone = source(.microphone, frequency: 220, seed: 7)
        let system = source(.system, frequency: 330, seed: 42)
        return CaptureSourceFactory(microphone: { _ in microphone }, systemAudio: { _ in system })
    }

    /// Réglages des captures (@AppStorage), jamais ceux de l'utilisateur.
    static var snapshotDefaults: UserDefaults { UserDefaults(suiteName: defaultsSuite)! }

    func capture<V: View>(_ view: V, env: Environment, name: String, size: CGSize, appearance: NSAppearance.Name? = nil) async throws {
        let window = show(view, env: env, size: size, appearance: appearance)
        // Laisse SwiftUI charger, animer et dessiner.
        try await Task.sleep(for: .seconds(2.5))
        try snapshot(window, name: name)
        close(window)
    }

    /// Affiche la vue dans une fenêtre hors de l'écran, avec tout l'environnement de l'app.
    /// `fixedFrame` : la vue garde exactement `size` ; sinon elle se dimensionne comme dans l'app
    /// (fenêtre principale : 820 × 520 au minimum), utile quand des colonnes apparaissent.
    func show<V: View>(_ view: V, env: Environment, size: CGSize, appearance: NSAppearance.Name? = nil,
                       fixedFrame: Bool = true) -> NSWindow {
        let content = view
            .environment(env.store)
            .environment(env.models)
            .environment(env.engines)
            .environment(env.coordinator)
            .environment(env.glossary)
            .environment(env.reviewer)
            .environment(env.formatter)
            .environment(env.appState)
            .environment(env.recorder)
            .environment(env.shortcuts)
            .defaultAppStorage(Self.snapshotDefaults)
        let root = Group {
            if fixedFrame {
                content.frame(width: size.width, height: size.height)
            } else {
                content.frame(minWidth: 820, minHeight: 520)
            }
        }

        let host = NSHostingView(rootView: root)
        let window = SnapshotWindow(
            contentRect: NSRect(origin: CGPoint(x: -4000, y: -4000), size: size),
            styleMask: [.titled, .fullSizeContentView, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        // nil : apparence du système.
        if let appearance { window.appearance = NSAppearance(named: appearance) }
        window.contentView = host
        // Invisible à l'écran : macOS ramène les fenêtres sur l'écran malgré la position hors écran.
        // Transparente et traversée par la souris, elle reste dessinable (`cacheDisplay`) et reçoit les
        // événements envoyés par la file de l'app.
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.orderFrontRegardless()
        return window
    }

    func snapshot(_ window: NSWindow, name: String) throws {
        window.contentView?.layoutSubtreeIfNeeded()
        guard let frameView = window.contentView?.superview,
              let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds)
        else { throw CancellationError() }
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        let png = rep.representation(using: .png, properties: [:])
        try png?.write(to: Self.outputFolder.appending(path: "\(name).png"))
    }

    func close(_ window: NSWindow) {
        window.orderOut(nil)
        window.close()
    }

    /// `untranscribedLines` : répliques remplacées par un repère « passage non transcrit ».
    static func sampleTranscript(lines: [(String, String, TimeInterval)]? = nil, untranscribedLines: Set<Int> = []) -> Transcript {
        let lines = lines ?? defaultLines
        var labeled: [TranscriptBuilder.LabeledWord] = []
        for (line, (speaker, text, start)) in lines.enumerated() {
            if untranscribedLines.contains(line) {
                labeled.append(.init(word: .untranscribed(start: start, end: start + 4.4), speaker: speaker))
                continue
            }
            let words = text.split(separator: " ").map(String.init)
            let step = 4.4 / Double(max(words.count, 1))
            for (index, word) in words.enumerated() {
                let wordStart = start + Double(index) * step
                let isEvent = word.hasPrefix("(")
                labeled.append(.init(
                    word: TranscriptWord(text: word, start: wordStart, end: wordStart + step * 0.9,
                                         confidence: 0.95, kind: isEvent ? .audioEvent : .word),
                    speaker: speaker
                ))
            }
        }
        return Transcript(
            engineID: EngineRegistry.scribeID, engineName: "ElevenLabs Scribe v3",
            languageCode: "fr", segments: TranscriptBuilder.makeSegments(from: labeled)
        )
    }

    static let defaultLines: [(String, String, TimeInterval)] = [
        ("speaker_0", "Salut Julie, merci d'avoir pris le temps. Je voulais te montrer où on en est sur Earfox.", 0.0),
        ("speaker_1", "Avec plaisir ! Tu m'avais dit que la transcription marchait déjà en local, c'est ça ?", 5.9),
        ("speaker_0", "Oui, on utilise Whisper pour le texte et un second modèle pour savoir qui parle.", 11.6),
        ("speaker_1", "Et ça tourne entièrement sur le Mac, sans rien envoyer sur Internet ? (rires)", 17.1),
        ("speaker_0", "Exactement. Si on préfère, on peut aussi passer par ElevenLabs, c'est plus précis.", 22.0),
        ("speaker_1", "D'accord. Et pour la relecture, vous comptez utiliser Claude, non ?", 28.0),
        ("speaker_0", "Oui, c'est prévu pour la prochaine étape, avec un glossaire pour les noms propres.", 32.9),
        ("speaker_1", "Super, on se refait un point vendredi pour voir la démo ?", 38.5),
        ("speaker_0", "Parfait, vendredi à 10 h. À bientôt !", 42.4),
    ]
}
