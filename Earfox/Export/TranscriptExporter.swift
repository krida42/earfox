import Foundation

/// Exporte une transcription en texte, Markdown, SRT, VTT ou JSON, dans la version choisie.
///
/// - Brute : les mots du moteur. Relue : les propositions de la relecture en vigueur appliquées
///   (`ReviewedText.words`). Propre : la mise en forme réconciliée avec la relecture actuelle
///   (`FormattedTranscript.reconciled`), ou les règles fixes seules (`FormattingEngine.rulesOnly`) s'il n'y en a pas.
/// - Un tour sans rien à montrer est sauté dans tous les formats.
/// - Les passages non transcrits restent visibles : « [passage non transcrit 0:03–0:16] » dans le texte et le
///   Markdown, « [passage non transcrit] » en sous-titre (un sous-titre à part), `kind: "untranscribed"` en JSON.
///   Les sons (« (rires) ») sont gardés tels quels.
nonisolated enum TranscriptExporter {
    // MARK: - Versions

    /// Versions disponibles, de la moins à la plus avancée : brute et propre toujours, relue s'il y a une relecture
    /// de cette transcription. Sans mise en forme de cette transcription, la version propre est faite avec les règles
    /// fixes seules (« euh » retirés, sans la ponctuation du modèle), comme l'aperçu de la vue Propre.
    static func availableVersions(for source: ExportSource) -> [ExportVersion] {
        var versions: [ExportVersion] = [.raw]
        if ReviewedText.applicableReview(source.review, for: source.transcript) != nil { versions.append(.reviewed) }
        versions.append(.clean)
        return versions
    }

    /// La version la plus avancée disponible (la propre).
    static func defaultVersion(for source: ExportSource) -> ExportVersion {
        availableVersions(for: source).last ?? .raw
    }

    // MARK: - Export

    /// Exporte `source` au format et dans la version demandés. Ne lève une erreur que si l'encodage JSON échoue.
    static func export(
        _ format: ExportFormat,
        version: ExportVersion,
        options: ExportOptions = ExportOptions(),
        source: ExportSource
    ) throws -> ExportedFile {
        let content = content(version: version, options: options, source: source)
        let text: String = switch format {
        case .plainText: plainText(content, options: options)
        case .markdown: markdown(content, options: options, source: source)
        case .srt: SubtitleBuilder.srt(content.turns, speakerNames: options.speakerNamesInSubtitles)
        case .vtt: SubtitleBuilder.vtt(content.turns, speakerNames: options.speakerNamesInSubtitles)
        case .json: try ExportJSON.encode(content, source: source)
        }
        return ExportedFile(
            format: format,
            version: content.version,
            text: text,
            fileName: fileName(title: source.recording.title, format: format)
        )
    }

    // MARK: - Contenu commun à tous les formats

    /// Un mot tel qu'exporté : visible dans la version choisie (les mots retirés de la version propre n'y sont pas).
    struct Word: Hashable, Sendable {
        /// Texte affiché, « … » d'une hésitation compris. Vide pour un passage non transcrit.
        var text: String
        var kind: TranscriptWord.Kind
        var start: TimeInterval
        var end: TimeInterval
        /// Confiance du moteur, pour un mot brut que rien n'a changé.
        var confidence: Double?
        /// Proposition de la relecture d'où vient ce mot.
        var reviewItemID: UUID?
        /// Un nouveau paragraphe commence à ce mot (version propre).
        var startsParagraph: Bool
    }

    /// Un tour de parole exporté, jamais vide.
    struct Turn: Hashable, Sendable {
        var segmentID: UUID
        var speakerID: String
        /// Nom du speaker sur une ligne (« Speaker 2 » s'il n'est pas nommé).
        var speakerName: String
        var start: TimeInterval
        var end: TimeInterval
        var words: [Word]
        /// Paragraphes (un seul hors version propre), passages non transcrits écrits en clair.
        var paragraphs: [String]
    }

    /// Ce qui est exporté, quel que soit le format.
    struct Content: Sendable {
        /// Version réellement exportée.
        var version: ExportVersion
        /// La relecture si elle porte sur cette transcription.
        var review: Review?
        var turns: [Turn]
    }

    static func content(version: ExportVersion, options: ExportOptions, source: ExportSource) -> Content {
        let transcript = source.transcript
        let review = ReviewedText.applicableReview(source.review, for: transcript)
        let effective: ExportVersion = version == .reviewed && review == nil ? .raw : version

        let formatted: FormattedTranscript? = effective == .clean
            ? source.formatted?.reconciled(with: transcript, review: review)
                ?? FormattingEngine.rulesOnly(transcript: transcript, review: review, options: options.formattingOptions)
            : nil
        let formattedTurns = Dictionary(
            (formatted?.turns ?? []).map { ($0.segmentID, $0) }, uniquingKeysWith: { first, _ in first }
        )
        // Propositions rangées par tour une seule fois : les chercher dans toute la relecture à chaque tour coûte
        // trop cher sur un long enregistrement.
        let items = effective == .raw ? [:] : ReviewedText.itemsBySegment(review)

        let turns = transcript.segments.compactMap { segment -> Turn? in
            let tokens: [FormattedToken] = switch effective {
            case .raw:
                ReviewedText.words(of: segment, items: []).map(token)
            case .reviewed:
                ReviewedText.words(of: segment, items: items[segment.id] ?? []).map(token)
            case .clean:
                formattedTurns[segment.id]?.tokens
                    ?? FormattingRules.apply(
                        to: ReviewedText.words(of: segment, items: items[segment.id] ?? []),
                        languageCode: transcript.languageCode,
                        options: formatted?.options ?? options.formattingOptions
                    )
            }
            let words = words(of: tokens, in: segment)
            guard !words.isEmpty else { return nil }
            return Turn(
                segmentID: segment.id,
                speakerID: segment.speakerID,
                speakerName: speakerName(segment.speakerID, in: source.recording),
                start: segment.start,
                end: segment.end,
                words: words,
                paragraphs: paragraphs(of: words, typography: effective == .clean ? transcript.languageCode ?? "" : nil)
            )
        }
        return Content(version: effective, review: review, turns: turns)
    }

    private static func token(_ word: ReviewedWord) -> FormattedToken {
        FormattedToken(
            text: word.text, sourceIndices: word.sourceIndices, kind: word.kind,
            start: word.start, end: word.end, reviewItemID: word.reviewItemID
        )
    }

    /// Mots visibles d'un tour, comme `FormattingRenderer.paragraphs` : un mot retiré marqué `ellipsis` ajoute « … »
    /// au mot visible précédent, un saut de paragraphe ne compte qu'après un premier mot visible.
    static func words(of tokens: [FormattedToken], in segment: TranscriptSegment) -> [Word] {
        var words: [Word] = []
        var pendingBreak = false
        for token in tokens {
            if token.paragraphBreakBefore { pendingBreak = true }
            let start = finite(token.start)
            let end = max(start, finite(token.end))
            if token.removed {
                if token.ellipsis, let last = words.indices.last, words[last].kind != .untranscribed {
                    words[last].text = FormattingText.appendingEllipsis(to: words[last].text)
                    words[last].end = max(words[last].end, end)
                }
                continue
            }
            let text = token.kind == .untranscribed ? "" : singleLine(token.text)
            guard token.kind == .untranscribed || !text.isEmpty else { continue }
            let untouched = token.reviewItemID == nil && token.sourceIndices.count == 1
            let confidence = untouched && segment.words.indices.contains(token.sourceIndices[0])
                ? segment.words[token.sourceIndices[0]].confidence
                : nil
            words.append(Word(
                text: text, kind: token.kind, start: start, end: end, confidence: confidence,
                reviewItemID: token.reviewItemID, startsParagraph: pendingBreak && !words.isEmpty
            ))
            pendingBreak = false
        }
        return words
    }

    /// Paragraphes d'un tour : mots séparés d'une espace, passages non transcrits écrits en clair. Avec
    /// `typography` (langue de la transcription, version propre), la ponctuation donnée seule est recollée et les
    /// espaces insécables du français posées, comme `FormattingRenderer.paragraphs` : le texte des jetons mis en
    /// forme n'en contient pas.
    static func paragraphs(of words: [Word], typography: String? = nil) -> [String] {
        var paragraphs: [[String]] = []
        for word in words {
            let text = word.kind == .untranscribed ? untranscribedLabel(start: word.start, end: word.end) : word.text
            if word.startsParagraph || paragraphs.isEmpty {
                paragraphs.append([text])
            } else {
                paragraphs[paragraphs.count - 1].append(text)
            }
        }
        guard let typography else { return paragraphs.map { $0.joined(separator: " ") } }
        let french = FormattingText.isFrench(typography)
        return paragraphs.map { FormattingText.joinedForDisplay($0, french: french) }
    }

    /// « [passage non transcrit 0:03–0:16] ».
    static func untranscribedLabel(start: TimeInterval, end: TimeInterval) -> String {
        String(localized: "[passage non transcrit \(FormattingRenderer.clock(start))–\(FormattingRenderer.clock(end))]")
    }

    /// Nom du speaker, sur une seule ligne.
    static func speakerName(_ id: String, in recording: Recording) -> String {
        let name = singleLine((recording.speaker(id) ?? Speaker(id: id, colorIndex: 0)).displayName)
        return name.isEmpty ? singleLine(Speaker(id: id, colorIndex: 0).defaultLabel) : name
    }

    // MARK: - Texte

    /// Un tour par bloc (« Julie (0:05) : … »), paragraphes internes sur des lignes à part, une ligne vide entre
    /// deux tours.
    static func plainText(_ content: Content, options: ExportOptions) -> String {
        let blocks = content.turns.map { turn in
            let label = options.includeTimestamps
                ? String(localized: "\(turn.speakerName) (\(FormattingRenderer.clock(turn.start)))")
                : turn.speakerName
            return String(localized: "\(label) : \(turn.paragraphs.joined(separator: "\n"))")
        }
        return blocks.isEmpty ? "" : blocks.joined(separator: "\n\n") + "\n"
    }

    // MARK: - Markdown

    /// Titre, ligne de métadonnées, puis pour chaque tour « **Julie** · 0:05 » et ses paragraphes.
    static func markdown(_ content: Content, options: ExportOptions, source: ExportSource) -> String {
        var lines: [String] = []
        let title = singleLine(source.recording.title)
        lines.append("# " + MarkdownText.escape(title.isEmpty ? String(localized: "Sans titre") : title))
        lines.append("")
        let metadata = metadata(content, options: options, source: source)
        if !metadata.isEmpty {
            lines.append(metadata.map(MarkdownText.escape).joined(separator: " · "))
            lines.append("")
        }
        for turn in content.turns {
            var header = "**" + MarkdownText.escape(turn.speakerName) + "**"
            if options.includeTimestamps { header += " · " + FormattingRenderer.clock(turn.start) }
            lines.append(header)
            lines.append("")
            for paragraph in turn.paragraphs {
                lines.append(MarkdownText.escape(paragraph))
                lines.append("")
            }
        }
        while lines.last == "" { lines.removeLast() }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Date, durée, langue, moteur, et « relu par … » si le texte exporté tient compte d'une relecture.
    static func metadata(_ content: Content, options: ExportOptions, source: ExportSource) -> [String] {
        var parts: [String] = []
        var calendar = options.locale.calendar
        calendar.timeZone = options.timeZone
        let dateStyle = Date.FormatStyle(
            date: .long, time: .shortened, locale: options.locale, calendar: calendar, timeZone: options.timeZone
        )
        parts.append(source.recording.createdAt.formatted(dateStyle))

        if let duration = duration(of: source).flatMap({ durationText($0, locale: options.locale) }) {
            parts.append(duration)
        }
        if let code = source.transcript.languageCode?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty {
            parts.append(options.locale.localizedString(forIdentifier: code) ?? code)
        }
        let engine = singleLine(source.transcript.engineName)
        if !engine.isEmpty { parts.append(engine) }
        if let review = content.review, content.version != .raw {
            let model = singleLine(review.modelName)
            parts.append(review.isPartial ? String(localized: "relu en partie par \(model)") : String(localized: "relu par \(model)"))
        }
        return parts.map(singleLine).filter { !$0.isEmpty }
    }

    /// Durée de l'audio, sinon fin du dernier mot ; nil si elle est inconnue.
    static func duration(of source: ExportSource) -> TimeInterval? {
        let value = source.recording.duration ?? source.transcript.segments.map(\.end).max() ?? 0
        return value.isFinite && value > 0 ? value : nil
    }

    /// 42 → « 42 s », 75 → « 1 min », 3725 → « 1 h 2 min », dans la langue demandée (comme `TimeFormat.duration`).
    static func durationText(_ seconds: TimeInterval, locale: Locale) -> String? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        if seconds < 59.5 {
            var style = Duration.UnitsFormatStyle(allowedUnits: [.seconds], width: .abbreviated)
            style.locale = locale
            return Duration.seconds(max(1, Int(seconds.rounded()))).formatted(style)
        }
        var style = Duration.UnitsFormatStyle(allowedUnits: [.hours, .minutes], width: .abbreviated)
        style.locale = locale
        return Duration.seconds(Int((seconds / 60).rounded()) * 60).formatted(style)
    }

    // MARK: - Nom de fichier

    /// Nom de fichier tiré du titre : « Point produit avec Julie.srt ». Les caractères interdits sur macOS et
    /// Windows sont remplacés (« / \ : | » deviennent « - ») ou retirés (« * ? " < > »), ainsi que les caractères
    /// de contrôle ; pas de point au début (fichier caché), 100 caractères au plus.
    static func fileName(title: String, format: ExportFormat) -> String {
        var name = ""
        for character in title.precomposedStringWithCanonicalMapping {
            switch character {
            case "/", "\\", ":", "|":
                name.append("-")
            case "*", "?", "\"", "<", ">":
                continue
            default:
                let isControl = character.unicodeScalars.contains {
                    $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
                        || $0.properties.generalCategory == .lineSeparator || $0.properties.generalCategory == .paragraphSeparator
                }
                name.append(isControl || character.isWhitespace ? " " : character)
            }
        }
        name = trimmedFileName(collapsingSpaces(name))
        if name.count > 100 { name = trimmedFileName(String(name.prefix(100))) }
        if name.isEmpty { name = String(localized: "Transcription") }
        return name + "." + format.fileExtension
    }

    private static func trimmedFileName(_ name: String) -> String {
        var result = Substring(name)
        while let first = result.first, first == " " || first == "." || first == "-" { result.removeFirst() }
        while let last = result.last, last == " " || last == "." { result.removeLast() }
        return String(result)
    }

    // MARK: - Outils

    /// Le texte sur une seule ligne : retours à la ligne, tabulations et caractères de contrôle remplacés par une
    /// espace, espaces ordinaires en double réduites. Les espaces insécables de la mise en forme sont gardées.
    static func singleLine(_ text: String) -> String {
        let flattened = String(text.map { character -> Character in
            if character.isNewline || character == "\t" { return " " }
            if character.unicodeScalars.allSatisfy({ $0.properties.generalCategory == .control }) { return " " }
            return character
        })
        return collapsingSpaces(flattened).trimmingCharacters(in: CharacterSet(charactersIn: " "))
    }

    private static func collapsingSpaces(_ text: String) -> String {
        var result = ""
        var previousSpace = false
        for character in text {
            if character == " " {
                if !previousSpace { result.append(character) }
                previousSpace = true
            } else {
                result.append(character)
                previousSpace = false
            }
        }
        return result
    }

    /// Un horodatage utilisable (un horodatage infini ou absent vaut 0).
    static func finite(_ time: TimeInterval) -> TimeInterval {
        time.isFinite ? max(0, time) : 0
    }
}

/// Échappement du Markdown (CommonMark et GFM) : le texte s'affiche tel quel, sans lien, gras ni liste involontaire.
nonisolated enum MarkdownText {
    /// Échappés partout : barre oblique inverse, code, emphase, liens, HTML, barré, titres, formules (`$`).
    private static let specials: Set<Character> = ["\\", "`", "*", "_", "[", "]", "<", ">", "~", "#", "$"]

    /// Échappe une ligne de texte (sans retour à la ligne).
    static func escape(_ text: String) -> String {
        let characters = Array(text)
        var result = ""
        for (index, character) in characters.enumerated() {
            if specials.contains(character) || (character == "&" && startsEntity(characters, at: index)) {
                result.append("\\")
            }
            result.append(character)
        }
        // Début de ligne : liste (« - », « + »), soulignement de titre (« = »), liste numérotée (« 12. », « 3) »).
        if let first = result.first, first == "-" || first == "+" || first == "=" {
            result.insert("\\", at: result.startIndex)
        } else {
            let digits = result.prefix { $0.isASCII && $0.isNumber }
            if (1...9).contains(digits.count), let marker = result.dropFirst(digits.count).first, marker == "." || marker == ")" {
                let next = result.dropFirst(digits.count + 1).first
                if next == nil || next == " " || next == "\u{00A0}" {
                    result.insert("\\", at: result.index(result.startIndex, offsetBy: digits.count))
                }
            }
        }
        return result
    }

    /// Vrai si `&` commence une entité HTML (« &amp; », « &#233; »), qui serait sinon convertie.
    private static func startsEntity(_ characters: [Character], at index: Int) -> Bool {
        var cursor = index + 1
        if cursor < characters.count, characters[cursor] == "#" { cursor += 1 }
        let nameStart = cursor
        while cursor < characters.count, characters[cursor].isASCII, characters[cursor].isLetter || characters[cursor].isNumber {
            cursor += 1
        }
        return cursor > nameStart && cursor < characters.count && characters[cursor] == ";"
    }
}
