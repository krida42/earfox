import Foundation

/// Garde-fou de la mise en forme : aligne mot à mot la réponse du LLM sur le texte envoyé et n'en garde que la
/// ponctuation, la casse et les coupures de paragraphe.
///
/// - Les mots sont comparés par leur clé (`FormattingText.key` : casse, largeur, apostrophes, ponctuation de bord
///   ignorées). L'alignement est la plus longue sous-suite commune des clés (préfixe et suffixe communs d'abord,
///   puis programmation dynamique sur le milieu).
/// - Mot aligné : sa forme du LLM est prise (casse, ponctuation de bord autorisée), les symboles de bord de
///   l'entrée qui ne sont pas de la ponctuation (« % », « ' », « - ») sont gardés. Sons et balises de son ne
///   prennent jamais la forme du LLM (seulement un signe de fin, « (rires) ! »).
/// - Mot ajouté par le LLM : ignoré. Mot retiré ou changé : gardé tel qu'à l'entrée.
/// - Coupure de paragraphe : gardée seulement après une fin de phrase, et replacée sur le mot d'entrée qui suit
///   le dernier mot aligné avant elle, à l'intérieur d'un tour (jamais au début d'un tour ni d'un bloc).
/// Résultat garanti : la suite des mots gardés est exactement celle de l'entrée, aucun perdu, aucun inventé.
nonisolated enum FormattingAligner {
    /// Un mot de la réponse du LLM.
    struct OutputWord: Hashable, Sendable {
        var leading: String
        var core: String
        var trailing: String
        var key: String
        /// Un paragraphe commence à ce mot.
        var paragraphBreakBefore = false
    }

    /// Un morceau de mot d'entrée à aligner (un mot qui contient une espace donne plusieurs morceaux).
    struct InputPiece: Hashable, Sendable {
        var key: String
        /// Cœur du morceau tel qu'à l'entrée (pour les répétitions réduites par le LLM).
        var core: String
        /// Position du jeton : tour (indice dans `transcript.segments`) et indice dans ses jetons.
        var turn: Int
        var token: Int
        /// Rang du morceau parmi ceux du jeton qui s'alignent (0 pour le premier).
        var piece: Int
        /// Position du morceau dans le texte du jeton coupé aux espaces.
        var subword: Int
        /// Le jeton peut prendre la forme du LLM (mot ; pas un son ni une balise de son).
        var acceptsForm: Bool
        /// Premier mot alignable de son tour : aucune coupure de paragraphe avant lui.
        var startsTurn: Bool
    }

    /// Résultat de l'alignement d'un bloc.
    struct Result: Sendable {
        /// Morceaux d'entrée alignés : indice du morceau → mot de sortie.
        var forms: [Int: OutputWord]
        /// Morceaux d'entrée avant lesquels commence un paragraphe.
        var paragraphStarts: Set<Int>
        var matchedCount: Int
    }

    // MARK: - Lecture de la réponse

    /// Mots de la réponse : numéros de tours retirés (seulement ceux de `turnNumbers`, en début de ligne ; nil =
    /// tous), passages non transcrits (« […] ») retirés, coupures de paragraphe repérées (« ¶ » ou ligne vide),
    /// ponctuation isolée rattachée au mot voisin.
    static func parse(_ response: String, turnNumbers: Set<Int>? = nil) -> [OutputWord] {
        var text = response
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        for mark in [FormattingPrompt.untranscribedMark, "[...]", "[ … ]"] {
            text = text.replacingOccurrences(of: mark, with: " ")
        }
        text = text
            .replacingOccurrences(of: FormattingPrompt.paragraphMarker, with: "\n\n")
            .replacingOccurrences(of: "...", with: FormattingText.ellipsis)

        var words: [OutputWord] = []
        var pendingLeading = ""
        var pendingBreak = false
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            // Bloc de code autour de la réponse, malgré la consigne.
            if rawLine.trimmingCharacters(in: .whitespaces).hasPrefix("```") { continue }
            var line = rawLine[...]
            if let (number, rest) = turnHeader(line), turnNumbers?.contains(number) ?? true {
                pendingBreak = true
                line = rest
            }
            let pieces = line.split(whereSeparator: \.isWhitespace)
            if pieces.isEmpty {
                pendingBreak = true
                continue
            }
            for piece in pieces {
                let parts = FormattingText.parts(of: piece)
                guard !parts.core.isEmpty else {
                    // Ponctuation seule : ouvrante vers le mot suivant, sinon vers le précédent (« vraiment ? »).
                    if piece.allSatisfy(FormattingText.opening.contains) || words.isEmpty {
                        pendingLeading += piece
                    } else {
                        words[words.count - 1].trailing += piece
                    }
                    continue
                }
                words.append(OutputWord(
                    leading: pendingLeading + parts.leading,
                    core: String(parts.core),
                    trailing: String(parts.trailing),
                    key: FormattingText.key(parts.core),
                    paragraphBreakBefore: pendingBreak && !words.isEmpty
                ))
                pendingLeading = ""
                pendingBreak = false
            }
        }
        return words
    }

    /// « [12] » en début de ligne (espaces permises) : le numéro et la suite de la ligne.
    private static func turnHeader(_ line: Substring) -> (Int, Substring)? {
        let trimmed = line.drop(while: \.isWhitespace)
        guard trimmed.first == "[", let close = trimmed.firstIndex(of: "]") else { return nil }
        let inside = trimmed[trimmed.index(after: trimmed.startIndex)..<close].trimmingCharacters(in: .whitespaces)
        guard let number = Int(inside) else { return nil }
        return (number, trimmed[trimmed.index(after: close)...])
    }

    // MARK: - Alignement

    /// Aligne la réponse sur l'entrée. Coupures de paragraphe : voir l'en-tête.
    static func align(input: [InputPiece], output: [OutputWord]) -> Result {
        let pairs = longestCommonSubsequence(input.map(\.key), output.map(\.key))
        var forms: [Int: OutputWord] = [:]
        // Pour chaque mot de sortie, le morceau d'entrée aligné sur lui.
        var inputForOutput: [Int: Int] = [:]
        for (inputIndex, outputIndex) in pairs {
            forms[inputIndex] = output[outputIndex]
            inputForOutput[outputIndex] = inputIndex
        }

        var paragraphStarts = Set<Int>()
        var lastMatchedInput: Int?
        for outputIndex in output.indices {
            if output[outputIndex].paragraphBreakBefore, let previous = lastMatchedInput,
               outputIndex > 0, FormattingText.endsSentence(output[outputIndex - 1].trailing) {
                let target = previous + 1
                // Le mot suivant aligné doit être dans le même tour : sinon la coupure est celle entre deux tours.
                let nextMatched = (outputIndex..<output.count).lazy.compactMap { inputForOutput[$0] }.first
                if target < input.count, let nextMatched,
                   input[target].turn == input[nextMatched].turn,
                   input[target].piece == 0, !input[target].startsTurn {
                    paragraphStarts.insert(target)
                }
            }
            if let matched = inputForOutput[outputIndex] { lastMatchedInput = matched }
        }
        return Result(forms: forms, paragraphStarts: paragraphStarts, matchedCount: pairs.count)
    }

    /// Au-delà (morceaux d'entrée × mots de sortie, hors préfixe et suffixe communs), le milieu n'est pas aligné :
    /// ses mots restent tels qu'à l'entrée. Les blocs envoyés au LLM restent bien en dessous.
    static let maxTableCells = 16_000_000

    /// Paires (indice dans `a`, indice dans `b`) d'une plus longue sous-suite commune, dans l'ordre.
    static func longestCommonSubsequence(_ a: [String], _ b: [String]) -> [(Int, Int)] {
        var prefix = 0
        while prefix < a.count, prefix < b.count, a[prefix] == b[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < a.count - prefix, suffix < b.count - prefix,
              a[a.count - 1 - suffix] == b[b.count - 1 - suffix] { suffix += 1 }

        var pairs = (0..<prefix).map { ($0, $0) }
        let n = a.count - prefix - suffix
        let m = b.count - prefix - suffix
        if n > 0, m > 0, n * m <= maxTableCells, min(n, m) < Int(UInt16.max) {
            // table[i * (m + 1) + j] = longueur de la plus longue sous-suite commune de a[prefix + i...] et b[prefix + j...].
            let width = m + 1
            var table = [UInt16](repeating: 0, count: (n + 1) * width)
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    table[i * width + j] = a[prefix + i] == b[prefix + j]
                        ? table[(i + 1) * width + j + 1] + 1
                        : max(table[(i + 1) * width + j], table[i * width + j + 1])
                }
            }
            var i = 0
            var j = 0
            while i < n, j < m {
                if a[prefix + i] == b[prefix + j] {
                    pairs.append((prefix + i, prefix + j))
                    i += 1
                    j += 1
                } else if table[(i + 1) * width + j] >= table[i * width + j + 1] {
                    i += 1
                } else {
                    j += 1
                }
            }
        }
        pairs += (0..<suffix).map { (a.count - suffix + $0, b.count - suffix + $0) }
        return pairs
    }

    // MARK: - Forme finale d'un mot

    /// Forme d'un morceau d'entrée aligné sur `output` : ponctuation de bord autorisée et casse du LLM, symboles de
    /// bord de l'entrée gardés. Le cœur du LLM n'est pris que s'il ne diffère de l'entrée que par la casse ou le
    /// style d'apostrophe (pas par la largeur des caractères, par exemple) ; sinon celui de l'entrée est gardé.
    /// Renvoie l'entrée telle quelle si les clés diffèrent (ne devrait pas arriver : l'alignement compare les clés).
    /// Pas d'espace insécable : la typographie est faite au rendu.
    static func form(of input: Substring, alignedWith output: OutputWord) -> String {
        let parts = FormattingText.parts(of: input)
        guard !parts.core.isEmpty, FormattingText.key(parts.core) == FormattingText.key(output.core) else {
            return String(input)
        }
        let core = FormattingText.caseKey(output.core) == FormattingText.caseKey(parts.core) ? output.core : String(parts.core)
        return FormattingText.sanitizedLeading(output.leading)
            + FormattingText.edgeSymbols(parts.leading, allowed: FormattingText.allowedLeading)
            + core
            + FormattingText.edgeSymbols(parts.trailing, allowed: FormattingText.allowedTrailing)
            + FormattingText.sanitizedTrailing(output.trailing)
    }
}
