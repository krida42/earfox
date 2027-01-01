import Foundation

/// Ce qu'on envoie au LLM pour un bloc : la consigne système (en anglais, suivie plus fidèlement par les modèles)
/// et le texte nettoyé par les règles fixes, découpé en tours numérotés. Réponse en texte libre : les mêmes tours,
/// avec la ponctuation, les majuscules et « ¶ » entre deux paragraphes.
nonisolated enum FormattingPrompt {
    /// Marque d'une coupure de paragraphe dans la réponse. Une ligne vide compte aussi.
    static let paragraphMarker = "¶"
    /// Marque d'un passage que le moteur n'a pas pu transcrire.
    static let untranscribedMark = "[…]"

    /// Un tour (ou une partie d'un long tour) tel que présenté au LLM.
    struct Turn: Hashable, Sendable {
        /// Numéro affiché entre crochets (index du tour + 1).
        var number: Int
        var text: String
    }

    static let system = """
    You format a speech-to-text transcript so that it is easy to read. You may only change punctuation, capitalization and paragraph breaks.

    The transcript comes from an automatic speech recognition engine and has already been cleaned: hesitation sounds were removed, and "…" marks a hesitation that was kept on purpose. It is split into numbered speaker turns; each turn starts with its number in brackets on its own line, such as "[12]".

    ## What to do
    - Add or fix punctuation: full stops, commas, question and exclamation marks, colons, quotation marks.
    - Fix capitalization: a capital letter at the start of each sentence and for proper nouns, nowhere else.
    - Inside a long turn, start a new paragraph when the speaker moves on to a new idea, typically every 3 to 8 sentences. Mark each paragraph break with "\(paragraphMarker)" on its own line, between two sentences. Never put "\(paragraphMarker)" at the start or at the end of a turn; short turns have none.
    - Keep each "…" where it is, unless a full stop or a question mark ends the sentence there.
    - Follow the punctuation conventions of the language of the text (in French: a space before "?", "!", ":" and ";", and « » quotation marks).

    ## Never
    - Add, remove, replace, reorder, merge or split words, even if a word looks wrong, misspelled, ungrammatical, repeated or unfinished. Spoken language stays as it was said.
    - Correct spelling, accents, grammar or agreement; translate; write numbers as digits or digits as words; expand or create abbreviations.
    - Change, move or remove sound tags in parentheses such as "(rires)", or "\(untranscribedMark)" (a passage the engine could not transcribe).
    - Move words from one turn to another, or change the turn numbers.

    ## Answer
    Answer with the whole text: every turn, in the same order, each with its number line followed by its text. Nothing else: no comment, no explanation, no code block.
    """

    /// Message d'un bloc : la langue, puis les tours.
    static func userMessage(turns: [Turn], languageCode: String?) -> String {
        var parts: [String] = []
        if let language = languageName(languageCode) {
            parts.append("Language of the text: \(language).")
        }
        parts.append(turns.map { "[\($0.number)]\n\($0.text)" }.joined(separator: "\n\n"))
        return parts.joined(separator: "\n\n")
    }

    /// Nom anglais d'une langue ("fr" → "French"), ou nil si inconnue.
    static func languageName(_ code: String?) -> String? {
        guard let base = FormattingText.baseLanguage(code) else { return nil }
        return Locale(identifier: "en").localizedString(forLanguageCode: base) ?? base
    }
}
