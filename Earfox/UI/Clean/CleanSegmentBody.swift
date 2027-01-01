import SwiftUI

/// Le contenu d'un tour en vue Propre : ses paragraphes et, à leur place, les passages non transcrits.
/// Le mot lu est surligné comme en vue Relu (`TranscriptRenderer`), grâce aux mots bruts de chaque morceau.
struct CleanSegmentBody: View {
    let blocks: [CleanTextLayout.Block]
    let activeWordIndex: Int?
    let color: Color
    let player: PlayerModel
    /// Clic sur un mot corrigé par la relecture : retour à sa carte, en vue Relu.
    var onOpenItem: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks) { block in
                switch block {
                case .paragraph(let pieces):
                    CleanParagraphText(pieces: pieces, activeWordIndex: activeWordIndex, highlight: color, onOpenItem: onOpenItem)
                case .untranscribed(let index, let start, let end):
                    UntranscribedChip(
                        passage: .untranscribed(start: start, end: end),
                        isActive: activeWordIndex == index,
                        color: color,
                        player: player
                    )
                }
            }
        }
    }
}

/// Un paragraphe propre. Les mots retirés (⌥) sont en gris ; les sons en italique, comme en vue Relu.
struct CleanParagraphText: View {
    let pieces: [CleanTextLayout.Piece]
    let activeWordIndex: Int?
    let highlight: Color
    var onOpenItem: (UUID) -> Void = { _ in }

    var body: some View {
        Self.text(pieces)
            .font(Theme.transcriptFont)
            .lineSpacing(5)
            .tint(.primary)
            .textRenderer(TranscriptRenderer(activeIndex: activeWordIndex, readingColor: highlight.opacity(0.28)))
            .textSelection(.enabled)
            .environment(\.openURL, OpenURLAction { url in
                guard let id = ReviewLink.itemID(from: url) else { return .systemAction }
                onOpenItem(id)
                return .handled
            })
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Construit par interpolation : aucune chaîne à traduire n'est créée.
    static func text(_ pieces: [CleanTextLayout.Piece]) -> Text {
        var interpolation = LocalizedStringKey.StringInterpolation(
            literalCapacity: 0, interpolationCount: pieces.count * 2
        )
        for piece in pieces {
            if !piece.separator.isEmpty { interpolation.appendInterpolation(Text(verbatim: piece.separator)) }
            interpolation.appendInterpolation(text(for: piece))
        }
        return Text(LocalizedStringKey(stringInterpolation: interpolation))
    }

    private static func text(for piece: CleanTextLayout.Piece) -> Text {
        var string = AttributedString(piece.text)
        if let id = piece.reviewItemID { string.link = ReviewLink.url(for: id) }
        var text = Text(string)
        switch piece.style {
        case .word:
            break
        case .sound:
            text = text.font(Theme.transcriptFont.italic()).foregroundStyle(.secondary)
        case .removed:
            text = text.foregroundStyle(Color.secondary.opacity(0.75))
        }
        return text.customAttribute(TranscriptRunAttribute(words: piece.words))
    }
}
