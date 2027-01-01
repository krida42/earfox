import Foundation

/// Parcours des propositions de la relecture.
enum ReviewNavigation {
    /// Prochaine proposition à vérifier après `current`, dans l'ordre du texte ; repart du début à la fin.
    /// Nil s'il n'y a plus rien à vérifier.
    static func nextAttentionItem(after current: UUID?, in review: Review, transcript: Transcript) -> ReviewItem? {
        let ordered = review.ordered(in: transcript)
        let pending = ordered.filter(\.needsAttention)
        guard let first = pending.first else { return nil }
        guard let current, let position = ordered.firstIndex(where: { $0.id == current }) else { return first }
        return ordered[(position + 1)...].first(where: \.needsAttention)
            ?? pending.first(where: { $0.id != current })
            ?? first
    }

    /// Passage audio d'une proposition, de 0,5 s avant à 0,5 s après ses mots.
    static func passage(of item: ReviewItem, in words: [TranscriptWord]) -> ClosedRange<TimeInterval>? {
        guard item.wordRange.lowerBound >= 0, item.wordRange.upperBound <= words.count,
              let first = words[item.wordRange].first, let last = words[item.wordRange].last
        else { return nil }
        let start = max(0, first.start - 0.5)
        return start...max(start, last.end + 0.5)
    }

    /// Contexte normalisé pour comparer : espaces de bord retirés, vide = absent.
    static func normalizedContext(_ context: String?) -> String? {
        let trimmed = context?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}
