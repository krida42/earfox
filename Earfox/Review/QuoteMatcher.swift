import Foundation

/// Retrouve dans les mots de la transcription les quelques mots cités par le LLM.
///
/// Comparaison mot à mot, casse, ponctuation de bord et apostrophes (’ ou ') ignorées. Dans le tour indiqué :
/// d'abord à l'identique, puis sans les accents, puis (citations de 4 mots ou plus) avec un seul mot différent
/// mais proche, à condition qu'un seul endroit du tour convienne. Ensuite seulement, si la citation est
/// introuvable même approximativement dans le tour indiqué, dans ses voisins (±1), à condition qu'elle n'y
/// apparaisse qu'une fois. Un passage non transcrit ou un son (« (rires) ») coupe toujours une citation.
/// Si les mots reviennent plusieurs fois dans le tour, la première occurrence libre est prise.
nonisolated enum QuoteMatcher {
    struct Match: Hashable, Sendable {
        /// Index du tour dans `transcript.segments`.
        var segmentIndex: Int
        /// Mots trouvés : indices dans `segment.words`.
        var wordRange: Range<Int>
        /// Texte brut de ces mots.
        var original: String
        /// Comment la citation a été trouvée : seules `.exact` et `.withoutAccents` sont sûres.
        var mode: Mode
        /// Faux si la citation a été trouvée dans un tour voisin de celui indiqué par le LLM.
        var isInIndicatedTurn: Bool
        /// Nombre de fois où la citation apparaît dans ce tour (occurrences déjà prises comprises).
        var occurrences: Int

        /// Vrai si l'endroit est certain : citation à l'identique (accents près), dans le tour indiqué.
        var isCertain: Bool { mode != .oneWordOff && isInIndicatedTurn }
    }

    enum Mode: CaseIterable, Sendable {
        /// Casse, ponctuation de bord et apostrophes ignorées.
        case exact
        /// Accents ignorés en plus.
        case withoutAccents
        /// Sans accents, un mot différent mais proche (citations de 4 mots ou plus, endroit unique).
        case oneWordOff
    }

    /// Citations d'au moins cette longueur tolèrent un mot différent.
    static let toleranceMinimumWords = 4

    /// Cherche `quote` autour du tour `turnIndex`. Renvoie nil si la citation est introuvable ou ambiguë,
    /// si elle tombe sur un tour hors de `allowed` (contexte seul), ou si ses occurrences chevauchent `taken`.
    static func locate(
        quote: String,
        turnIndex: Int,
        in segments: [TranscriptSegment],
        allowed: Range<Int>,
        taken: [Int: [Range<Int>]] = [:]
    ) -> Match? {
        let quoteTokens = quote.split(whereSeparator: \.isWhitespace).compactMap { piece -> QuoteToken? in
            let exact = normalize(piece, foldingAccents: false)
            guard !exact.isEmpty else { return nil }
            return QuoteToken(exact: exact, loose: normalize(piece, foldingAccents: true))
        }
        guard !quoteTokens.isEmpty else { return nil }

        func match(_ index: Int, _ range: Range<Int>, _ mode: Mode, indicated: Bool, occurrences: Int) -> Match? {
            // Trouvée sur un tour montré pour le contexte seulement : écartée.
            guard allowed.contains(index) else { return nil }
            let words = segments[index].words[range]
            return Match(
                segmentIndex: index, wordRange: range, original: words.map(\.text).joined(separator: " "),
                mode: mode, isInIndicatedTurn: indicated, occurrences: occurrences
            )
        }
        func isFree(_ range: Range<Int>, in index: Int) -> Bool {
            !(taken[index] ?? []).contains { $0.overlaps(range) }
        }

        // 1. Le tour indiqué.
        if segments.indices.contains(turnIndex) {
            let tokens = wordTokens(segments[turnIndex])
            for mode in [Mode.exact, .withoutAccents] {
                let ranges = occurrences(of: quoteTokens, in: tokens, mode: mode)
                guard !ranges.isEmpty else { continue }
                // Toutes déjà prises : chevauchement, la première proposition est gardée.
                guard let range = ranges.first(where: { isFree($0, in: turnIndex) }) else { return nil }
                return match(turnIndex, range, mode, indicated: true, occurrences: ranges.count)
            }
            if quoteTokens.count >= toleranceMinimumWords {
                let ranges = occurrences(of: quoteTokens, in: tokens, mode: .oneWordOff)
                // Plusieurs endroits approchants : ambigu, abandon ; un seul : pris s'il est libre.
                if ranges.count > 1 { return nil }
                if let range = ranges.first {
                    return isFree(range, in: turnIndex)
                        ? match(turnIndex, range, .oneWordOff, indicated: true, occurrences: 1)
                        : nil
                }
            }
        }

        // 2. Introuvable dans le tour indiqué : un voisin, si la citation n'apparaît qu'une fois autour.
        var found: [(index: Int, range: Range<Int>, mode: Mode)] = []
        for index in [turnIndex - 1, turnIndex + 1] where segments.indices.contains(index) {
            let tokens = wordTokens(segments[index])
            for mode in [Mode.exact, .withoutAccents] {
                let ranges = occurrences(of: quoteTokens, in: tokens, mode: mode)
                guard !ranges.isEmpty else { continue }
                found += ranges.map { (index, $0, mode) }
                break
            }
        }
        guard found.count == 1, let only = found.first, isFree(only.range, in: only.index) else { return nil }
        return match(only.index, only.range, only.mode, indicated: false, occurrences: 1)
    }

    // MARK: - Recherche dans un tour

    private struct QuoteToken {
        var exact: String
        var loose: String
    }

    /// Un morceau de mot comparable. Un mot qui contient des espaces donne plusieurs morceaux.
    private struct WordToken {
        var exact: String
        var loose: String
        var wordIndex: Int
        var startsWord: Bool
        var endsWord: Bool
    }

    /// Morceaux comparables du tour ; nil = barrière (passage non transcrit, son) qu'une citation ne traverse pas.
    /// Un mot fait seulement de ponctuation est sauté.
    private static func wordTokens(_ segment: TranscriptSegment) -> [WordToken?] {
        var tokens: [WordToken?] = []
        for (index, word) in segment.words.enumerated() {
            guard word.kind == .word else {
                tokens.append(nil)
                continue
            }
            let pieces = word.text.split(whereSeparator: \.isWhitespace).compactMap { piece -> (String, String)? in
                let exact = normalize(piece, foldingAccents: false)
                return exact.isEmpty ? nil : (exact, normalize(piece, foldingAccents: true))
            }
            for (position, piece) in pieces.enumerated() {
                tokens.append(WordToken(
                    exact: piece.0, loose: piece.1, wordIndex: index,
                    startsWord: position == 0, endsWord: position == pieces.count - 1
                ))
            }
        }
        return tokens
    }

    /// Tous les endroits du tour où la citation se trouve dans ce mode (mots entiers seulement).
    /// En `.oneWordOff`, seulement ceux qui ont exactement un mot différent, et proche.
    private static func occurrences(of quote: [QuoteToken], in tokens: [WordToken?], mode: Mode) -> [Range<Int>] {
        guard tokens.count >= quote.count else { return [] }
        var ranges: [Range<Int>] = []
        for start in 0...(tokens.count - quote.count) {
            var mismatches = 0
            var matched = true
            for offset in 0..<quote.count {
                guard let token = tokens[start + offset] else {
                    matched = false
                    break
                }
                let same = switch mode {
                case .exact: token.exact == quote[offset].exact
                case .withoutAccents, .oneWordOff: token.loose == quote[offset].loose
                }
                if !same {
                    mismatches += 1
                    guard mode == .oneWordOff, mismatches == 1, isClose(token.loose, quote[offset].loose) else {
                        matched = false
                        break
                    }
                }
            }
            guard matched, mode != .oneWordOff || mismatches == 1,
                  let first = tokens[start], let last = tokens[start + quote.count - 1],
                  first.startsWord, last.endsWord
            else { continue }
            ranges.append(first.wordIndex..<(last.wordIndex + 1))
        }
        return ranges
    }

    /// Deux mots proches : une ou deux lettres de différence, et pas plus d'un tiers du plus long
    /// (« mer » / « mère », « Camil » / « Camille », mais pas « de » / « la »).
    static func isClose(_ a: String, _ b: String) -> Bool {
        let distance = editDistance(a, b)
        return distance <= 2 && distance * 3 <= max(a.count, b.count)
    }

    /// Distance d'édition (Levenshtein) entre deux textes, en caractères.
    static func editDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }

    /// Ressemblance de deux textes entre 0 et 1, sur les lettres et chiffres seulement (casse et accents ignorés).
    static func similarity(_ a: String, _ b: String) -> Double {
        let letters: (String) -> String = { text in
            String(text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
                .filter { $0.isLetter || $0.isNumber })
        }
        let x = letters(a), y = letters(b)
        let longest = max(x.count, y.count)
        guard longest > 0 else { return 1 }
        return 1 - Double(editDistance(x, y)) / Double(longest)
    }


    // MARK: - Normalisation

    /// Apostrophes typographiques ramenées à « ' ».
    private static let apostrophes: Set<Character> = ["’", "‘", "ʼ", "`", "´", "′"]

    /// Mot comparable : apostrophes unifiées, minuscules, ponctuation de bord retirée, accents retirés si demandé.
    static func normalize(_ word: some StringProtocol, foldingAccents: Bool) -> String {
        var text = String(word.map { apostrophes.contains($0) ? "'" : $0 })
        let options: String.CompareOptions = foldingAccents
            ? [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
            : [.caseInsensitive, .widthInsensitive]
        text = text.folding(options: options, locale: nil)
        return trimmingEdgePunctuation(text)
    }

    private static func trimmingEdgePunctuation(_ text: String) -> String {
        let isWordCharacter: (Character) -> Bool = { $0.isLetter || $0.isNumber }
        guard let first = text.firstIndex(where: isWordCharacter),
              let last = text.lastIndex(where: isWordCharacter)
        else { return "" }
        return String(text[first...last])
    }

    /// Forme de comparaison d'un texte entier : chaque mot normalisé comme pour la recherche (casse, apostrophes,
    /// ponctuation de bord), espaces normalisés. Les accents comptent : « a » → « à » est une vraie correction.
    static func comparable(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace)
            .map { normalize($0, foldingAccents: false) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Vrai si les deux textes ne diffèrent que par la casse, la ponctuation de bord, les apostrophes ou les espaces.
    static func isSameText(_ a: String, _ b: String) -> Bool {
        comparable(a) == comparable(b)
    }

    // MARK: - Ponctuation de bord

    /// Ponctuation de bord reportée de l'original vers le remplacement quand le LLM l'a oubliée.
    private static let edgePunctuation = Set(",.;:!?…«»\"“”()¿¡")

    /// Remet la ponctuation de début et de fin de `original` sur `replacement` s'il n'en a pas de ce côté :
    /// « Eleven Lab, » → « ElevenLabs » devient « ElevenLabs, ».
    static func restoringEdgePunctuation(of original: String, to replacement: String) -> String {
        var result = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = result.first, let last = result.last else { return result }
        let isEdge: (Character) -> Bool = { edgePunctuation.contains($0) || $0.isWhitespace }
        let leading = original.prefix(while: isEdge)
        let trailing = String(original.reversed().prefix(while: isEdge).reversed())
        if leading.contains(where: { !$0.isWhitespace }), first.isLetter || first.isNumber {
            result = String(leading) + result
        }
        if trailing.contains(where: { !$0.isWhitespace }), last.isLetter || last.isNumber {
            result += trailing
        }
        return result
    }
}
