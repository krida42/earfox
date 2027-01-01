import Foundation

/// Règles fixes de la mise en forme, appliquées tour par tour avec les horodatages des mots.
///
/// Bruits de remplissage (« euh », « hum », « uh », « um »…, listes choisies selon la langue) :
/// - un tour fait seulement de remplissages (« mmh », « hum hum ») est une réponse : tout est gardé ;
/// - en tout début de tour (aucun mot gardé avant), retiré, sans « … » ;
/// - suivi d'une vraie pause (`pauseThreshold`, 0,6 s par défaut) ou en fin de tour, retiré et remplacé par « … »
///   pour garder l'hésitation, mais jamais deux « … » de suite, ni juste après un son, un passage non transcrit
///   ou de la ponctuation seule (ils marquent déjà la coupure) ;
/// - ailleurs, retiré.
/// Jamais un remplissage : un mot tout en majuscules (« MM. », « ER »), un mot qui suit un nombre (« 5 mm »).
/// Tics lexicaux (« du coup », « en fait », « genre », « tu vois » ; « like », « you know », « I mean ») : gardés,
/// sauf avec `removeLexicalTics`, et seulement là où ce sont des tics (« le genre humain », « il en fait partie »,
/// « à cause du coup reçu », « Tu sais ce qu'il faut faire ? », « Do you know him? » restent). Les sons
/// (« (rires) », y compris écrits comme un mot) et les passages non transcrits sont toujours gardés.
///
/// Quand un mot retiré portait une fin de phrase ou une majuscule de début de phrase, elle passe au mot voisin
/// (« C'est bien euh. » → « C'est bien. » ; « Oui ? Euh non. » → « Oui ? Non. ») : le texte reste propre sans LLM.
nonisolated enum FormattingRules {
    // MARK: - Bruits de remplissage

    /// Une suite d'une même lettre, répétée entre `min` et `max` fois.
    struct Run: Hashable, Sendable {
        var letter: Character
        var min: Int
        var max: Int
    }

    /// Motif d'un bruit de remplissage : « e+u+h+ » = un ou plusieurs « e », puis « u », puis « h ».
    /// Syntaxe : une lettre, suivie de « + » (au moins une), « * » (zéro ou plus), « ? » (zéro ou une), ou d'un
    /// chiffre et « + » (« m2+ » = au moins deux « m ») ; seule, exactement une. Deux suites voisines ont toujours
    /// des lettres différentes. Le motif couvre tout le mot : « m2+ » ne prend que « mm », « mmm »…
    static func pattern(_ spec: String) -> [Run] {
        var runs: [Run] = []
        var characters = Array(spec)[...]
        while let letter = characters.popFirst() {
            var run = Run(letter: letter, min: 1, max: 1)
            if let digit = characters.first?.wholeNumberValue, characters.dropFirst().first == "+" {
                characters.removeFirst(2)
                run.min = digit
                run.max = .max
            } else if let modifier = characters.first, "+*?".contains(modifier) {
                characters.removeFirst()
                switch modifier {
                case "+": run.max = .max
                case "*": run.min = 0; run.max = .max
                default: run.min = 0
                }
            }
            runs.append(run)
        }
        return runs
    }

    /// Sons nasaux communs à toutes les langues : hm, hmm, mh, mmh, mm, mhm.
    static let commonFillers = ["h+m+", "m+h+", "m2+", "m+h+m+"].map(pattern)
    /// Français : euh, euhh, heu, eum, euhm, hum, plus les sons communs. Pas « eu » (participe d'« avoir »).
    static let frenchFillers = ["e+u+h+", "e+u+h*m+", "h+e+u+h*", "h+u+m+"].map(pattern) + commonFillers
    /// Anglais : uh, um, uhm, er, erm, plus les sons communs. Pas « err » (verbe).
    static let englishFillers = ["u+h+", "u+m+", "u+h+m+", "e+rm*"].map(pattern) + commonFillers
    /// Allemand : äh, ähm, öh, öhm, plus les sons communs.
    static let germanFillers = ["ä+h+m*", "ö+h+m*"].map(pattern) + commonFillers
    /// Langue inconnue : seulement les sons sans ambiguïté (euh, euhm, heu, uh, uhm, erm, äh, öh, hmm, mmh…) ;
    /// ni « er » (« Er hat… »), ni « um » (« um carro »), ni « hum ».
    static let unambiguousFillers = ["e+u+h+", "e+u+h+m+", "h+e+u+h*", "u+h+", "u+h+m+", "e+r+m+", "ä+h+m*", "ö+h+m*"].map(pattern)
        + commonFillers

    /// Motifs de la langue de la transcription ; langue inconnue : sons sans ambiguïté ; autre langue : sons communs.
    static func fillerPatterns(for languageCode: String?) -> [[Run]] {
        switch FormattingText.baseLanguage(languageCode) {
        case "fr": frenchFillers
        case "en": englishFillers
        case "de": germanFillers
        case nil: unambiguousFillers
        default: commonFillers
        }
    }

    /// Vrai si la clé du mot (`FormattingText.key`) suit l'un des motifs.
    static func isFiller(key: String, patterns: [[Run]]) -> Bool {
        !key.isEmpty && patterns.contains { matches(key, $0) }
    }

    static func matches(_ word: String, _ runs: [Run]) -> Bool {
        var characters = word[...]
        for run in runs {
            var count = 0
            while count < run.max, let first = characters.first, first == run.letter {
                characters.removeFirst()
                count += 1
            }
            if count < run.min { return false }
        }
        return characters.isEmpty
    }

    // MARK: - Tics lexicaux

    /// Un tic lexical et ce qui en fait autre chose qu'un tic à cet endroit.
    struct LexicalTic: Sendable {
        /// Mots du tic, en clés (`FormattingText.key`).
        var words: [String]
        /// Retiré seulement s'il est détaché des deux côtés : début ou fin de tour, ponctuation, son.
        var mustBeDetached = false
        /// Retiré seulement s'il est détaché d'un côté au moins.
        var mustBeDetachedOnOneSide = false
        /// Gardé en début de phrase quand la phrase est une question (« Tu sais ce qu'il faut faire ? »).
        var keptAtQuestionStart = false
        /// Gardé si le mot précédent est l'un de ceux-là (« le genre », « il en fait »).
        var keepAfter: Set<String> = []
        /// Gardé si le mot suivant, sans ponctuation entre les deux, est l'un de ceux-là ou commence par l'un des
        /// préfixes (« du coup de fil », « en fait partie »).
        var keepBefore: Set<String> = []
        var keepBeforePrefixes: [String] = []
    }

    private static let frenchDeterminers: Set<String> = [
        "le", "la", "les", "l'", "un", "une", "ce", "cet", "cette", "ces", "du", "des", "de", "d'",
        "mon", "ton", "son", "ma", "ta", "sa", "mes", "tes", "ses", "notre", "votre", "nos", "vos", "leur", "leurs",
        "quel", "quelle", "quels", "quelles", "même", "tout", "toute", "tous", "toutes", "aucun", "aucune",
        "chaque", "autre", "au", "aux", "bon", "mauvais", "nouveau", "seul", "drôle", "sans",
    ]

    static let frenchTics: [LexicalTic] = [
        LexicalTic(
            words: ["du", "coup"], mustBeDetachedOnOneSide: true,
            keepBefore: ["de", "que", "qui", "dont", "où"], keepBeforePrefixes: ["d'", "qu'"]
        ),
        LexicalTic(
            words: ["en", "fait"],
            keepAfter: [
                "il", "elle", "on", "ils", "elles", "ça", "cela", "ceci", "qui", "ce",
                "qu'il", "qu'elle", "qu'on", "qu'ils", "qu'elles",
            ],
            keepBefore: frenchDeterminers.union(["partie", "trop", "autant", "exprès", "rien", "plus", "moins", "beaucoup", "assez"])
        ),
        LexicalTic(words: ["genre"], keepAfter: frenchDeterminers, keepBefore: ["de", "humain", "humains"], keepBeforePrefixes: ["d'"]),
        LexicalTic(words: ["tu", "vois"], mustBeDetached: true, keptAtQuestionStart: true),
        LexicalTic(words: ["tu", "sais"], mustBeDetached: true, keptAtQuestionStart: true),
        LexicalTic(words: ["vous", "voyez"], mustBeDetached: true, keptAtQuestionStart: true),
        LexicalTic(words: ["vous", "savez"], mustBeDetached: true, keptAtQuestionStart: true),
    ]

    static let englishTics: [LexicalTic] = [
        LexicalTic(words: ["like"], mustBeDetached: true),
        LexicalTic(words: ["you", "know"], mustBeDetached: true, keptAtQuestionStart: true),
        LexicalTic(words: ["i", "mean"], mustBeDetached: true),
    ]

    static func lexicalTics(for languageCode: String?) -> [LexicalTic] {
        switch FormattingText.baseLanguage(languageCode) {
        case "fr": frenchTics
        case "en": englishTics
        case nil: frenchTics + englishTics
        default: []
        }
    }

    // MARK: - Application

    /// Applique les règles fixes à un tour relu. Renvoie un jeton par mot relu, dans l'ordre.
    static func apply(to words: [ReviewedWord], languageCode: String?, options: FormattingOptions) -> [FormattedToken] {
        var tokens = words.map {
            FormattedToken(
                text: $0.text, sourceIndices: $0.sourceIndices, kind: $0.kind,
                start: $0.start, end: $0.end, reviewItemID: $0.reviewItemID
            )
        }
        // Les balises de son écrites comme des mots (« (rires) ») ne sont pas des mots : clé vide, comme un son.
        let isSound = words.map { $0.kind == .audioEvent || ($0.kind == .word && FormattingText.isBracketedTag($0.text)) }
        let keys = words.indices.map { words[$0].kind == .word && !isSound[$0] ? FormattingText.key(words[$0].text) : "" }
        let isPunctuation = words.indices.map { words[$0].kind == .word && !isSound[$0] && FormattingText.isPunctuationOnly(words[$0].text) }
        let patterns = fillerPatterns(for: languageCode)
        let isFiller = words.indices.map { index in
            guard words[index].kind == .word, !FormattingText.isAllCaps(words[index].text),
                  Self.isFiller(key: keys[index], patterns: patterns)
            else { return false }
            // « 5 mm », « 3 hm » : une unité après un nombre, pas un son.
            let previous = (0..<index).last { !keys[$0].isEmpty }
            return !(previous.map { FormattingText.isNumber(key: keys[$0]) } ?? false)
        }
        let isTic = options.removeLexicalTics
            ? ticMask(words: words, keys: keys, isFiller: isFiller, tics: lexicalTics(for: languageCode))
            : Array(repeating: false, count: words.count)

        // Un tour fait seulement de remplissages (et de tics) est une réponse : on garde tout.
        let spoken = words.indices.filter { !keys[$0].isEmpty }
        if spoken.isEmpty || spoken.allSatisfy({ isFiller[$0] || isTic[$0] }) { return tokens }

        var hasKeptWord = false
        // Faux juste après un « … » (jamais deux de suite) et juste après un son, un passage non transcrit ou de la
        // ponctuation seule, qui marquent déjà la coupure.
        var ellipsisAllowed = true
        for index in tokens.indices {
            if words[index].kind != .word || isSound[index] || isPunctuation[index] {
                ellipsisAllowed = false
            } else if isTic[index] {
                tokens[index].removed = true
                tokens[index].removalReason = .lexicalTic
            } else if isFiller[index] {
                tokens[index].removed = true
                tokens[index].removalReason = .filler
                if hasKeptWord, ellipsisAllowed, pauseFollows(index, in: words, threshold: options.pauseThreshold) {
                    tokens[index].ellipsis = true
                    ellipsisAllowed = false
                }
            } else {
                hasKeptWord = hasKeptWord || !keys[index].isEmpty
                ellipsisAllowed = true
            }
        }
        carryPunctuationAndCase(in: &tokens, keys: keys, isPunctuation: isPunctuation)
        return tokens
    }

    /// Vrai si le mot est suivi d'une vraie pause, ou s'il finit le tour (la phrase reste en suspens).
    private static func pauseFollows(_ index: Int, in words: [ReviewedWord], threshold: TimeInterval) -> Bool {
        let next = index + 1
        guard next < words.count else { return true }
        return words[next].start - words[index].end >= threshold - 1e-9
    }

    /// Mots qui forment un tic lexical à retirer.
    private static func ticMask(words: [ReviewedWord], keys: [String], isFiller: [Bool], tics: [LexicalTic]) -> [Bool] {
        var mask = Array(repeating: false, count: words.count)
        guard !tics.isEmpty else { return mask }
        let sorted = tics.sorted { $0.words.count > $1.words.count }
        let boundary = FormattingText.softPunctuation.union(FormattingText.sentenceEnders)
        func endsWithBoundary(_ index: Int) -> Bool {
            FormattingText.lastMark(words[index].text).map(boundary.contains) ?? false
        }
        func isSpokenWord(_ index: Int) -> Bool { !keys[index].isEmpty && !isFiller[index] }
        /// Son, passage non transcrit, balise ou ponctuation seule : une coupure.
        func isBreak(_ index: Int) -> Bool { keys[index].isEmpty }
        func previousSpoken(before index: Int) -> Int? { (0..<index).last(where: isSpokenWord) }
        func nextSpoken(after index: Int) -> Int? { ((index + 1)..<words.count).first(where: isSpokenWord) }
        /// La phrase qui commence en `index` finit par « ? » (mot ou ponctuation seule).
        func sentenceIsQuestion(from index: Int) -> Bool {
            for position in index..<words.count where words[position].kind == .word {
                if let mark = FormattingText.lastMark(words[position].text), FormattingText.sentenceEnders.contains(mark) {
                    return mark == "?"
                }
            }
            return false
        }

        var index = 0
        while index < words.count {
            var matchedLength = 0
            for tic in sorted {
                let length = tic.words.count
                guard index + length <= words.count,
                      (0..<length).allSatisfy({ keys[index + $0] == tic.words[$0] && !isFiller[index + $0] })
                else { continue }
                let last = index + length - 1
                let previous = previousSpoken(before: index)
                let next = nextSpoken(after: last)
                if let previous, tic.keepAfter.contains(keys[previous]) { continue }
                let attachedToNext = !endsWithBoundary(last) && next == last + 1
                if let next, attachedToNext,
                   tic.keepBefore.contains(keys[next]) || tic.keepBeforePrefixes.contains(where: keys[next].hasPrefix) {
                    continue
                }
                // À gauche : début du tour, coupure juste avant, ou ponctuation.
                let left = previous == nil
                    || isBreak(index - 1)
                    || endsWithBoundary(index - 1)
                    || previous.map(endsWithBoundary) == true
                // À droite : fin du tour, ponctuation sur le tic, ou coupure juste après.
                let right = next == nil
                    || endsWithBoundary(last)
                    || (last + 1 < words.count && isBreak(last + 1))
                if tic.mustBeDetached, !(left && right) { continue }
                if tic.mustBeDetachedOnOneSide, !(left || right) { continue }
                if tic.keptAtQuestionStart {
                    // Début de phrase : rien avant dans le tour, ou une fin de phrase (mot ou ponctuation seule).
                    let before = (0..<index).last { words[$0].kind == .word && !isFiller[$0] && !words[$0].text.isEmpty }
                    let startsSentence = before.map { FormattingText.endsSentence(words[$0].text) } ?? true
                    if startsSentence, sentenceIsQuestion(from: index) { continue }
                }
                matchedLength = length
                break
            }
            if matchedLength > 0 {
                for offset in 0..<matchedLength { mask[index + offset] = true }
                index += matchedLength
            } else {
                index += 1
            }
        }
        return mask
    }

    /// Reporte sur les voisins gardés la fin de phrase et la majuscule de début de phrase des mots retirés, et
    /// retire une virgule laissée en fin de tour. La ponctuation seule (« ? » de Scribe) compte comme une fin de
    /// phrase pour ce qui suit.
    private static func carryPunctuationAndCase(in tokens: inout [FormattedToken], keys: [String], isPunctuation: [Bool]) {
        func isKeptWord(_ index: Int) -> Bool { !tokens[index].removed && !keys[index].isEmpty }
        func isKeptText(_ index: Int) -> Bool { !tokens[index].removed && (!keys[index].isEmpty || isPunctuation[index]) }
        var start = 0
        while start < tokens.count {
            guard tokens[start].removed else {
                start += 1
                continue
            }
            var end = start
            while end < tokens.count, tokens[end].removed { end += 1 }
            // Dernier mot ou signe gardé avant les mots retirés, et premier mot gardé après.
            let previous = (0..<start).last(where: isKeptText)
            let next = (end..<tokens.count).first(where: isKeptWord)
            let first = tokens[start]
            let last = tokens[end - 1]

            if let previous {
                let previousText = tokens[previous].text
                if var stop = FormattingText.finalStop(last.text), !FormattingText.endsSentence(previousText) {
                    // « Je sais pas, tu vois ? » : la question était celle du tic, pas de la phrase.
                    if last.removalReason == .lexicalTic, stop == "?" { stop = "." }
                    tokens[previous].text = isPunctuation[previous]
                        ? String(stop)
                        : FormattingText.appendingStop(stop, to: previousText)
                } else if next == nil {
                    if isPunctuation[previous], previousText.allSatisfy({ FormattingText.softPunctuation.contains($0) || $0.isWhitespace }) {
                        // « C'est ça , euh » : la virgule seule ne reste pas en fin de tour.
                        tokens[previous].removed = true
                        tokens[previous].removalReason = .punctuation
                    } else if !isPunctuation[previous] {
                        tokens[previous].text = FormattingText.trimmingTrailingSoftPunctuation(previousText)
                    }
                }
            }
            let startsSentence = previous.map { FormattingText.endsSentence(tokens[$0].text) } ?? true
            if startsSentence, FormattingText.startsWithUppercase(first.text),
               let next, FormattingText.startsWithLowercase(tokens[next].text) {
                tokens[next].text = FormattingText.capitalizingFirstLetter(tokens[next].text)
            }
            start = end
        }
    }
}
