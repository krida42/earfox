import Foundation

/// Retranscription : la relecture visait les mots de l'ancienne version, elle est mise de côté (`review-<date>.json`).
/// Les décisions de l'utilisateur (acceptée, refusée, réécrite) sont reprises seulement là où c'est sûr :
/// - les mots qu'elles touchaient reviennent **à l'identique** (même texte, mot pour mot, ponctuation comprise) ;
/// - **au même moment** : début du premier mot et fin du dernier à `timeTolerance` près ;
/// - à **un seul** endroit de la nouvelle version (un passage répété tout près n'est jamais deviné) ;
/// - sans chevaucher une décision déjà reprise.
/// Les propositions en attente ne sont pas reprises : la prochaine relecture les refera sur la nouvelle version.
nonisolated enum ReviewDecisionCarryOver {
    /// Écart maximal, en secondes, entre l'ancien et le nouveau passage (début et fin).
    static let timeTolerance: TimeInterval = 1.0

    /// La relecture à écrire pour la nouvelle transcription : les décisions reprises, et tous les tours marqués non
    /// relus (« Relancer » les relit en gardant ces décisions ; la relecture automatique le fait toute seule). Nil si
    /// aucune décision n'est reprise.
    static func review(from review: Review, previous: Transcript, to transcript: Transcript) -> Review? {
        let items = carriedItems(from: review, previous: previous, to: transcript)
        guard !items.isEmpty else { return nil }
        return Review(
            modelID: review.modelID,
            modelName: review.modelName,
            createdAt: review.createdAt,
            transcriptCreatedAt: transcript.createdAt,
            context: review.context,
            items: items,
            unreviewedSegmentIDs: transcript.segments.map(\.id)
        )
    }

    /// Les décisions reprises, avec leur nouveau tour (`segmentID`) et leurs nouveaux mots (`wordRange`).
    static func carriedItems(from review: Review, previous: Transcript, to transcript: Transcript) -> [ReviewItem] {
        var oldSegments: [UUID: TranscriptSegment] = [:]
        for segment in previous.segments where oldSegments[segment.id] == nil { oldSegments[segment.id] = segment }
        var result: [ReviewItem] = []
        var taken: [UUID: [Range<Int>]] = [:]
        for item in review.items where item.decision != .pending {
            guard let old = oldSegments[item.segmentID],
                  !item.wordRange.isEmpty, item.wordRange.lowerBound >= 0, item.wordRange.upperBound <= old.words.count
            else { continue }
            let words = Array(old.words[item.wordRange])
            guard !words.contains(where: \.isUntranscribed) else { continue }
            let matches = locations(of: words, in: transcript)
            guard matches.count == 1, let match = matches.first,
                  !(taken[match.segmentID] ?? []).contains(where: { $0.overlaps(match.range) })
            else { continue }
            var carried = item
            carried.segmentID = match.segmentID
            carried.wordRange = match.range
            result.append(carried)
            taken[match.segmentID, default: []].append(match.range)
        }
        return result
    }

    /// Endroits de `transcript` où ces mots reviennent à l'identique et au même moment.
    static func locations(of words: [TranscriptWord], in transcript: Transcript) -> [(segmentID: UUID, range: Range<Int>)] {
        guard let first = words.first, let last = words.last else { return [] }
        let count = words.count
        var result: [(segmentID: UUID, range: Range<Int>)] = []
        for segment in transcript.segments where segment.words.count >= count {
            // Tour trop loin dans le temps : inutile de le parcourir.
            guard segment.end >= first.start - timeTolerance, segment.start <= last.end + timeTolerance else { continue }
            for lower in 0...(segment.words.count - count) {
                let candidate = segment.words[lower..<(lower + count)]
                guard abs(candidate[lower].start - first.start) <= timeTolerance,
                      abs(candidate[lower + count - 1].end - last.end) <= timeTolerance,
                      zip(candidate, words).allSatisfy({ $0.text == $1.text && $0.kind == $1.kind })
                else { continue }
                result.append((segment.id, lower..<(lower + count)))
            }
        }
        return result
    }
}
