import Foundation

/// Tour « à mettre à jour » (`.outdated`) : une décision de relecture a changé quelques mots depuis la mise en forme.
/// Plutôt que de perdre toute la ponctuation du LLM jusqu'à la prochaine mise à jour, le tour garde celle des mots
/// qui n'ont pas changé.
///
/// Point de départ : les jetons des règles fixes du texte relu actuel (`rules`), donc les mots, les retraits et les
/// « … » d'aujourd'hui. Seuls la ponctuation de bord, la casse et les coupures de paragraphe viennent de l'ancienne
/// mise en forme (`previous`) :
/// - un mot brut inchangé (même sorte, mêmes mots bruts, même clé) reprend sa forme d'avant, s'il est gardé des
///   deux côtés ;
/// - un mot relu inchangé (issu d'une proposition) garde son texte relu, casse comprise (« écrire soi-même » a pu
///   ne changer que la casse) : il ne reprend que la ponctuation de bord d'avant ;
/// - les mots changés (entre deux mots inchangés) gardent leur texte relu, avec la ponctuation de début du premier
///   mot d'avant et celle de fin du dernier ; des mots supprimés laissent leur fin de phrase au mot précédent ;
/// - la ponctuation donnée comme un mot à part (« ? » de Scribe) reste retirée si le mot qui l'avait absorbée a
///   repris sa forme, sinon elle revient ;
/// - un mot qui ouvre une phrase (premier mot d'un passage changé ou mot relu qui avait une majuscule, mot qui suit
///   une fin de phrase après un passage changé) prend une majuscule, seulement s'il est tout en minuscules :
///   « iPhone » ou « EarFox » restent tels quels.
/// Résultat garanti : un jeton par mot relu, dans l'ordre, avec les mêmes mots que `rules` (aucun perdu, aucun
/// inventé) ; la ponctuation et la casse du moteur restent sur tout ce que l'ancienne mise en forme ne couvre pas.
nonisolated enum FormattingCarryOver {
    static func apply(from previous: [FormattedToken], to rules: [FormattedToken]) -> [FormattedToken] {
        guard !previous.isEmpty, !rules.isEmpty else { return rules }
        var tokens = rules
        let pairs = FormattingAligner.longestCommonSubsequence(previous.map(identity), rules.map(identity))
        // Jetons qui ont repris (en tout ou en partie) la forme d'avant : la ponctuation à part peut s'y fondre.
        var formed = Set<Int>()

        // Mots relus inchangés qui ouvraient une phrase (majuscule d'avant) : majuscule à reposer après l'étape 2.
        var reviewedStarts: [Int] = []

        // 1. Mots inchangés.
        for (old, new) in pairs {
            tokens[new].paragraphBreakBefore = previous[old].paragraphBreakBefore
            guard !previous[old].removed, !tokens[new].removed, tokens[new].kind != .untranscribed,
                  !FormattingText.isPunctuationOnly(tokens[new].text)
            else { continue }
            if tokens[new].reviewItemID != nil {
                // Mot relu : le texte de la relecture fait foi, seule la ponctuation de bord vient d'avant.
                let edges = FormattingText.parts(of: previous[old].text)
                tokens[new].text = reshaped(tokens[new].text, leading: String(edges.leading), trailing: String(edges.trailing))
                if FormattingText.startsWithUppercase(previous[old].text) { reviewedStarts.append(new) }
            } else {
                tokens[new].text = previous[old].text
            }
            formed.insert(new)
        }

        // 2. Passages changés, entre deux mots inchangés.
        let anchors = [(-1, -1)] + pairs + [(previous.count, rules.count)]
        for (before, after) in zip(anchors, anchors.dropFirst()) {
            let oldGap = (before.0 + 1)..<after.0
            let newGap = (before.1 + 1)..<after.1
            guard !oldGap.isEmpty || !newGap.isEmpty else { continue }
            if oldGap.contains(where: { previous[$0].paragraphBreakBefore }) {
                if let first = newGap.first ?? (after.1 < tokens.count ? after.1 : nil), first > 0 {
                    tokens[first].paragraphBreakBefore = true
                }
            }
            let oldWords = oldGap.filter { isWord(previous[$0]) }
            let newWords = newGap.filter { isWord(tokens[$0]) }
            if let oldFirst = oldWords.first, let oldLast = oldWords.last {
                if let newFirst = newWords.first, let newLast = newWords.last {
                    let leading = String(FormattingText.parts(of: previous[oldFirst].text).leading)
                    let trailing = String(FormattingText.parts(of: previous[oldLast].text).trailing)
                    tokens[newFirst].text = reshaped(tokens[newFirst].text, leading: leading, trailing: nil)
                    tokens[newLast].text = reshaped(tokens[newLast].text, leading: nil, trailing: trailing)
                    formed.formUnion([newFirst, newLast])
                    if FormattingText.startsWithUppercase(previous[oldFirst].text), startsSentence(at: newFirst, in: tokens) {
                        capitalizeIfLowercase(&tokens[newFirst])
                    }
                } else if let stop = FormattingText.finalStop(previous[oldLast].text),
                          let kept = (0..<newGap.lowerBound).last(where: { isWord(tokens[$0]) }),
                          !FormattingText.endsSentence(tokens[kept].text) {
                    // Mots supprimés en fin de phrase : la fin de phrase passe au mot précédent.
                    tokens[kept].text = FormattingText.appendingStop(stop, to: tokens[kept].text)
                }
            }
            // Majuscule du mot qui suit le passage, s'il ouvre maintenant une phrase.
            if let next = (newGap.lowerBound..<tokens.count).first(where: { isWord(tokens[$0]) }),
               startsSentence(at: next, in: tokens) {
                capitalizeIfLowercase(&tokens[next])
            }
        }

        // Mots relus inchangés qui ouvrent toujours une phrase : la majuscule que le LLM leur avait mise.
        for index in reviewedStarts where startsSentence(at: index, in: tokens) {
            capitalizeIfLowercase(&tokens[index])
        }

        // 3. Ponctuation donnée comme un mot à part, fondue avant dans un mot qui a repris sa forme.
        for (old, new) in pairs where previous[old].removed && previous[old].removalReason == .punctuation
            && !tokens[new].removed && FormattingText.isPunctuationOnly(tokens[new].text) {
            let opens = tokens[new].text.allSatisfy { FormattingText.opening.contains($0) || $0.isWhitespace }
            let anchor = opens
                ? ((new + 1)..<tokens.count).first { !tokens[$0].removed && !FormattingText.isPunctuationOnly(tokens[$0].text) }
                : (0..<new).last { !tokens[$0].removed && !FormattingText.isPunctuationOnly(tokens[$0].text) }
            guard let anchor, formed.contains(anchor) else { continue }
            tokens[new].removed = true
            tokens[new].removalReason = .punctuation
        }
        return tokens
    }

    /// Ce qui fait qu'un jeton est « le même » d'une version à l'autre : sorte, mots bruts d'origine, mot brut ou mot
    /// d'une proposition de la relecture (le même mot repris dans une proposition n'est pas le même : elle a pu en
    /// ajouter avant lui ; l'identifiant de la proposition ne compte pas, il change si la relecture est relancée),
    /// clés des mots (casse et ponctuation de bord ignorées ; vide pour la ponctuation seule et les passages non
    /// transcrits).
    private static func identity(_ token: FormattedToken) -> String {
        let indices = token.sourceIndices.map(String.init).joined(separator: ",")
        let item = token.reviewItemID == nil ? "brut" : "relu"
        return "\(token.kind.rawValue)|\(indices)|\(item)|\(FormattingText.keys(token.text).joined(separator: " "))"
    }

    /// Mot gardé du texte propre (pas un son, une balise, un passage non transcrit ni de la ponctuation seule).
    private static func isWord(_ token: FormattedToken) -> Bool {
        !token.removed && token.kind == .word && !FormattingText.isPunctuationOnly(token.text)
            && !FormattingText.isBracketedTag(token.text) && !FormattingText.key(token.text).isEmpty
    }

    /// Majuscule de début de phrase, seulement sur un mot tout en minuscules : « iPhone », « EarFox » ou un sigle
    /// gardent leur casse.
    private static func capitalizeIfLowercase(_ token: inout FormattedToken) {
        let core = FormattingText.parts(of: token.text).core
        guard core.contains(where: \.isLetter), !core.contains(where: \.isUppercase) else { return }
        token.text = FormattingText.capitalizingFirstLetter(token.text)
    }

    /// Vrai si le jeton ouvre une phrase : rien de visible avant lui dans le tour, ou une fin de phrase (« . ! ? »,
    /// pas « … ») juste avant.
    private static func startsSentence(at index: Int, in tokens: [FormattedToken]) -> Bool {
        guard let previous = (0..<index).last(where: { !tokens[$0].removed && !tokens[$0].text.isEmpty && tokens[$0].kind != .untranscribed })
        else { return true }
        return FormattingText.finalStop(tokens[previous].text) != nil
    }

    /// `text` avec la ponctuation de début (`leading`) ou de fin (`trailing`) d'un autre mot à la place de la sienne,
    /// si cet autre mot en avait une ; les symboles de bord qui ne sont pas de la ponctuation (« % », « ' ») restent.
    private static func reshaped(_ text: String, leading: String?, trailing: String?) -> String {
        let parts = FormattingText.parts(of: text)
        guard !parts.core.isEmpty else { return text }
        var newLeading = String(parts.leading)
        if let leading {
            let punctuation = FormattingText.sanitizedLeading(leading)
            if !punctuation.isEmpty {
                newLeading = punctuation + FormattingText.edgeSymbols(parts.leading, allowed: FormattingText.allowedLeading)
            }
        }
        var newTrailing = String(parts.trailing)
        if let trailing {
            let punctuation = FormattingText.sanitizedTrailing(trailing)
            if !punctuation.isEmpty {
                newTrailing = FormattingText.edgeSymbols(parts.trailing, allowed: FormattingText.allowedTrailing) + punctuation
            }
        }
        return newLeading + parts.core + newTrailing
    }
}
