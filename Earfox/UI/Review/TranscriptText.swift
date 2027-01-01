import SwiftUI

/// Le texte d'un tour de parole (ou d'une partie, entre deux passages non transcrits), avec le mot en cours
/// surligné et les propositions de la relecture marquées dans le flux du paragraphe.
///
/// Chaque proposition est un lien `earfox-review://<id>` : un clic l'ouvre via `onOpenItem`, sans casser
/// le retour à la ligne ni la sélection de texte. Les fonds et soulignés sont dessinés par `TranscriptRenderer`,
/// qui seul reçoit le mot lu et la proposition ouverte : le contenu du `Text` ne change pas pendant la lecture.
struct TranscriptText: View {
    /// Tous les mots du tour de parole (les indices des morceaux s'y rapportent).
    let words: [TranscriptWord]
    /// Morceaux à afficher, dans l'ordre (aucun passage non transcrit).
    let pieces: [ReviewedPiece]
    /// Mot en cours de lecture (indice dans le tour de parole).
    let activeWordIndex: Int?
    let highlight: Color
    var openItemID: UUID?
    var onOpenItem: (UUID) -> Void = { _ in }

    var body: some View {
        Self.text(words: words, pieces: pieces)
            .font(Theme.transcriptFont)
            .lineSpacing(5)
            // Les liens des propositions gardent la couleur du texte : seuls les fonds les signalent.
            .tint(.primary)
            .textRenderer(TranscriptRenderer(
                activeIndex: activeWordIndex,
                readingColor: highlight.opacity(0.28),
                openItemID: openItemID
            ))
            .textSelection(.enabled)
            .environment(\.openURL, OpenURLAction { url in
                guard let id = ReviewLink.itemID(from: url) else { return .systemAction }
                onOpenItem(id)
                return .handled
            })
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Construit par interpolation dynamique : aucune chaîne à traduire n'est créée.
    static func text(words: [TranscriptWord], pieces: [ReviewedPiece]) -> Text {
        var interpolation = LocalizedStringKey.StringInterpolation(
            literalCapacity: pieces.count, interpolationCount: pieces.count
        )
        for (position, piece) in pieces.enumerated() {
            if position > 0 { interpolation.appendLiteral(" ") }
            interpolation.appendInterpolation(text(for: piece, words: words))
        }
        return Text(LocalizedStringKey(stringInterpolation: interpolation))
    }

    private static func text(for piece: ReviewedPiece, words: [TranscriptWord]) -> Text {
        switch piece {
        case .word(let index):
            let word = words[index]
            var text = Text(verbatim: word.text)
            if word.kind == .audioEvent {
                text = text.font(Theme.transcriptFont.italic()).foregroundStyle(.secondary)
            }
            return text.customAttribute(TranscriptRunAttribute(words: index..<index + 1))

        case .item(let item):
            let shown = item.displayText.trimmingCharacters(in: .whitespacesAndNewlines)
            // Mots retirés par l'utilisateur : l'original reste visible, barré, pour pouvoir y revenir.
            let isRemoved = shown.isEmpty
            var string = AttributedString(isRemoved ? item.original : shown)
            string.link = ReviewLink.url(for: item.id)
            var text = Text(string)
            if isRemoved { text = text.strikethrough().foregroundStyle(.secondary) }
            return text.customAttribute(TranscriptRunAttribute(
                words: item.wordRange, itemID: item.id, mark: ReviewMark(item)
            ))
        }
    }
}

/// Liens des propositions dans le texte : `earfox-review://<uuid>`.
enum ReviewLink {
    static let scheme = "earfox-review"

    static func url(for id: UUID) -> URL {
        URL(string: "\(scheme)://\(id.uuidString)")!
    }

    static func itemID(from url: URL) -> UUID? {
        guard url.scheme == scheme, let host = url.host(percentEncoded: false) else { return nil }
        return UUID(uuidString: host)
    }
}

/// Comment une proposition est marquée dans le texte.
enum ReviewMark: Hashable {
    /// Texte changé (correction en vigueur, proposition acceptée ou réécrite) : fond bleu léger.
    case applied
    /// Suggestion en attente : texte d'origine souligné en pointillé.
    case suggested
    /// Besoin de toi : fond ambre.
    case question
    /// Proposition écartée : texte d'origine, à peine marqué.
    case dismissed

    init(_ item: ReviewItem) {
        if item.isInEffect {
            self = .applied
            return
        }
        switch (item.decision, item.level) {
        case (.pending, .question): self = .question
        case (.pending, _): self = .suggested
        default: self = .dismissed
        }
    }
}

/// Attaché à chaque mot ou proposition du `Text`, pour que le renderer les retrouve.
struct TranscriptRunAttribute: TextAttribute {
    /// Mots couverts, en indices du tour de parole.
    var words: Range<Int>
    var itemID: UUID?
    var mark: ReviewMark?
}

/// Dessine le texte tel quel, avec derrière : les marques des propositions et le mot en cours.
struct TranscriptRenderer: TextRenderer {
    var activeIndex: Int?
    var readingColor: Color
    var openItemID: UUID?

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            // Une proposition peut tenir sur plusieurs morceaux d'une même ligne : un seul fond par ligne.
            var marks: [(id: UUID, mark: ReviewMark, rect: CGRect, baseline: CGFloat)] = []
            var reading: CGRect?
            for run in line {
                guard let attribute = run[TranscriptRunAttribute.self] else { continue }
                let bounds = run.typographicBounds
                let rect = bounds.rect
                if let id = attribute.itemID, let mark = attribute.mark {
                    if let index = marks.firstIndex(where: { $0.id == id }) {
                        marks[index].rect = marks[index].rect.union(rect)
                    } else {
                        marks.append((id, mark, rect, bounds.origin.y))
                    }
                }
                if let activeIndex, attribute.words.contains(activeIndex) {
                    reading = reading.map { $0.union(rect) } ?? rect
                }
            }
            for entry in marks {
                drawMark(entry.mark, rect: entry.rect, baseline: entry.baseline, isOpen: entry.id == openItemID, in: &context)
            }
            if let reading {
                context.fill(Path(roundedRect: reading.insetBy(dx: -2, dy: -1), cornerRadius: 4), with: .color(readingColor))
            }
            context.draw(line)
        }
    }

    private func drawMark(_ mark: ReviewMark, rect: CGRect, baseline: CGFloat, isOpen: Bool, in context: inout GraphicsContext) {
        let background = Path(roundedRect: rect.insetBy(dx: -3, dy: -1.5), cornerRadius: 5)
        switch mark {
        case .applied:
            context.fill(background, with: .color(Theme.reviewBlue.opacity(isOpen ? 0.30 : 0.15)))
        case .question:
            context.fill(background, with: .color(Theme.reviewAmber.opacity(isOpen ? 0.50 : 0.30)))
        case .suggested:
            if isOpen { context.fill(background, with: .color(Theme.reviewBlue.opacity(0.13))) }
            dottedUnderline(rect: rect, baseline: baseline, color: Theme.reviewBlue.opacity(0.8), in: &context)
        case .dismissed:
            if isOpen { context.fill(background, with: .color(Color.primary.opacity(0.07))) }
            dottedUnderline(rect: rect, baseline: baseline, color: Color.primary.opacity(0.18), in: &context)
        }
    }

    private func dottedUnderline(rect: CGRect, baseline: CGFloat, color: Color, in context: inout GraphicsContext) {
        var path = Path()
        let y = baseline + 3
        path.move(to: CGPoint(x: rect.minX + 1, y: y))
        path.addLine(to: CGPoint(x: rect.maxX - 1, y: y))
        context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, dash: [0.01, 3.4]))
    }
}
