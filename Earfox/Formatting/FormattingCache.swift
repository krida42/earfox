import Foundation

/// Mémoire des tours déjà calculés, pour ne refaire que ceux qu'une décision de relecture touche :
/// - texte relu et empreinte de chaque tour, repris tant que les propositions de ce tour ne changent pas ;
/// - jetons des règles fixes de chaque tour, repris par empreinte (revenir sur une décision ne recalcule rien) ;
/// - tours réconciliés avec une mise en forme enregistrée.
/// Valeur simple : le coordinateur en garde une par enregistrement ; sans elle, chaque appel part de zéro.
nonisolated struct FormattingCache: Sendable {
    struct Reviewed: Sendable {
        var items: [ReviewItem]
        var words: [ReviewedWord]
        var fingerprint: String
    }

    private struct Context: Equatable, Sendable {
        var transcriptCreatedAt: Date
        var languageCode: String?
        var options: FormattingOptions
    }

    private struct StoredIdentity: Equatable, Sendable {
        var createdAt: Date
        var reviewFingerprint: String
        var turnCount: Int
    }

    private struct ReconciledTurn: Sendable {
        var items: [ReviewItem]
        var turn: FormattedTurn
    }

    private var context: Context?
    private var reviewed: [UUID: Reviewed] = [:]
    private var rules: [String: [FormattedToken]] = [:]
    private var stored: StoredIdentity?
    private var storedIndex: [UUID: Int] = [:]
    private var reconciled: [UUID: ReconciledTurn] = [:]

    init() {}

    /// Vide la mémoire si la transcription, sa langue ou les options changent.
    mutating func prepare(transcript: Transcript, options: FormattingOptions) {
        let context = Context(transcriptCreatedAt: transcript.createdAt, languageCode: transcript.languageCode, options: options)
        guard context != self.context else { return }
        self = FormattingCache()
        self.context = context
    }

    /// Oublie les tours réconciliés (la mise en forme enregistrée a changé).
    mutating func forgetReconciled() {
        stored = nil
        storedIndex = [:]
        reconciled = [:]
    }

    /// Mots relus et empreinte d'un tour, repris si ses propositions n'ont pas changé.
    mutating func reviewed(_ segment: TranscriptSegment, items: [ReviewItem]) -> Reviewed {
        if let cached = reviewed[segment.id], cached.items == items { return cached }
        let words = ReviewedText.words(of: segment, items: items)
        let entry = Reviewed(items: items, words: words, fingerprint: ReviewedText.fingerprint(words))
        reviewed[segment.id] = entry
        return entry
    }

    /// Jetons des règles fixes d'un tour, repris par empreinte (propositions recopiées depuis les mots relus).
    mutating func rulesTokens(for segmentID: UUID, _ reviewed: Reviewed, languageCode: String?, options: FormattingOptions) -> [FormattedToken] {
        let key = segmentID.uuidString + "|" + reviewed.fingerprint
        if var tokens = rules[key] {
            Self.syncReviewItems(&tokens, with: reviewed.words)
            return tokens
        }
        let tokens = FormattingRules.apply(to: reviewed.words, languageCode: languageCode, options: options)
        rules[key] = tokens
        return tokens
    }

    /// Règles fixes seules pour toute la transcription (tours `.rulesOnly`).
    mutating func rulesOnly(transcript: Transcript, review: Review?, options: FormattingOptions, createdAt: Date) -> FormattedTranscript {
        prepare(transcript: transcript, options: options)
        let items = ReviewedText.itemsBySegment(ReviewedText.applicableReview(review, for: transcript))
        let turns = transcript.segments.map { segment in
            let reviewed = self.reviewed(segment, items: items[segment.id] ?? [])
            return FormattedTurn(
                segmentID: segment.id,
                status: .rulesOnly,
                reviewFingerprint: reviewed.fingerprint,
                tokens: rulesTokens(for: segment.id, reviewed, languageCode: transcript.languageCode, options: options)
            )
        }
        return FormattedTranscript(
            options: options,
            modelID: nil,
            modelName: nil,
            createdAt: createdAt,
            transcriptCreatedAt: transcript.createdAt,
            reviewFingerprint: ReviewedText.combinedFingerprint(turns.map { ($0.segmentID, $0.reviewFingerprint) }),
            turns: turns
        )
    }

    /// Tours de `formatted` confrontés aux propositions actuelles (`items`, rangées par tour). Un tour dont les
    /// propositions n'ont pas changé depuis l'appel précédent est repris tel quel.
    mutating func reconcile(_ formatted: FormattedTranscript, transcript: Transcript, items: [UUID: [ReviewItem]]) -> [FormattedTurn] {
        let identity = StoredIdentity(createdAt: formatted.createdAt, reviewFingerprint: formatted.reviewFingerprint, turnCount: formatted.turns.count)
        if identity != stored {
            forgetReconciled()
            stored = identity
            storedIndex = Dictionary(formatted.turns.enumerated().map { ($1.segmentID, $0) }, uniquingKeysWith: { first, _ in first })
        }
        return transcript.segments.map { segment in
            let segmentItems = items[segment.id] ?? []
            if let hit = reconciled[segment.id], hit.items == segmentItems { return hit.turn }
            let reviewed = self.reviewed(segment, items: segmentItems)
            var turn: FormattedTurn
            if let index = storedIndex[segment.id], formatted.turns[index].reviewFingerprint == reviewed.fingerprint {
                turn = formatted.turns[index]
                // Même texte relu, mais la relecture a pu être relancée : les propositions ont changé d'identifiant.
                Self.syncReviewItems(&turn.tokens, with: reviewed.words)
            } else {
                var tokens = rulesTokens(for: segment.id, reviewed, languageCode: transcript.languageCode, options: formatted.options)
                // Les mots que la décision n'a pas touchés gardent la ponctuation et la casse du LLM.
                if let index = storedIndex[segment.id], formatted.turns[index].status != .rulesOnly {
                    tokens = FormattingCarryOver.apply(from: formatted.turns[index].tokens, to: tokens)
                }
                turn = FormattedTurn(
                    segmentID: segment.id,
                    status: .outdated,
                    reviewFingerprint: reviewed.fingerprint,
                    tokens: tokens
                )
            }
            reconciled[segment.id] = ReconciledTurn(items: segmentItems, turn: turn)
            return turn
        }
    }

    /// Recopie `reviewItemID` des mots relus actuels sur les jetons (un jeton par mot, dans l'ordre).
    static func syncReviewItems(_ tokens: inout [FormattedToken], with words: [ReviewedWord]) {
        guard tokens.count == words.count else { return }
        for index in tokens.indices where tokens[index].reviewItemID != words[index].reviewItemID {
            tokens[index].reviewItemID = words[index].reviewItemID
        }
    }
}

// MARK: - Péremption

extension FormattedTranscript {
    /// La mise en forme confrontée à la relecture actuelle. Un tour dont le texte relu a changé depuis (décision de
    /// relecture prise ou annulée) retombe sur les règles fixes avec le statut `.outdated` (« à mettre à jour »), en
    /// gardant la ponctuation et la casse du LLM sur les mots que la décision n'a pas touchés (`FormattingCarryOver`) ;
    /// s'il revient au texte d'origine, il retrouve sa mise en forme. Les propositions des jetons sont celles de la
    /// relecture actuelle. Renvoie nil si la transcription brute n'est plus celle qui a été mise en forme.
    /// Le résultat est à afficher, pas à enregistrer.
    nonisolated func reconciled(with transcript: Transcript, review: Review?) -> FormattedTranscript? {
        var cache = FormattingCache()
        return reconciled(with: transcript, review: review, cache: &cache)
    }

    /// Même chose, avec une mémoire gardée d'un appel à l'autre : seuls les tours dont les propositions ont changé
    /// sont recalculés.
    nonisolated func reconciled(with transcript: Transcript, review: Review?, cache: inout FormattingCache) -> FormattedTranscript? {
        guard matches(transcript) else { return nil }
        cache.prepare(transcript: transcript, options: options)
        let items = ReviewedText.itemsBySegment(ReviewedText.applicableReview(review, for: transcript))
        var result = self
        result.turns = cache.reconcile(self, transcript: transcript, items: items)
        return result
    }

    /// Vrai s'il faut relancer : un tour est à mettre à jour, ou les options ont changé depuis (`current`).
    nonisolated func needsUpdate(currentOptions current: FormattingOptions) -> Bool {
        needsUpdate || options != current
    }
}
