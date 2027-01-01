import Foundation

/// Découpe d'un tour mis en forme pour la vue Propre : paragraphes faits de morceaux (un par jeton affiché), et
/// passages non transcrits à part (pastille réécoutable).
///
/// Même règles que `FormattingRenderer.paragraphs` (le texte copié ou exporté) : « … » accroché au mot précédent,
/// nouveau paragraphe à chaque `paragraphBreakBefore`, typographie de la langue par `FormattingText.typeset` et
/// `FormattingText.separator` (espaces insécables du français). Chaque morceau garde les mots bruts dont il vient,
/// pour le surlignage du mot lu et le clic sur l'horodatage.
///
/// `showsRemoved` (⌥ maintenue) : les mots retirés reviennent à leur place, à montrer en gris, sans « … ».
nonisolated enum CleanTextLayout {
    enum Style: Hashable, Sendable {
        case word
        /// Son détecté par le moteur (« (rires) »).
        case sound
        /// Mot retiré du texte propre, montré seulement avec ⌥.
        case removed
    }

    struct Piece: Hashable, Sendable {
        /// Texte prêt à afficher (typographie faite, « … » compris).
        var text: String
        /// Ce qui le sépare du morceau précédent : espace, espace insécable ou rien ; vide pour le premier.
        var separator: String
        /// Mots bruts du tour (`segment.words`) d'où vient ce morceau.
        var words: Range<Int>
        var style: Style
        /// Proposition de la relecture d'où vient ce mot (un clic ramène à sa carte en vue Relu).
        var reviewItemID: UUID?
    }

    enum Block: Hashable, Sendable, Identifiable {
        case paragraph([Piece])
        /// Passage non transcrit : `start`, `end` et l'indice du mot brut.
        case untranscribed(index: Int, start: TimeInterval, end: TimeInterval)

        var id: String {
            switch self {
            case .paragraph(let pieces): "p\(pieces.first?.words.lowerBound ?? 0)-\(pieces.count)"
            case .untranscribed(let index, _, _): "u\(index)"
            }
        }
    }

    static func blocks(of tokens: [FormattedToken], languageCode: String?, showsRemoved: Bool) -> [Block] {
        let french = FormattingText.isFrench(languageCode)
        var blocks: [Block] = []
        var raw: [(text: String, token: FormattedToken, style: Style)] = []
        var pendingBreak = false

        func flush() {
            guard !raw.isEmpty else { return }
            var pieces: [Piece] = []
            for (offset, entry) in raw.enumerated() {
                let separator = offset == 0
                    ? ""
                    : FormattingText.separator(between: raw[offset - 1].text, and: entry.text, french: french)
                pieces.append(Piece(
                    text: FormattingText.typeset(entry.text, french: french),
                    separator: separator,
                    words: wordRange(entry.token.sourceIndices),
                    style: entry.style,
                    reviewItemID: entry.style == .removed ? nil : entry.token.reviewItemID
                ))
            }
            blocks.append(.paragraph(pieces))
            raw = []
        }

        func append(_ text: String, _ token: FormattedToken, _ style: Style) {
            if pendingBreak { flush() }
            pendingBreak = false
            raw.append((text, token, style))
        }

        for token in tokens {
            if token.paragraphBreakBefore { pendingBreak = true }
            if token.kind == .untranscribed {
                flush()
                pendingBreak = false
                blocks.append(.untranscribed(index: token.sourceIndices.first ?? 0, start: token.start, end: token.end))
                continue
            }
            if token.removed {
                if showsRemoved {
                    if !token.text.isEmpty { append(token.text, token, .removed) }
                } else if token.ellipsis, let last = raw.indices.last {
                    raw[last].text = FormattingText.appendingEllipsis(to: raw[last].text)
                }
                continue
            }
            guard !token.text.isEmpty else { continue }
            append(token.text, token, token.kind == .audioEvent ? .sound : .word)
        }
        flush()
        return blocks
    }

    /// Texte d'un paragraphe, tel qu'affiché.
    static func text(of pieces: [Piece]) -> String {
        pieces.map { $0.separator + $0.text }.joined()
    }

    /// Paragraphes en texte (les passages non transcrits sont sautés), pour les tests et l'accessibilité.
    static func paragraphs(of blocks: [Block]) -> [String] {
        blocks.compactMap { block in
            if case .paragraph(let pieces) = block { text(of: pieces) } else { nil }
        }
    }

    private static func wordRange(_ indices: [Int]) -> Range<Int> {
        guard let low = indices.min(), let high = indices.max() else { return 0..<0 }
        return low..<(high + 1)
    }
}

/// Mise en page des tours de la vue Propre gardée d'un affichage à l'autre : sans elle, chaque rendu (mot lu qui
/// avance, survol…) refaisait la typographie de tous les tours, trop lent sur un enregistrement de trois heures.
/// Une entrée par tour et par état de ⌥ ; elle est refaite seulement si les jetons du tour (donc son texte relu ou
/// sa mise en forme) ou la langue changent. Les jetons d'une mise en forme gardée en cache par le coordinateur
/// partagent leur stockage d'un rendu à l'autre : la comparaison est alors immédiate.
/// Volontairement non observée : elle est remplie pendant le calcul de la vue.
final class CleanLayoutCache {
    private struct Key: Hashable {
        var segmentID: UUID
        var showsRemoved: Bool
    }

    private struct Entry {
        var tokens: [FormattedToken]
        var languageCode: String?
        var blocks: [CleanTextLayout.Block]
    }

    private var entries: [Key: Entry] = [:]
    /// Nombre de mises en page calculées (pour les tests).
    private(set) var computations = 0

    func blocks(for segmentID: UUID, tokens: [FormattedToken], languageCode: String?, showsRemoved: Bool) -> [CleanTextLayout.Block] {
        let key = Key(segmentID: segmentID, showsRemoved: showsRemoved)
        if let entry = entries[key], entry.languageCode == languageCode, entry.tokens == tokens { return entry.blocks }
        let blocks = CleanTextLayout.blocks(of: tokens, languageCode: languageCode, showsRemoved: showsRemoved)
        entries[key] = Entry(tokens: tokens, languageCode: languageCode, blocks: blocks)
        computations += 1
        return blocks
    }
}
