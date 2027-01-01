import Foundation
import Testing
import UniformTypeIdentifiers
@testable import Earfox

/// Cas limites de l'export, versions disponibles, échappement, noms de fichiers, et sous-titres relus par un petit
/// lecteur indépendant (ordre, chevauchement, durées, longueur des lignes).
@Suite("Export : cas limites")
struct ExportEdgeCaseTests {
    typealias F = ExportFixtures

    private func source(_ transcript: Transcript, recording: Recording = F.makeRecording(), review: Review? = nil, formatted: FormattedTranscript? = nil) -> ExportSource {
        ExportSource(recording: recording, transcript: transcript, review: review, formatted: formatted)
    }

    /// Exporte en SRT et en VTT, relit les deux fichiers, vérifie qu'ils respectent toutes les règles et renvoie les
    /// sous-titres VTT (sans le nom en tête de ligne, qui en SRT prend de la place et peut changer les coupes).
    @discardableResult
    private func checkedSubtitles(_ source: ExportSource, _ version: ExportVersion = .raw, sourceLocation: SourceLocation = #_sourceLocation) throws -> [ReadCue] {
        let srt = try SubtitleReader.readSRT(try F.export(.srt, version, source: source).text)
        let vtt = try SubtitleReader.readVTT(try F.export(.vtt, version, source: source).text)
        #expect(SubtitleReader.problems(srt) == [], sourceLocation: sourceLocation)
        #expect(SubtitleReader.problems(vtt) == [], sourceLocation: sourceLocation)
        return vtt
    }

    // MARK: - Versions

    @Test("Versions disponibles (Propre toujours, avec les règles fixes seules s'il le faut) et version par défaut")
    func availableVersions() {
        let bare = source(F.transcript)
        #expect(TranscriptExporter.availableVersions(for: bare) == [.raw, .clean])
        #expect(TranscriptExporter.defaultVersion(for: bare) == .clean)

        let reviewed = source(F.transcript, review: F.review)
        #expect(TranscriptExporter.availableVersions(for: reviewed) == [.raw, .reviewed, .clean])
        #expect(TranscriptExporter.defaultVersion(for: reviewed) == .clean)

        #expect(TranscriptExporter.availableVersions(for: F.source) == [.raw, .reviewed, .clean])
        #expect(TranscriptExporter.defaultVersion(for: F.source) == .clean)

        // Mise en forme sans relecture : brute et propre.
        let formattedOnly = source(F.transcript, formatted: FormattingEngine.rulesOnly(transcript: F.transcript, review: nil, options: FormattingOptions()))
        #expect(TranscriptExporter.availableVersions(for: formattedOnly) == [.raw, .clean])
    }

    @Test("Relecture ou mise en forme d'une autre version de la transcription : ignorées")
    func staleLayers() throws {
        var transcript = F.transcript
        transcript.createdAt = F.transcriptCreatedAt.addingTimeInterval(3600)
        let stale = source(transcript, recording: F.recording, review: F.review, formatted: F.formatted)
        #expect(TranscriptExporter.availableVersions(for: stale) == [.raw, .clean])

        // « Relue » demandée sans relecture valable : la version brute, dite comme telle.
        let reviewed = try F.export(.plainText, .reviewed, source: stale)
        #expect(reviewed.version == .raw)
        #expect(reviewed.text.contains("élevant labs"))
        #expect(!(try F.export(.markdown, .reviewed, source: stale).text.contains("relu par")))

        // « Propre » : règles fixes seules, sans la correction ni le paragraphe de l'ancienne mise en forme.
        let clean = try F.export(.plainText, .clean, source: stale)
        #expect(clean.version == .clean)
        #expect(clean.text.contains("Speaker 2 (0:02) : Oui. (rires) On a signé avec élevant labs hier.\n"))
    }

    @Test("Propre sans mise en forme : règles fixes seules, options comprises")
    func cleanWithoutFormatting() throws {
        let reviewed = source(F.transcript, recording: F.recording, review: F.review)
        let file = try F.export(.plainText, .clean, source: reviewed)
        #expect(file.version == .clean)
        #expect(file.text == """
            Julie (0:00) : Bonjour à tous, on commence.

            Speaker 2 (0:02) : Oui. (rires) On a signé avec ElevenLabs hier.

            Julie (0:07) : [passage non transcrit 0:07–0:09] D'accord… parfait.

            """)

        let tics = source(F.transcript([("S1", "Du coup on y va.")]))
        var options = F.options()
        #expect(try F.export(.plainText, .clean, source: tics, options: options).text == "Speaker 1 (0:00) : Du coup on y va.\n")
        options.formattingOptions = FormattingOptions(removeLexicalTics: true)
        #expect(try F.export(.plainText, .clean, source: tics, options: options).text == "Speaker 1 (0:00) : On y va.\n")
    }

    @Test("Propre : la mise en forme suit les décisions de relecture prises depuis")
    func cleanFollowsCurrentReview() throws {
        var review = F.review
        review.items[0].decision = .rejected
        let source = ExportSource(recording: F.recording, transcript: F.transcript, review: review, formatted: F.formatted)
        let text = try F.export(.plainText, .clean, source: source).text
        // Le tour retombe sur les règles fixes avec le texte d'origine ; les mots inchangés gardent la mise en forme
        // du LLM (ici, le paragraphe avant « On »).
        #expect(text.contains("Speaker 2 (0:02) : Oui. (rires)\nOn a signé avec élevant labs hier.\n"))
        #expect(!text.contains("ElevenLabs"))
        // Les autres tours gardent leur mise en forme.
        #expect(text.contains("D'accord… parfait."))
    }

    @Test("Texte propre et relu identiques à ceux de la mise en forme (FormattingRenderer)")
    func matchesFormattingRenderer() throws {
        let clean = TranscriptExporter.content(version: .clean, options: F.options(), source: F.source)
        let reconciled = try #require(F.formatted.reconciled(with: F.transcript, review: F.review))
        let expectedClean = FormattingRenderer.cleanTurns(reconciled, transcript: F.transcript, review: F.review)
        #expect(clean.turns.map(\.paragraphs) == expectedClean.map(\.paragraphs))

        let reviewed = TranscriptExporter.content(version: .reviewed, options: F.options(), source: F.source)
        let expectedReviewed = FormattingRenderer.reviewedTurns(transcript: F.transcript, review: F.review)
        #expect(reviewed.turns.map(\.paragraphs) == expectedReviewed.map(\.paragraphs))
    }

    @Test("Relecture partielle : « relu en partie par »")
    func partialReview() throws {
        var review = F.review
        review.unreviewedSegmentIDs = [F.turnC]
        let source = ExportSource(recording: F.recording, transcript: F.transcript, review: review)
        let markdown = try F.export(.markdown, .reviewed, source: source).text
        #expect(markdown.contains(" · relu en partie par Claude Opus 5.5\n"))
        let document = try ExportJSON.decoder.decode(EarfoxExportDocument.self, from: try F.export(.json, .reviewed, source: source).data)
        #expect(document.review?.partial == true)
    }

    // MARK: - Contenu

    @Test("Passage non transcrit : écrit en clair, sous-titre à part, gardé en JSON")
    func untranscribedPassage() throws {
        let transcript = F.transcript([("S1", "Bonjour […] | à demain."), ("S2", "[…]")])
        let source = self.source(transcript)
        #expect(try F.export(.plainText, .clean, source: source).text == """
            Speaker 1 (0:00) : Bonjour [passage non transcrit 0:00–0:01] à demain.

            Speaker 2 (0:04) : [passage non transcrit 0:04–0:05]

            """)
        let cues = try checkedSubtitles(source, .clean)
        #expect(cues.map(\.lines) == [["Bonjour"], ["[passage non transcrit]"], ["à demain."], ["[passage non transcrit]"]])
        #expect(cues.map(\.voice) == ["Speaker 1", "Speaker 1", "Speaker 1", "Speaker 2"])

        let document = try ExportJSON.decoder.decode(EarfoxExportDocument.self, from: try F.export(.json, .clean, source: source).data)
        let passage = try #require(document.turns[1].words.first)
        #expect(passage.kind == .untranscribed)
        #expect(passage.text == "")
        #expect(passage.start == 4.3 && passage.end == 5.3)
    }

    @Test("Sons gardés dans toutes les versions")
    func soundsKept() throws {
        let source = self.source(F.transcript([("S1", "(rires) Euh c'est drôle (applaudissements)")]))
        for version in ExportVersion.allCases {
            let text = try F.export(.plainText, version, source: source).text
            #expect(text.contains("(rires)") && text.contains("(applaudissements)"), "\(version)")
            let cues = try checkedSubtitles(source, version)
            #expect(cues.flatMap(\.lines).joined(separator: " ").contains("(applaudissements)"))
        }
        #expect(try F.export(.plainText, .clean, source: source).text == "Speaker 1 (0:00) : (rires) C'est drôle (applaudissements)\n")
        let document = try ExportJSON.decoder.decode(EarfoxExportDocument.self, from: try F.export(.json, .raw, source: source).data)
        #expect(document.turns[0].words.map(\.kind) == [.audioEvent, .word, .word, .word, .audioEvent])
    }

    @Test("Tour vide : sauté dans tous les formats")
    func emptyTurns() throws {
        let transcript = Transcript(
            engineID: "test", engineName: "Test", languageCode: "fr", createdAt: F.transcriptCreatedAt,
            segments: [
                TranscriptSegment(speakerID: "S1", words: [F.word("Bonjour.", 0, 0.5)]),
                TranscriptSegment(speakerID: "S2", words: []),
                TranscriptSegment(speakerID: "S2", words: [F.word("", 1, 1.2), F.word(" ", 1.3, 1.4)]),
                TranscriptSegment(speakerID: "S1", words: [F.word("Au", 2, 2.2), F.word("revoir.", 2.3, 2.6)]),
            ]
        )
        let source = self.source(transcript)
        #expect(try F.export(.plainText, .raw, source: source).text == "Speaker 1 (0:00) : Bonjour.\n\nSpeaker 1 (0:02) : Au revoir.\n")
        let markdown = try F.export(.markdown, .raw, source: source).text
        #expect(!markdown.contains("Speaker 2"))
        #expect(try checkedSubtitles(source).count == 2)
        let document = try ExportJSON.decoder.decode(EarfoxExportDocument.self, from: try F.export(.json, .raw, source: source).data)
        #expect(document.turns.count == 2)

        // Version propre : un tour dont tous les mots sont retirés disparaît aussi.
        var formatted = FormattingEngine.rulesOnly(transcript: transcript, review: nil, options: FormattingOptions())
        for index in formatted.turns[3].tokens.indices { formatted.turns[3].tokens[index].removed = true }
        let clean = ExportSource(recording: F.makeRecording(), transcript: transcript, formatted: formatted)
        #expect(try F.export(.plainText, .clean, source: clean).text == "Speaker 1 (0:00) : Bonjour.\n")
        #expect(try F.export(.srt, .clean, source: clean).text == "1\n00:00:00,000 --> 00:00:01,000\nSpeaker 1 : Bonjour.\n")
    }

    @Test("Transcription vide")
    func emptyTranscript() throws {
        let transcript = Transcript(engineID: "test", engineName: "Test", languageCode: nil, createdAt: F.transcriptCreatedAt, segments: [])
        let source = self.source(transcript)
        #expect(try F.export(.plainText, .raw, source: source).text == "")
        #expect(try F.export(.srt, .raw, source: source).text == "")
        #expect(try F.export(.vtt, .raw, source: source).text == "WEBVTT\n")
        #expect(try F.export(.markdown, .raw, source: source).text == "# Essai\n\n11 décembre 2026 à 14:30 · Test\n")
        let document = try ExportJSON.decoder.decode(EarfoxExportDocument.self, from: try F.export(.json, .raw, source: source).data)
        #expect(document.turns.isEmpty && document.speakers.isEmpty)
    }

    @Test("Mot très long : intact dans le texte, coupé en lignes de 42 caractères dans les sous-titres")
    func veryLongWord() throws {
        let long = String(repeating: "abcdefghij", count: 10)
        let source = self.source(F.transcript([("S1", "Voici le mot \(long) fin.")]))
        #expect(try F.export(.plainText, .raw, source: source).text == "Speaker 1 (0:00) : Voici le mot \(long) fin.\n")
        let cues = try checkedSubtitles(source)
        #expect(cues.flatMap(\.lines).joined().replacingOccurrences(of: " ", with: "").contains(long))
        let srt = try SubtitleReader.readSRT(try F.export(.srt, .raw, source: source).text)
        #expect(srt.flatMap(\.lines).allSatisfy { $0.count <= 42 })
        #expect(srt.first?.lines.first == "Speaker 1 : Voici le mot")
    }

    @Test("Speaker sans nom : « Speaker 2 » partout")
    func unnamedSpeaker() throws {
        let recording = F.makeRecording(speakers: [Speaker(id: "S1", name: "Julie", colorIndex: 0), Speaker(id: "S2", name: "  ", colorIndex: 1)])
        let source = self.source(F.transcript([("S1", "Salut."), ("S2", "Bonjour."), ("S3", "Coucou.")]), recording: recording)
        #expect(try F.export(.plainText, .raw, source: source).text == """
            Julie (0:00) : Salut.

            Speaker 2 (0:01) : Bonjour.

            Speaker 3 (0:02) : Coucou.

            """)
        #expect(try F.export(.markdown, .raw, source: source).text.contains("\n**Speaker 2** · 0:01\n"))
        #expect(try checkedSubtitles(source).map(\.voice) == ["Julie", "Speaker 2", "Speaker 3"])
        #expect(try F.export(.srt, .raw, source: source).text.contains("\nSpeaker 2 : Bonjour.\n"))
        let document = try ExportJSON.decoder.decode(EarfoxExportDocument.self, from: try F.export(.json, .raw, source: source).data)
        #expect(document.speakers == [
            .init(id: "S1", name: "Julie", isNamed: true),
            .init(id: "S2", name: "Speaker 2", isNamed: false),
            .init(id: "S3", name: "Speaker 3", isNamed: false),
        ])
    }

    @Test("Caractères spéciaux dans le titre et les noms")
    func specialCharacters() throws {
        let title = #"Réunion : budget/2027 *final* <v2>? "ok" | fin."#
        let name = "Zoé & <Co>\n*RH*"
        let recording = F.makeRecording(title: title, speakers: [Speaker(id: "S1", name: name, colorIndex: 0)])
        let source = self.source(F.transcript([("S1", "Le *point* <b>clé</b> & le reste.")]), recording: recording)

        #expect(try F.export(.markdown, .raw, source: source).fileName == "Réunion - budget-2027 final v2 ok - fin.md")
        #expect(try F.export(.plainText, .raw, source: source).text == "Zoé & <Co> *RH* (0:00) : Le *point* <b>clé</b> & le reste.\n")
        #expect(try F.export(.markdown, .raw, source: source).text == #"""
            # Réunion : budget/2027 \*final\* \<v2\>? "ok" | fin.

            11 décembre 2026 à 14:30 · 2\#u{202F}s · français · Test

            **Zoé & \<Co\> \*RH\*** · 0:00

            Le \*point\* \<b\>clé\</b\> & le reste.

            """#)
        #expect(try F.export(.srt, .raw, source: source).text == """
            1
            00:00:00,000 --> 00:00:02,300
            Zoé & <Co> *RH* : Le *point*
            <b>clé</b> & le reste.

            """)
        #expect(try F.export(.vtt, .raw, source: source).text == """
            WEBVTT

            00:00:00.000 --> 00:00:02.300
            <v Zoé &amp; &lt;Co&gt; *RH*>Le *point* &lt;b&gt;clé&lt;/b&gt; &amp; le reste.

            """)
        let cues = try checkedSubtitles(source)
        #expect(cues.first?.voice == "Zoé & <Co> *RH*")
        #expect(cues.first?.lines == ["Le *point* <b>clé</b> & le reste."])
        let document = try ExportJSON.decoder.decode(EarfoxExportDocument.self, from: try F.export(.json, .raw, source: source).data)
        #expect(document.recording.title == title)
        #expect(document.speakers.first?.name == "Zoé & <Co> *RH*")
    }

    @Test("Transcription d'un seul mot : un sous-titre d'une seconde")
    func singleWord() throws {
        let source = self.source(F.transcript([("S1", "Bonjour.")]))
        #expect(try F.export(.plainText, .raw, source: source).text == "Speaker 1 (0:00) : Bonjour.\n")
        #expect(try F.export(.srt, .raw, source: source).text == "1\n00:00:00,000 --> 00:00:01,000\nSpeaker 1 : Bonjour.\n")
        #expect(try F.export(.vtt, .clean, source: source).text == "WEBVTT\n\n00:00:00.000 --> 00:00:01.000\n<v Speaker 1>Bonjour.\n")
        let document = try ExportJSON.decoder.decode(EarfoxExportDocument.self, from: try F.export(.json, .raw, source: source).data)
        #expect(document.turns.map(\.text) == ["Bonjour."])
        #expect(document.turns.first?.words.count == 1)
    }

    @Test("Horodatages identiques : sous-titres dans l'ordre, sans chevauchement")
    func identicalTimestamps() throws {
        let words = { (texts: [String]) in texts.map { F.word($0, 5, 5) } }
        let transcript = Transcript(
            engineID: "test", engineName: "Test", languageCode: "fr", createdAt: F.transcriptCreatedAt,
            segments: [
                TranscriptSegment(speakerID: "S1", words: words(["Un", "deux", "trois."])),
                TranscriptSegment(speakerID: "S2", words: words(Array(repeating: "mot", count: 40) + ["fin."])),
                TranscriptSegment(speakerID: "S1", words: words(["Quatre."])),
            ]
        )
        let source = self.source(transcript)
        let cues = try checkedSubtitles(source)
        #expect(cues.count == 5)
        #expect(cues.map(\.start) == [5000, 6000, 7000, 8000, 9000])
        #expect(cues.map(\.voice) == ["Speaker 1", "Speaker 2", "Speaker 2", "Speaker 2", "Speaker 1"])
        #expect(cues.last?.lines == ["Quatre."])
        #expect(try F.export(.plainText, .raw, source: source).text.hasPrefix("Speaker 1 (0:05) : Un deux trois.\n\nSpeaker 2 (0:05) : mot mot"))
    }

    @Test("Voix qui se chevauchent (appel) : sous-titres dans l'ordre, sans chevauchement")
    func overlappingTurns() throws {
        let long = (0..<25).map { F.word("mot\($0)", Double($0) * 0.4, Double($0) * 0.4 + 0.3) }
        let interruption = [F.word("Pardon,", 3.05, 3.3), F.word("vas-y.", 3.35, 3.6)]
        let transcript = Transcript(
            engineID: "test", engineName: "Test", languageCode: "fr", createdAt: F.transcriptCreatedAt,
            segments: [TranscriptSegment(speakerID: "S1", words: long), TranscriptSegment(speakerID: "S2", words: interruption)]
        )
        let cues = try checkedSubtitles(source(transcript))
        #expect(cues.contains { $0.voice == "Speaker 2" && $0.lines == ["Pardon, vas-y."] })
        #expect(cues.filter { $0.voice == "Speaker 1" }.flatMap(\.lines).joined(separator: " ").split(separator: " ").count == 25)
    }

    @Test("Long tour : sous-titres de 6 s au plus, coupés de préférence en fin de phrase")
    func cutsAtSentenceEnds() throws {
        let text = "Nous avons terminé la maquette hier soir. Les tests commencent lundi. "
            + "Ensuite nous enverrons la version finale au client avant vendredi."
        let source = self.source(F.transcript([("S1", text)]))
        let cues = try checkedSubtitles(source)
        #expect(cues.map(\.lines) == [
            ["Nous avons terminé la maquette hier soir.", "Les tests commencent lundi."],
            ["Ensuite nous enverrons la version", "finale au client avant vendredi."],
        ])

        // Sans fin de phrase : coupe après la dernière virgule, si elle garde au moins la moitié des mots.
        let commas = (1...30).map { $0 % 6 == 0 ? "mot\($0)," : "mot\($0)" }.joined(separator: " ")
        let cut = try checkedSubtitles(self.source(F.transcript([("S1", commas)])))
        #expect(cut.count > 1)
        #expect(cut.dropLast().allSatisfy { $0.lines.last?.hasSuffix(",") == true })
    }

    @Test("Un long silence coupe le sous-titre")
    func longSilenceCuts() throws {
        let cues = try checkedSubtitles(source(F.transcript([("S1", "Alors | | | on reprend.")])))
        #expect(cues.map(\.lines) == [["Alors"], ["on reprend."]])
        #expect(cues[1].start == 3400)
    }

    // MARK: - Markdown

    @Test("Markdown : rien ne devient lien, gras, liste, titre ou HTML")
    func markdownEscaping() {
        #expect(MarkdownText.escape("Le *gras* et _italique_ `code`") == #"Le \*gras\* et \_italique\_ \`code\`"#)
        #expect(MarkdownText.escape("[lien](http://x.fr) <b>html</b> ~barré~") == #"\[lien\](http://x.fr) \<b\>html\</b\> \~barré\~"#)
        #expect(MarkdownText.escape("# pas un titre") == ##"\# pas un titre"##)
        #expect(MarkdownText.escape("- pas une liste") == #"\- pas une liste"#)
        #expect(MarkdownText.escape("+ non plus") == #"\+ non plus"#)
        #expect(MarkdownText.escape("2027. Une année") == #"2027\. Une année"#)
        #expect(MarkdownText.escape("3) trois") == #"3\) trois"#)
        #expect(MarkdownText.escape("12.5 % de plus") == "12.5 % de plus")
        #expect(MarkdownText.escape("R&D, &amp; et &#233;") == ##"R&D, \&amp; et \&\#233;"##)
        #expect(MarkdownText.escape(#"C:\dossier coûte 5 $"#) == #"C:\\dossier coûte 5 \$"#)
        #expect(MarkdownText.escape("Ah ! Bon ? D'accord… « oui »") == "Ah ! Bon ? D'accord… « oui »")
    }

    @Test("Markdown : un paragraphe qui commence par un chiffre ou un tiret reste un paragraphe")
    func markdownParagraphStarts() throws {
        let source = self.source(F.transcript([("S1", "1. On commence."), ("S2", "- Oui.")]))
        let markdown = try F.export(.markdown, .raw, source: source).text
        #expect(markdown.contains("\n1\\. On commence.\n"))
        #expect(markdown.contains("\n\\- Oui.\n"))
    }

    // MARK: - Noms de fichiers

    @Test("Nom de fichier propre, sans caractère interdit")
    func fileNames() {
        #expect(TranscriptExporter.fileName(title: "Point produit avec Julie", format: .srt) == "Point produit avec Julie.srt")
        #expect(TranscriptExporter.fileName(title: "Réunion 12/12 : bilan", format: .plainText) == "Réunion 12-12 - bilan.txt")
        #expect(TranscriptExporter.fileName(title: "Quoi ?", format: .json) == "Quoi.json")
        #expect(TranscriptExporter.fileName(title: ".cache", format: .markdown) == "cache.md")
        #expect(TranscriptExporter.fileName(title: "Deux\nlignes\tet\u{0007}cloche", format: .vtt) == "Deux lignes et cloche.vtt")
        #expect(TranscriptExporter.fileName(title: "  ", format: .plainText) == "Transcription.txt")
        #expect(TranscriptExporter.fileName(title: "***", format: .plainText) == "Transcription.txt")
        #expect(TranscriptExporter.fileName(title: "Café 🦊", format: .plainText) == "Café 🦊.txt")
        let long = TranscriptExporter.fileName(title: String(repeating: "a", count: 300), format: .json)
        #expect(long == String(repeating: "a", count: 100) + ".json")
    }

    // MARK: - JSON

    @Test("JSON : stable, clés triées, dates ISO 8601, relisible")
    func jsonStability() throws {
        let first = try F.export(.json, .clean, source: F.source).text
        let second = try F.export(.json, .clean, source: F.source).text
        #expect(first == second)
        #expect(first.hasPrefix("{\n  \"earfoxExportVersion\" : 1,\n  \"recording\" : {\n    \"createdAt\" : \"2026-12-11T13:30:00Z\","))
        let document = try ExportJSON.decoder.decode(EarfoxExportDocument.self, from: Data(first.utf8))
        #expect(document.recording.createdAt == F.recordingCreatedAt)
        #expect(document.review?.createdAt == F.reviewCreatedAt)
        #expect(try F.export(.json, .clean, source: F.source).contentType == .json)
    }

    @Test("JSON : propositions avec leur état (acceptée, refusée, écrite à la main)")
    func jsonReviewStates() throws {
        var review = F.review
        review.items[0].decision = .edited
        review.items[0].userText = "Eleven Labs"
        review.items[1].decision = .accepted
        let source = ExportSource(recording: F.recording, transcript: F.transcript, review: review)
        let document = try ExportJSON.decoder.decode(EarfoxExportDocument.self, from: try F.export(.json, .reviewed, source: source).data)
        let items = try #require(document.review?.items)
        #expect(items.map(\.decision) == [.edited, .accepted])
        #expect(items.map(\.inEffect) == [true, true])
        #expect(items[0].userText == "Eleven Labs")
        #expect(document.turns[1].text == "Euh, oui. (rires) On a signé avec Eleven Labs avant-hier.")
        // Deux mots pour deux mots : chacun garde l'horodatage du mot qu'il remplace.
        let words = document.turns[1].words.filter { $0.reviewItemID == F.correctionID }
        #expect(words.map(\.text) == ["Eleven", "Labs"])
        #expect(words.map(\.start) == [5.5, 6])
    }

    // MARK: - Robustesse

    @Test("Long enregistrement (20 000 mots) : export complet sans lenteur", .timeLimit(.minutes(1)))
    func longRecording() throws {
        let sentence = "Alors on reprend le planning de la semaine, euh, avec les tests lundi et la livraison vendredi."
        let turns = (0..<400).map { (speaker: "S\($0 % 3 + 1)", text: Array(repeating: sentence, count: 3).joined(separator: " ")) }
        let transcript = F.transcript(turns)
        let source = self.source(transcript)
        let clock = ContinuousClock()
        let elapsed = try clock.measure {
            for format in ExportFormat.allCases {
                for version in [ExportVersion.raw, .clean] {
                    _ = try F.export(format, version, source: source)
                }
            }
        }
        #expect(elapsed < .seconds(20))
        let cues = try checkedSubtitles(source, .clean)
        #expect(cues.count > 400)
    }

    @Test("Transcriptions au hasard : sous-titres valides, JSON relisible, aucun mot perdu", arguments: 0..<40)
    func randomTranscripts(seed: UInt64) throws {
        var random = ExportRandom(seed: seed)
        let pool = ["Bonjour", "euh", "oui.", "Alors,", "d'accord", "(rires)", "très", "bien !", "ElevenLabs", "c'est-à-dire",
                    "<tag>", "&", "*gras*", "-->", "1.", "Zoé", "hum", "voilà.", "quoi ?", "là", "anticonstitutionnellement"]
        var time = Double(Int.random(in: 0...3, using: &random))
        var segments: [TranscriptSegment] = []
        for _ in 0..<Int.random(in: 1...8, using: &random) {
            var words: [TranscriptWord] = []
            for _ in 0..<Int.random(in: 0...60, using: &random) {
                switch Int.random(in: 0..<100, using: &random) {
                case 0..<3:
                    words.append(.untranscribed(start: time, end: time + Double.random(in: 0...12, using: &random)))
                case 3..<6:
                    words.append(F.word(String(repeating: "x", count: Int.random(in: 43...130, using: &random)), time, time + 0.5))
                default:
                    let duration = Int.random(in: 0..<10, using: &random) == 0 ? 0 : Double.random(in: 0.05...0.8, using: &random)
                    words.append(F.word(pool.randomElement(using: &random)!, time, time + duration))
                }
                // Parfois le même instant, parfois un long silence, parfois un retour en arrière (voix qui se chevauchent).
                switch Int.random(in: 0..<20, using: &random) {
                case 0: break
                case 1: time += Double.random(in: 2...8, using: &random)
                case 2: time = max(0, time - Double.random(in: 0...3, using: &random))
                default: time += Double.random(in: 0.1...0.7, using: &random)
                }
            }
            segments.append(TranscriptSegment(speakerID: "S\(Int.random(in: 1...3, using: &random))", words: words))
        }
        let transcript = Transcript(engineID: "test", engineName: "Test", languageCode: "fr", createdAt: F.transcriptCreatedAt, segments: segments)
        let source = self.source(transcript, recording: F.makeRecording(speakers: [Speaker(id: "S1", name: "Julie Dupont-Martin de la Grange", colorIndex: 0)]))

        for version in [ExportVersion.raw, .clean] {
            let cues = try checkedSubtitles(source, version)
            let content = TranscriptExporter.content(version: version, options: F.options(), source: source)
            let visibleWords = content.turns.flatMap(\.words).count
            #expect(cues.isEmpty == (visibleWords == 0))
            let document = try ExportJSON.decoder.decode(EarfoxExportDocument.self, from: try F.export(.json, version, source: source).data)
            #expect(document.turns.flatMap(\.words).count == visibleWords)
            #expect(try F.export(.plainText, version, source: source).text.isEmpty == (visibleWords == 0))
        }
        // Version brute : chaque caractère des mots se retrouve dans les sous-titres, ni plus ni moins (les voix qui
        // se chevauchent peuvent changer l'ordre des sous-titres, d'où la comparaison des caractères triés).
        let passage = ["[passage non transcrit]"]
        let subtitleCharacters = try checkedSubtitles(source).filter { $0.lines != passage }.flatMap(\.lines).joined().filter { !$0.isWhitespace }
        let wordCharacters = transcript.segments.flatMap(\.words).filter { $0.kind != .untranscribed }.map(\.text).joined().filter { !$0.isWhitespace }
        #expect(subtitleCharacters.sorted() == wordCharacters.sorted())
    }
}
