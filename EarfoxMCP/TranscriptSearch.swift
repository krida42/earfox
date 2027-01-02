import Foundation

/// Recherche dans une transcription : un passage répond s'il contient tous les mots demandés (ou des mots qui
/// commencent ainsi), dans n'importe quel ordre, sans tenir compte des accents ni de la casse.
nonisolated struct TranscriptSearch: Sendable {
    struct Match: Sendable {
        var passage: ReadableTranscript.Passage
        /// Moment du premier mot trouvé.
        var start: TimeInterval
        var excerpt: String
    }

    /// Mots gardés avant et après le premier mot trouvé.
    static let excerptRadius = 20

    /// « C# », « 50% » ou « @julie » gardent leur signe.
    private static let ignoredAroundWords = CharacterSet.punctuationCharacters.subtracting(CharacterSet(charactersIn: "#%@&"))

    private let terms: [String]
    private let phrase: String

    /// Nil si la recherche ne contient aucun mot.
    init?(_ query: String) {
        // « "clause résolutoire" ? » : les guillemets et la ponctuation autour des mots ne sont pas cherchés.
        terms = Self.fold(query).split(whereSeparator: \.isWhitespace)
            .map { $0.trimmingCharacters(in: Self.ignoredAroundWords) }
            .filter { !$0.isEmpty }
        phrase = terms.joined(separator: " ")
        if terms.isEmpty { return nil }
    }

    func matches(in transcript: ReadableTranscript) -> [Match] {
        let passages = transcript.passages
        return passages.indices.compactMap { index in
            let passage = passages[index]
            var pieces = passage.pieces
            var position = firstPosition(in: pieces, phraseOnly: false)
            // Une expression à cheval sur deux morceaux d'un même tour est trouvée dans le premier.
            if position == nil, terms.count > 1, index + 1 < passages.count,
               passages[index + 1].segmentIndex == passage.segmentIndex {
                pieces += passages[index + 1].pieces.prefix(terms.count - 1)
                position = firstPosition(in: pieces, phraseOnly: true)
            }
            guard let position, position < passage.pieces.count else { return nil }
            let range = max(0, position - Self.excerptRadius)..<min(pieces.count, position + Self.excerptRadius + 1)
            let excerpt = (range.lowerBound > 0 ? "…" : "")
                + pieces[range].map(\.text).joined(separator: " ")
                + (range.upperBound < pieces.count ? "…" : "")
            return Match(passage: passage, start: pieces[position].start, excerpt: excerpt)
        }
    }

    /// Le morceau où commence l'expression entière, sinon (sauf `phraseOnly`) le premier qui contient un des mots,
    /// s'ils y sont tous.
    private func firstPosition(in pieces: [ReadableTranscript.Piece], phraseOnly: Bool) -> Int? {
        // Le repère d'un passage non transcrit n'a pas été dit : il n'est pas cherché.
        let spoken = pieces.map { $0.isSpoken ? $0.text : "" }
        let text = Self.fold(spoken.joined(separator: " "))
        var found = Self.firstMatch(of: phrase, in: text)
        if found == nil, !phraseOnly {
            let positions = terms.map { Self.firstMatch(of: $0, in: text) }
            guard !positions.contains(nil) else { return nil }
            found = positions.compactMap(\.self).min()
        }
        guard let found else { return nil }
        var remaining = text.distance(from: text.startIndex, to: found)
        for (index, piece) in spoken.enumerated() {
            let count = Self.fold(piece).count
            if remaining <= count { return index }
            remaining -= count + 1
        }
        return nil
    }

    /// Première fois où `term` commence un mot : « IA » ne répond pas à « mariage », mais « budget » répond à
    /// « budgets ». Au-delà du cyrillique, des écritures collent les mots (chinois, thaï, préfixes de l'arabe…) :
    /// le terme y est cherché partout.
    private static func firstMatch(of term: String, in text: String) -> String.Index? {
        guard let first = term.first, let scalar = first.unicodeScalars.first else { return nil }
        let startsWord = scalar.value < 0x0590 && (first.isLetter || first.isNumber)
        var start = text.startIndex
        while let range = text.range(of: term, range: start..<text.endIndex) {
            if !startsWord || range.lowerBound == text.startIndex { return range.lowerBound }
            let previous = text[text.index(before: range.lowerBound)]
            if !previous.isLetter, !previous.isNumber { return range.lowerBound }
            start = text.index(after: range.lowerBound)
        }
        return nil
    }

    /// Sans accents, ligatures (œ, æ) ni majuscules, apostrophes typographiques ramenées à l'apostrophe droite.
    static func fold(_ text: String) -> String {
        text.replacing("’", with: "'").replacing("‘", with: "'")
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacing("œ", with: "oe").replacing("æ", with: "ae")
    }
}
