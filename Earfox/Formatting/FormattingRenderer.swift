import Foundation

/// Texte final, pour l'export (étape 4), le presse-papiers et l'affichage.
///
/// API :
/// - `cleanText(_:transcript:speakers:)` : texte propre, un bloc par tour (nom du speaker, puis ses paragraphes),
///   à partir d'une mise en forme déjà réconciliée (`FormattedTranscript.reconciled(with:review:)`).
/// - `reviewedText(transcript:review:speakers:)` : texte brut relu (propositions en vigueur appliquées), même forme,
///   un paragraphe par tour, mots tels que le moteur les a donnés.
/// - `cleanTurns` / `reviewedTurns` : les mêmes, tour par tour (pour Markdown, SRT…).
/// - `paragraphs(of:languageCode:untranscribed:)` : paragraphes d'un tour ; les mots retirés n'y sont pas, « … »
///   marque une hésitation (jamais deux de suite), la ponctuation isolée est recollée et la typographie de la
///   langue appliquée (`FormattingText.joinedForDisplay`). L'interface qui affiche les jetons un par un doit
///   passer par `FormattingText.typeset` et `joinedForDisplay` : le texte des jetons n'a pas d'espace insécable.
nonisolated enum FormattingRenderer {
    /// Un tour rendu en texte.
    struct RenderedTurn: Hashable, Sendable {
        var segmentID: UUID
        var speakerID: String
        var start: TimeInterval
        var end: TimeInterval
        var paragraphs: [String]
    }

    // MARK: - Texte propre

    /// Tours mis en forme, dans l'ordre de la transcription. Un tour absent de `formatted` (transcription changée
    /// depuis) est rendu avec les règles fixes seules ; un tour sans texte est sauté.
    static func cleanTurns(_ formatted: FormattedTranscript, transcript: Transcript, review: Review? = nil) -> [RenderedTurn] {
        let items = ReviewedText.itemsBySegment(ReviewedText.applicableReview(review, for: transcript))
        let languageCode = transcript.languageCode
        let turns = Dictionary(formatted.turns.map { ($0.segmentID, $0) }, uniquingKeysWith: { first, _ in first })
        return transcript.segments.compactMap { segment in
            let tokens = turns[segment.id]?.tokens
                ?? FormattingRules.apply(
                    to: ReviewedText.words(of: segment, items: items[segment.id] ?? []),
                    languageCode: languageCode, options: formatted.options
                )
            let paragraphs = paragraphs(of: tokens, languageCode: languageCode)
            guard !paragraphs.isEmpty else { return nil }
            return RenderedTurn(segmentID: segment.id, speakerID: segment.speakerID, start: segment.start, end: segment.end, paragraphs: paragraphs)
        }
    }

    /// Texte propre : pour chaque tour, le nom du speaker sur une ligne, puis ses paragraphes séparés d'une ligne
    /// vide ; une ligne vide entre deux tours.
    static func cleanText(_ formatted: FormattedTranscript, transcript: Transcript, speakers: [Speaker], review: Review? = nil) -> String {
        join(cleanTurns(formatted, transcript: transcript, review: review), speakers: speakers)
    }

    // MARK: - Texte brut relu

    /// Tours du texte relu, sans mise en forme : un paragraphe par tour, mots séparés d'une espace.
    static func reviewedTurns(transcript: Transcript, review: Review?) -> [RenderedTurn] {
        let items = ReviewedText.itemsBySegment(ReviewedText.applicableReview(review, for: transcript))
        return transcript.segments.compactMap { segment in
            let parts = ReviewedText.words(of: segment, items: items[segment.id] ?? []).compactMap { word -> String? in
                let text = word.kind == .untranscribed
                    ? untranscribedLabel(FormattedToken(text: "", sourceIndices: word.sourceIndices, kind: word.kind, start: word.start, end: word.end))
                    : word.text
                return text?.isEmpty == false ? text : nil
            }
            guard !parts.isEmpty else { return nil }
            return RenderedTurn(
                segmentID: segment.id, speakerID: segment.speakerID, start: segment.start, end: segment.end,
                paragraphs: [parts.joined(separator: " ")]
            )
        }
    }

    /// Texte brut relu, même forme que `cleanText`.
    static func reviewedText(transcript: Transcript, review: Review?, speakers: [Speaker]) -> String {
        join(reviewedTurns(transcript: transcript, review: review), speakers: speakers)
    }

    // MARK: - Paragraphes

    /// Paragraphes d'une suite de jetons : mots gardés, « … » à la place d'un mot retiré marqué `ellipsis`
    /// (accroché au mot visible précédent, sauf en début de paragraphe, après une fin de phrase ou après de la
    /// ponctuation seule), nouveau paragraphe à chaque `paragraphBreakBefore`, typographie de la langue.
    /// `untranscribed` donne le texte d'un passage non transcrit (nil pour le sauter).
    static func paragraphs(
        of tokens: some Sequence<FormattedToken>,
        languageCode: String?,
        untranscribed: (FormattedToken) -> String? = untranscribedLabel
    ) -> [String] {
        let french = FormattingText.isFrench(languageCode)
        var paragraphs: [String] = []
        var parts: [String] = []
        var pendingBreak = false
        for token in tokens {
            if token.paragraphBreakBefore { pendingBreak = true }
            if token.removed {
                if token.ellipsis, let last = parts.indices.last {
                    parts[last] = FormattingText.appendingEllipsis(to: parts[last])
                }
                continue
            }
            let text = token.kind == .untranscribed ? untranscribed(token) : token.text
            guard let text, !text.isEmpty else { continue }
            if pendingBreak, !parts.isEmpty {
                paragraphs.append(FormattingText.joinedForDisplay(parts, french: french))
                parts = []
            }
            pendingBreak = false
            parts.append(text)
        }
        if !parts.isEmpty { paragraphs.append(FormattingText.joinedForDisplay(parts, french: french)) }
        return paragraphs
    }

    /// « [passage non transcrit 0:03–0:16] ».
    static func untranscribedLabel(_ token: FormattedToken) -> String? {
        String(localized: "[passage non transcrit \(clock(token.start))–\(clock(token.end))]")
    }

    // MARK: - Assemblage

    private static func join(_ turns: [RenderedTurn], speakers: [Speaker]) -> String {
        turns.map { turn in
            let name = speakers.first { $0.id == turn.speakerID }?.displayName
                ?? Speaker(id: turn.speakerID, colorIndex: 0).displayName
            return name + "\n" + turn.paragraphs.joined(separator: "\n\n")
        }
        .joined(separator: "\n\n")
    }

    /// 75 → "1:15", 3725 → "1:02:05".
    static func clock(_ seconds: TimeInterval) -> String {
        let total = seconds.isFinite ? max(0, Int(seconds.rounded(.down))) : 0
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }
}
