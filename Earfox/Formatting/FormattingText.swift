import Foundation

/// Outils de texte de la mise en forme : comparaison des mots, ponctuation de bord, « … », typographie.
///
/// Un mot se découpe en trois : ponctuation de début, cœur (de la première à la dernière lettre ou chiffre),
/// ponctuation de fin. Deux mots sont « les mêmes » si leurs clés (`key`) sont égales : casse, largeur,
/// apostrophes et ponctuation de bord ignorées ; les accents comptent (« a » et « à » sont deux mots).
///
/// Le texte des jetons ne contient jamais d'espace insécable : la typographie (espaces insécables du français,
/// ponctuation isolée recollée) est faite au rendu, par `typeset` et `joinedForDisplay`.
nonisolated enum FormattingText {
    static let ellipsis = "…"
    /// Espace insécable, avant « ? ! : ; » » et après « « » en français, autour d'un tiret de bord.
    static let noBreakSpace: Character = "\u{00A0}"

    /// Ponctuation de début que le LLM peut poser. L'apostrophe et le trait d'union n'en font pas partie :
    /// ils appartiennent au mot (« jusqu' », « peut- ») et restent tels qu'à l'entrée.
    static let allowedLeading: Set<Character> = ["«", "“", "\"", "(", "¿", "¡", "—", "–"]
    /// Ponctuation de fin que le LLM peut poser.
    static let allowedTrailing: Set<Character> = [",", ".", ";", ":", "!", "?", "…", "»", "”", "\"", ")", "—", "–"]
    /// Ponctuation qui s'accroche au mot suivant (sinon au précédent).
    static let opening: Set<Character> = ["«", "“", "(", "¿", "¡"]
    /// Fin de phrase.
    static let sentenceEnders: Set<Character> = [".", "!", "?", "…"]
    /// Ponctuation faible, retirée avant un « … » ou en fin de tour.
    static let softPunctuation: Set<Character> = [",", ";", ":"]
    /// Ponctuation qu'un son peut recevoir du LLM (« (rires) ! »).
    static let soundTrailing: Set<Character> = [",", ".", ";", ":", "!", "?", "…"]
    /// Ponctuation fermante ignorée pour savoir si un texte finit une phrase (« fini. » », « (oui.) »).
    private static let closers: Set<Character> = ["»", "”", "\"", ")", "’", "'"]
    /// Signes précédés d'une espace insécable en français.
    private static let frenchSpacedBefore: Set<Character> = ["?", "!", ":", ";", "»"]
    private static let dashes: Set<Character> = ["—", "–"]
    private static let apostrophes: Set<Character> = ["’", "‘", "ʼ", "`", "´", "′"]

    static func isWordCharacter(_ character: Character) -> Bool { character.isLetter || character.isNumber }

    static func isSpace(_ character: Character) -> Bool { character.isWhitespace }

    // MARK: - Comparaison

    /// Clé de comparaison d'un mot : apostrophes unifiées, minuscules, largeur ignorée, ponctuation de bord
    /// retirée. Vide pour un mot fait seulement de ponctuation.
    static func key(_ word: some StringProtocol) -> String {
        let unified = String(word.map { apostrophes.contains($0) ? "'" : $0 })
        let folded = unified.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
        return String(parts(of: folded).core)
    }

    /// Forme d'un mot à la casse et au style d'apostrophe près, rien d'autre : deux cœurs de mot égaux ici ne
    /// diffèrent que par ce que le LLM a le droit de changer.
    static func caseKey(_ word: some StringProtocol) -> String {
        String(word.map { apostrophes.contains($0) ? "'" : $0 }).lowercased()
    }

    /// Clés des morceaux d'un mot (un mot brut peut contenir une espace) ; les morceaux sans lettre sont sautés.
    static func keys(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map { key($0) }.filter { !$0.isEmpty }
    }

    /// Mot fait seulement de ponctuation (« ? », « : », « « »), comme Scribe, Whisper et OpenAI en donnent en
    /// français.
    static func isPunctuationOnly(_ text: some StringProtocol) -> Bool {
        !text.isEmpty && !text.contains(where: isWordCharacter) && text.contains { !$0.isWhitespace }
    }

    /// Balise de son écrite comme un mot (« (rires) », « [musique] ») : jamais retirée ni retouchée par le LLM.
    static func isBracketedTag(_ text: some StringProtocol) -> Bool {
        var body = Substring(text.trimmingCharacters(in: .whitespaces))
        while let last = body.last, soundTrailing.contains(last) { body.removeLast() }
        guard let first = body.first, let last = body.last, body.count >= 3 else { return false }
        return (first == "(" && last == ")") || (first == "[" && last == "]")
    }

    /// Mot écrit tout en majuscules, d'au moins deux lettres (« MM. », « ER », « UM ») : un sigle, pas un son.
    static func isAllCaps(_ text: some StringProtocol) -> Bool {
        let letters = text.filter(\.isLetter)
        return letters.count >= 2 && letters.allSatisfy(\.isUppercase)
    }

    /// Clé d'un nombre écrit en chiffres (« 5 », « 3,5 », « 1.000 »).
    static func isNumber(key: String) -> Bool {
        key.contains(where: \.isNumber) && key.allSatisfy { $0.isNumber || $0 == "," || $0 == "." }
    }

    // MARK: - Découpe d'un mot

    /// Ponctuation de début, cœur, ponctuation de fin. Sans lettre ni chiffre : tout est en `leading`.
    static func parts<S: StringProtocol>(of word: S) -> (leading: S.SubSequence, core: S.SubSequence, trailing: S.SubSequence) {
        guard let first = word.firstIndex(where: isWordCharacter),
              let last = word.lastIndex(where: isWordCharacter)
        else { return (word[...], word[word.endIndex...], word[word.endIndex...]) }
        let afterLast = word.index(after: last)
        return (word[..<first], word[first..<afterLast], word[afterLast...])
    }

    // MARK: - Ponctuation proposée par le LLM

    /// Garde de `leading` la ponctuation autorisée.
    static func sanitizedLeading(_ leading: some StringProtocol) -> String {
        String(leading.filter(allowedLeading.contains))
    }

    /// Garde de `trailing` la ponctuation autorisée : « ... » devient « … », un même signe répété (« .. », « ,, »)
    /// n'est gardé qu'une fois.
    static func sanitizedTrailing(_ trailing: some StringProtocol, allowed: Set<Character> = allowedTrailing) -> String {
        let text = String(trailing).replacingOccurrences(of: "...", with: ellipsis)
        var result = ""
        for character in text where allowed.contains(character) && character != result.last {
            result.append(character)
        }
        return result
    }

    /// Caractères de bord qui ne sont pas de la ponctuation (« % », « € », « ' », « - »…) : ils appartiennent au
    /// mot et sont gardés tels qu'à l'entrée.
    static func edgeSymbols(_ edge: some StringProtocol, allowed: Set<Character>) -> String {
        String(edge.filter { !allowed.contains($0) && !$0.isWhitespace })
    }

    // MARK: - Fin de phrase, « … »

    /// Dernier signe significatif du texte, en ignorant les espaces et la ponctuation fermante. Trois points
    /// (« euh... ») comptent comme « … ».
    static func lastMark(_ text: some StringProtocol) -> Character? {
        guard let index = text.lastIndex(where: { !isSpace($0) && !closers.contains($0) }) else { return nil }
        let mark = text[index]
        if mark == "." {
            let before = text[..<index]
            if before.hasSuffix("..") { return "…" }
        }
        return mark
    }

    /// Vrai si le texte finit une phrase (« . », « ! », « ? », « … »).
    static func endsSentence(_ text: some StringProtocol) -> Bool {
        lastMark(text).map(sentenceEnders.contains) ?? false
    }

    /// Point, point d'exclamation ou d'interrogation final (pas « … » ni « ... » : un « euh… » n'est pas une fin
    /// de phrase).
    static func finalStop(_ text: some StringProtocol) -> Character? {
        guard let mark = lastMark(text), [".", "!", "?"].contains(mark) else { return nil }
        return mark
    }

    /// Retire la ponctuation faible finale (« , ; : ») et les espaces qui la précèdent.
    static func trimmingTrailingSoftPunctuation(_ text: String) -> String {
        var result = text
        while let last = result.last, softPunctuation.contains(last) || isSpace(last) {
            result.removeLast()
        }
        return result.isEmpty ? text : result
    }

    /// Ajoute « … » à la fin de `text` : la ponctuation faible finale est remplacée ; rien n'est ajouté si le texte
    /// finit déjà une phrase (« … » compris : jamais deux « … » de suite) ou s'il n'a pas de mot (ponctuation seule).
    static func appendingEllipsis(to text: String) -> String {
        guard text.contains(where: isWordCharacter) else { return text }
        let trimmed = trimmingTrailingSoftPunctuation(text)
        guard !endsSentence(trimmed) else { return trimmed }
        return trimmed + ellipsis
    }

    /// Ajoute un point final (`mark`) à `text`, à la place de sa ponctuation faible finale.
    static func appendingStop(_ mark: Character, to text: String) -> String {
        trimmingTrailingSoftPunctuation(text) + String(mark)
    }

    // MARK: - Typographie (au rendu)

    /// Un mot prêt à afficher : espaces insécables de bord (français : avant « ? ! : ; » », après « « » ; partout :
    /// entre un tiret de bord et le mot). L'intérieur du mot n'est pas touché (« 10:30 »).
    static func typeset(_ text: String, french: Bool) -> String {
        let (leading, core, trailing) = parts(of: text)
        guard !core.isEmpty else { return text }
        var result = ""
        for (offset, character) in leading.enumerated() {
            result.append(character)
            let isLast = offset == leading.count - 1
            if isLast, dashes.contains(character) || (french && character == "«") {
                result.append(noBreakSpace)
            }
        }
        result += core
        var previous: Character? = core.last
        for character in trailing {
            let needsSpace = dashes.contains(character)
                || (french && frenchSpacedBefore.contains(character) && !(previous.map(frenchSpacedBefore.contains) ?? false))
            if needsSpace, let previous, !isSpace(previous) { result.append(noBreakSpace) }
            result.append(character)
            previous = character
        }
        return result
    }

    /// Assemble les morceaux d'un paragraphe : une espace entre deux mots ; la ponctuation seule est recollée au
    /// mot voisin (« Earfox ? » en français avec une espace insécable, « Earfox? » sinon).
    static func joinedForDisplay(_ pieces: [String], french: Bool) -> String {
        var result = ""
        for (index, piece) in pieces.enumerated() {
            let text = typeset(piece, french: french)
            if index > 0 { result += separator(between: pieces[index - 1], and: piece, french: french) }
            result += text
        }
        return result
    }

    /// Ponctuation fermante qui se recolle au mot d'avant quand elle est donnée seule.
    private static let closingAlone: Set<Character> = [",", ".", ";", ":", "!", "?", "…", "»", "”", "\"", ")"]

    /// Ce qui sépare deux morceaux dans `joinedForDisplay` : une espace, une espace insécable (« Earfox ? »), ou
    /// rien (ponctuation recollée). Pour l'interface qui affiche les jetons un par un.
    static func separator(between previous: String, and next: String, french: Bool) -> String {
        if let first = next.first, next.allSatisfy(closingAlone.contains) {
            if french, frenchSpacedBefore.contains(first) { return String(noBreakSpace) }
            return ""
        }
        if let last = previous.last, previous.allSatisfy(opening.contains) {
            return french && last == "«" ? String(noBreakSpace) : ""
        }
        return " "
    }

    // MARK: - Casse

    static func startsWithUppercase(_ text: String) -> Bool {
        text.first(where: \.isLetter)?.isUppercase ?? false
    }

    static func startsWithLowercase(_ text: String) -> Bool {
        text.first(where: \.isLetter)?.isLowercase ?? false
    }

    /// Met en majuscule la première lettre (la ponctuation de début est gardée).
    static func capitalizingFirstLetter(_ text: String) -> String {
        guard let index = text.firstIndex(where: \.isLetter) else { return text }
        return text.replacingCharacters(in: index...index, with: text[index].uppercased())
    }

    // MARK: - Langue

    /// Code de langue de base : "fr-FR" → "fr" ; nil si inconnu.
    static func baseLanguage(_ code: String?) -> String? {
        guard let code = code?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty else { return nil }
        return code.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map { $0.lowercased() }
    }

    static func isFrench(_ code: String?) -> Bool { baseLanguage(code) == "fr" }
}
