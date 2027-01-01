import CryptoKit
import Foundation

/// Un mot du texte relu : un mot brut, ou un mot d'une proposition de la relecture en vigueur.
nonisolated struct ReviewedWord: Hashable, Sendable {
    var text: String
    var kind: TranscriptWord.Kind
    var start: TimeInterval
    var end: TimeInterval
    /// Indices des mots bruts d'origine dans `segment.words`.
    var sourceIndices: [Int]
    /// Proposition de la relecture d'où vient ce mot.
    var reviewItemID: UUID?
}

/// Le texte de départ de la mise en forme : la transcription brute avec les propositions de la relecture en
/// vigueur appliquées (`Review.pieces(for:)`, `ReviewItem.isInEffect`, `displayText`).
///
/// Un mot issu d'une proposition remplace sa plage : s'il y a autant de mots que dans l'original, chacun reprend
/// l'horodatage et l'indice du mot qu'il remplace ; sinon la durée de la plage est répartie sur les mots de
/// remplacement (au prorata de leur longueur) et chacun porte toute la plage d'indices. Une proposition réécrite
/// en texte vide retire ses mots du texte relu : c'est un choix de la relecture, pas de la mise en forme.
nonisolated enum ReviewedText {
    /// La relecture si elle porte sur cette version de la transcription, sinon nil (ses propositions visent
    /// d'autres mots).
    static func applicableReview(_ review: Review?, for transcript: Transcript) -> Review? {
        guard let review, review.matches(transcript) else { return nil }
        return review
    }

    /// Propositions de la relecture rangées par tour, dans leur ordre : à faire une fois pour toute la transcription
    /// (chercher celles d'un tour dans toute la relecture, tour après tour, coûte trop cher sur un long enregistrement).
    static func itemsBySegment(_ review: Review?) -> [UUID: [ReviewItem]] {
        guard let review else { return [:] }
        return Dictionary(grouping: review.items, by: \.segmentID)
    }

    /// Mots relus d'un tour, dans l'ordre (passages non transcrits et sons compris).
    static func words(of segment: TranscriptSegment, review: Review?) -> [ReviewedWord] {
        words(of: segment, items: review?.items.filter { $0.segmentID == segment.id } ?? [])
    }

    /// Mots relus d'un tour, avec les propositions de ce tour seulement (voir `itemsBySegment`). Le découpage est
    /// celui de la relecture (`Review.pieces(for:)`), appliqué à ces seules propositions.
    static func words(of segment: TranscriptSegment, items: [ReviewItem]) -> [ReviewedWord] {
        guard !items.isEmpty else {
            return segment.words.indices.map { raw(segment.words[$0], index: $0) }
        }
        let review = Review(modelID: "", modelName: "", createdAt: .distantPast, transcriptCreatedAt: .distantPast, items: items)
        var result: [ReviewedWord] = []
        for piece in review.pieces(for: segment) {
            switch piece {
            case .word(let index):
                result.append(raw(segment.words[index], index: index))
            case .item(let item):
                let range = item.wordRange
                guard item.isInEffect else {
                    result += range.map { raw(segment.words[$0], index: $0) }
                    continue
                }
                let texts = item.displayText.split(whereSeparator: \.isWhitespace).map(String.init)
                guard !texts.isEmpty else { continue }
                let originals = Array(segment.words[range])
                if texts.count == originals.count {
                    for (offset, text) in texts.enumerated() {
                        let word = originals[offset]
                        result.append(ReviewedWord(
                            text: text, kind: .word, start: word.start, end: max(word.start, word.end),
                            sourceIndices: [range.lowerBound + offset], reviewItemID: item.id
                        ))
                    }
                } else {
                    let start = originals[0].start
                    let end = max(start, originals[originals.count - 1].end)
                    let weights = texts.map { Double(max(1, $0.count)) }
                    let total = weights.reduce(0, +)
                    var cursor = start
                    for (offset, text) in texts.enumerated() {
                        let next = offset == texts.count - 1 ? end : cursor + (end - start) * weights[offset] / total
                        result.append(ReviewedWord(
                            text: text, kind: .word, start: cursor, end: next,
                            sourceIndices: Array(range), reviewItemID: item.id
                        ))
                        cursor = next
                    }
                }
            }
        }
        return result
    }

    private static func raw(_ word: TranscriptWord, index: Int) -> ReviewedWord {
        ReviewedWord(text: word.text, kind: word.kind, start: word.start, end: max(word.start, word.end), sourceIndices: [index])
    }

    // MARK: - Empreintes

    /// Empreinte du texte relu d'un tour (mots, sortes et indices d'origine) : change dès qu'une décision de
    /// relecture change ce texte, et revient à l'identique si on revient sur la décision.
    static func fingerprint(_ words: [ReviewedWord]) -> String {
        var hash = SHA256()
        for word in words {
            let indices = word.sourceIndices.map(String.init).joined(separator: ",")
            hash.update(data: Data("\(word.kind.rawValue)\u{1F}\(word.text)\u{1F}\(indices)\u{1E}".utf8))
        }
        return hex(hash.finalize())
    }

    /// Empreinte de tout le texte relu, à partir de celles des tours (dans l'ordre).
    static func combinedFingerprint(_ turns: [(segmentID: UUID, fingerprint: String)]) -> String {
        var hash = SHA256()
        for turn in turns {
            hash.update(data: Data("\(turn.segmentID.uuidString)\u{1F}\(turn.fingerprint)\u{1E}".utf8))
        }
        return hex(hash.finalize())
    }

    /// Empreinte actuelle du texte relu d'une transcription (relecture non applicable ignorée).
    static func fingerprint(of transcript: Transcript, review: Review?) -> String {
        let items = itemsBySegment(applicableReview(review, for: transcript))
        return combinedFingerprint(transcript.segments.map { ($0.id, fingerprint(words(of: $0, items: items[$0.id] ?? []))) })
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
