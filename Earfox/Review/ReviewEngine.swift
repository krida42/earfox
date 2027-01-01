import Foundation

/// Relit une transcription avec un LLM et renvoie les propositions retrouvées dans les mots.
///
/// Les longs enregistrements sont découpés en blocs d'environ `targetWordsPerChunk` mots sans couper un tour,
/// chacun accompagné de quelques tours voisins pour le sens (« context only » : rien n'y est accepté). Un modèle
/// sur le Mac (`LLMModel.maxWordsPerRequest`) reçoit des blocs plus petits, et sa propre consigne
/// (`ReviewPrompt.Style`).
/// Les blocs sont relus l'un après l'autre. Un bloc en échec passagère est réessayé une fois ; une réponse
/// coupée fait redécouper le bloc en deux. Un bloc qui échoue malgré tout est noté « non relu », les autres
/// sont gardés.
nonisolated struct ReviewEngine: Sendable {
    /// Un bloc : les tours à relire et ceux montrés autour pour le sens.
    struct Chunk: Hashable, Sendable {
        /// Tours à relire (indices dans `transcript.segments`).
        var reviewRange: Range<Int>
        /// Tours envoyés : ceux à relire et le contexte autour.
        var contextRange: Range<Int>
    }

    /// Résultat d'une relecture, complète ou non.
    struct Outcome: Sendable {
        var items: [ReviewItem] = []
        /// Tours non relus (indices dans `transcript.segments`), dans l'ordre : blocs en échec.
        var unreviewed: [Int] = []
        /// Erreur du premier bloc en échec.
        var failure: (any Error)?
        /// Nombre de blocs relus.
        var reviewedChunks = 0

        var isComplete: Bool { unreviewed.isEmpty }
    }

    let client: any LLMClient
    /// Langue des raisons et des questions, en anglais.
    var interfaceLanguage = "French"
    var targetWordsPerChunk = 4000
    var contextTurnsBefore = 2
    var contextTurnsAfter = 1
    /// Attente avant de réessayer un bloc (zéro dans les tests).
    var retryDelay: Duration = .seconds(2)
    /// Plafond de la réponse par bloc, réflexion comprise. Celui du contrat : accepté par tous les fournisseurs
    /// du catalogue ; un modèle peut en avoir un plus bas (`LLMModel.maxOutputTokens`).
    var maxOutputTokens = 16_000
    /// Avec un modèle à réponse plafonnée, chaque réponse coupée coûte une longue attente. Après 3 de suite, le
    /// morceau est laissé non relu et on passe à la suite ; après 2 morceaux laissés de suite, la relecture s'arrête :
    /// le modèle réfléchit sans fin, ou sa fenêtre est trop petite.
    static let maxTruncationsPerPiece = 3
    static let maxAbandonedPieces = 2

    init(client: any LLMClient, interfaceLanguage: String = "French") {
        self.client = client
        self.interfaceLanguage = interfaceLanguage
    }

    /// Relit toute la transcription. `progress` reçoit la part des mots déjà traités (0…1).
    /// `shouldContinue` est consulté avant chaque bloc : faux (enregistrement supprimé…) arrête la relecture.
    /// Lève seulement `CancellationError` (tâche annulée ou `shouldContinue` faux) ; les échecs de blocs sont
    /// dans le résultat.
    func review(
        transcript: Transcript,
        speakers: [Speaker],
        context: String?,
        glossary: [GlossaryEntry],
        progress: @Sendable (Double) async -> Void = { _ in },
        shouldContinue: @Sendable () async -> Bool = { true }
    ) async throws -> Outcome {
        var queue = Self.chunks(
            for: transcript, targetWords: Self.wordsPerChunk(targetWordsPerChunk, model: client.model),
            contextBefore: contextTurnsBefore, contextAfter: contextTurnsAfter
        )
        let counts = Self.wordCounts(transcript)
        let totalWords = max(1, counts.reduce(0, +))
        // Consigne identique d'un bloc à l'autre (contexte et glossaire compris) : le fournisseur peut la garder
        // en cache.
        let style = ReviewPrompt.Style.for(client.model)
        let system = ReviewPrompt.system(
            interfaceLanguage: interfaceLanguage, audioLanguageCode: transcript.languageCode,
            context: context, glossary: glossary, style: style
        )
        var outcome = Outcome()
        var taken: [Int: [Range<Int>]] = [:]
        var doneWords = 0
        await progress(0)

        var index = 0
        // Comptés de suite : un bloc relu remet tout à zéro.
        let hasCappedAnswers = client.model.maxOutputTokens != nil
        var truncations = 0
        var abandonedPieces = 0
        while index < queue.count {
            try Task.checkCancellation()
            guard await shouldContinue() else { throw CancellationError() }
            let chunk = queue[index]
            let request = LLMRequest(
                system: system,
                prompt: ReviewPrompt.userMessage(turns: Self.turns(for: chunk, transcript: transcript, speakers: speakers), style: style),
                maxOutputTokens: min(maxOutputTokens, client.model.maxOutputTokens ?? maxOutputTokens),
                jsonSchema: ReviewPrompt.jsonSchema(for: style),
                schemaName: ReviewPrompt.schemaName
            )
            do {
                let proposals = try await proposals(for: request)
                outcome.items += Self.items(from: proposals, in: transcript, reviewable: chunk.reviewRange, taken: &taken)
                outcome.reviewedChunks += 1
                (truncations, abandonedPieces) = (0, 0)
            } catch LLMError.truncated where chunk.reviewRange.count > 1
                && !(hasCappedAnswers && truncations + 1 >= Self.maxTruncationsPerPiece) {
                truncations += 1
                // Réponse coupée : deux blocs plus petits plutôt que la même demande.
                queue.replaceSubrange(index...index, with: Self.split(
                    chunk, counts: counts, contextBefore: contextTurnsBefore, contextAfter: contextTurnsAfter
                ))
                continue
            } catch {
                if TranscriptionCoordinator.isCancellation(error) { throw CancellationError() }
                if outcome.failure == nil { outcome.failure = error }
                outcome.unreviewed += Array(chunk.reviewRange)
                if error as? LLMError == .truncated { (truncations, abandonedPieces) = (0, abandonedPieces + 1) }
                let givesUp = hasCappedAnswers && abandonedPieces >= Self.maxAbandonedPieces
                if givesUp {
                    outcome.failure = LLMError.modelUnavailable(String(localized: "Le modèle local n'arrive pas au bout de ses réponses. Essaie un autre modèle, ou agrandis sa fenêtre de contexte."))
                }
                if givesUp || Self.stopsReview(error) {
                    // Clé, crédit, service, réseau ou réponses toujours coupées : la suite échouerait de la même façon.
                    for rest in queue[(index + 1)...] { outcome.unreviewed += Array(rest.reviewRange) }
                    await progress(1)
                    return outcome
                }
            }
            doneWords += chunk.reviewRange.reduce(0) { $0 + counts[$1] }
            await progress(min(1, Double(doneWords) / Double(totalWords)))
            index += 1
        }
        return outcome
    }

    // MARK: - Appel au LLM

    /// Propositions d'un bloc. Un échec passager du service, ou une réponse illisible pour nous, est réessayé
    /// une fois. Pas de réessai pour une clé absente ou refusée, un crédit épuisé, un refus, une erreur 4xx,
    /// une réponse coupée (le bloc est redécoupé) ou une réponse que le client a déjà jugée illisible.
    private func proposals(for request: LLMRequest) async throws -> [ReviewProposal] {
        var retried = false
        while true {
            let text: String
            do {
                try Task.checkCancellation()
                text = try await client.complete(request).text
                try Task.checkCancellation()
            } catch {
                if TranscriptionCoordinator.isCancellation(error) { throw CancellationError() }
                guard !retried, Self.isWorthRetrying(error) else { throw error }
                retried = true
                try await Task.sleep(for: waitBeforeRetry(after: error))
                continue
            }
            do {
                return try ReviewResponseParser.parse(text)
            } catch {
                // Reçue entière mais illisible pour nous : le client ne l'a pas réessayée.
                guard !retried else { throw error }
                retried = true
                try await Task.sleep(for: retryDelay)
            }
        }
    }

    /// Échecs passagers du service, qui valent un second essai.
    static func isWorthRetrying(_ error: Error) -> Bool {
        guard let error = error as? LLMError else { return true }
        switch error {
        case .unavailable, .rateLimited: return true
        case .http(let status, _): return status >= 500
        // `.network` : le client a déjà réessayé ce qui pouvait l'être (un délai dépassé ne se réessaie pas).
        default: return false
        }
    }

    /// Vrai si l'échec d'un bloc condamne aussi les suivants (clé, crédit, service, réseau). Un refus, une
    /// réponse illisible ou coupée ne concernent que ce bloc : la relecture continue.
    static func stopsReview(_ error: Error) -> Bool {
        switch error as? LLMError {
        case .refused, .truncated, .invalidResponse: false
        default: true
        }
    }

    private func waitBeforeRetry(after error: Error) -> Duration {
        guard retryDelay > .zero else { return .zero }
        if case .rateLimited(let retryAfter)? = error as? LLMError, let retryAfter, retryAfter.isFinite {
            return max(retryDelay, .seconds(min(retryAfter, 60)))
        }
        return retryDelay
    }

    // MARK: - Découpe

    /// Taille visée des blocs pour ce modèle : `target`, ou moins si le modèle limite la taille des demandes.
    static func wordsPerChunk(_ target: Int, model: LLMModel) -> Int {
        min(target, model.maxWordsPerRequest ?? target)
    }

    /// Mots de chaque tour, sans les passages non transcrits.
    static func wordCounts(_ transcript: Transcript) -> [Int] {
        transcript.segments.map { segment in segment.words.count { !$0.isUntranscribed } }
    }

    /// Blocs d'environ `targetWords` mots, sans couper un tour. Le nombre de blocs est fixé d'abord, puis les
    /// mots sont répartis à peu près également (4100 mots → deux blocs de ~2050, pas 4000 + 100).
    static func chunks(for transcript: Transcript, targetWords: Int, contextBefore: Int, contextAfter: Int) -> [Chunk] {
        let segments = transcript.segments
        guard !segments.isEmpty else { return [] }
        let counts = wordCounts(transcript)
        let total = counts.reduce(0, +)
        let chunkCount = max(1, Int((Double(total) / Double(max(1, targetWords))).rounded(.up)))
        let perChunk = max(1, Int((Double(total) / Double(chunkCount)).rounded(.up)))

        var ranges: [Range<Int>] = []
        var start = 0
        var words = 0
        for index in segments.indices {
            words += counts[index]
            if words >= perChunk {
                ranges.append(start..<(index + 1))
                start = index + 1
                words = 0
            }
        }
        if start < segments.count {
            // Des tours de fin sans aucun mot (passages non transcrits) ne valent pas un appel à eux seuls.
            if words == 0, let last = ranges.popLast() {
                ranges.append(last.lowerBound..<segments.count)
            } else {
                ranges.append(start..<segments.count)
            }
        }
        return ranges.map { chunk($0, count: segments.count, contextBefore: contextBefore, contextAfter: contextAfter) }
    }

    /// Coupe un bloc en deux moitiés à peu près égales en mots, sans couper un tour.
    static func split(_ chunk: Chunk, counts: [Int], contextBefore: Int, contextAfter: Int) -> [Chunk] {
        let range = chunk.reviewRange
        guard range.count > 1 else { return [chunk] }
        let total = range.reduce(0) { $0 + counts[$1] }
        var cumulative = 0
        var cut = range.lowerBound + 1
        for index in range.dropLast() {
            cumulative += counts[index]
            cut = index + 1
            if cumulative * 2 >= total { break }
        }
        return [range.lowerBound..<cut, cut..<range.upperBound].map {
            Self.chunk($0, count: counts.count, contextBefore: contextBefore, contextAfter: contextAfter)
        }
    }

    private static func chunk(_ range: Range<Int>, count: Int, contextBefore: Int, contextAfter: Int) -> Chunk {
        Chunk(
            reviewRange: range,
            contextRange: max(0, range.lowerBound - contextBefore)..<min(count, range.upperBound + contextAfter)
        )
    }

    /// Les tours d'un bloc tels que présentés au LLM.
    static func turns(for chunk: Chunk, transcript: Transcript, speakers: [Speaker]) -> [ReviewPrompt.Turn] {
        chunk.contextRange.map { index in
            let segment = transcript.segments[index]
            return ReviewPrompt.Turn(
                number: index + 1,
                speaker: speakerLabel(segment.speakerID, speakers: speakers),
                start: segment.start,
                text: turnText(segment),
                isContextOnly: !chunk.reviewRange.contains(index)
            )
        }
    }

    /// "Speaker 2 (Julie)", ou "Speaker 2" tant qu'il n'est pas nommé.
    static func speakerLabel(_ speakerID: String, speakers: [Speaker]) -> String {
        let speaker = speakers.first { $0.id == speakerID }
        let number = speaker?.number ?? Int(speakerID.dropFirst()) ?? 0
        if let speaker, speaker.isNamed { return "Speaker \(number) (\(speaker.displayName))" }
        return "Speaker \(number)"
    }

    /// Texte d'un tour ; chaque passage non transcrit devient « […] ».
    static func turnText(_ segment: TranscriptSegment) -> String {
        var pieces: [String] = []
        for word in segment.words {
            if word.isUntranscribed {
                if pieces.last != ReviewPrompt.untranscribedMark { pieces.append(ReviewPrompt.untranscribedMark) }
            } else if !word.text.isEmpty {
                pieces.append(word.text)
            }
        }
        return pieces.joined(separator: " ")
    }

    // MARK: - Propositions retrouvées

    /// Transforme les propositions du LLM en `ReviewItem` placés sur les mots. Sont écartées : celles qu'on ne
    /// retrouve pas (ou pas sans ambiguïté), celles hors des tours à relire, celles qui chevauchent une
    /// précédente, et celles dont le remplacement ne change rien. Une correction qui laisse un doute passe en
    /// suggestion (voir `isSafeAutomaticFix`). `taken` reçoit les plages retenues.
    static func items(
        from proposals: [ReviewProposal],
        in transcript: Transcript,
        reviewable: Range<Int>,
        taken: inout [Int: [Range<Int>]]
    ) -> [ReviewItem] {
        // Nombre d'éléments donnés par le LLM pour chaque citation de chaque tour.
        var quoteCounts: [String: Int] = [:]
        for proposal in proposals { quoteCounts[quoteKey(proposal), default: 0] += 1 }

        var items: [ReviewItem] = []
        for proposal in proposals {
            guard let match = QuoteMatcher.locate(
                quote: proposal.quote,
                turnIndex: proposal.segment - 1,
                in: transcript.segments,
                allowed: reviewable,
                taken: taken
            ) else { continue }

            var replacement = proposal.replacement.isEmpty
                ? ""
                : QuoteMatcher.restoringEdgePunctuation(of: match.original, to: proposal.replacement)
            if !replacement.isEmpty, QuoteMatcher.isSameText(replacement, match.original) {
                // Une question reste utile sans hypothèse ; une correction identique à l'original, non.
                guard proposal.level == .question else { continue }
                replacement = ""
            }

            var level = proposal.level
            if level == .correction,
               !isSafeAutomaticFix(match: match, replacement: replacement, proposalsForQuote: quoteCounts[quoteKey(proposal)] ?? 1) {
                level = .suggestion
            }

            var alternatives: [String] = []
            for candidate in proposal.alternatives {
                let text = QuoteMatcher.restoringEdgePunctuation(of: match.original, to: candidate)
                guard !text.isEmpty,
                      !QuoteMatcher.isSameText(text, match.original),
                      !QuoteMatcher.isSameText(text, replacement),
                      !alternatives.contains(where: { QuoteMatcher.isSameText($0, text) })
                else { continue }
                alternatives.append(text)
            }

            let question: String? = level == .question
                ? (proposal.question.isEmpty ? String(localized: "Qu'est-ce qui a été dit ici ?") : proposal.question)
                : nil
            items.append(ReviewItem(
                level: level,
                segmentID: transcript.segments[match.segmentIndex].id,
                wordRange: match.wordRange,
                original: match.original,
                replacement: replacement,
                alternatives: Array(alternatives.prefix(3)),
                reason: proposal.reason,
                question: question,
                glossaryTerm: proposal.glossaryTerm.isEmpty ? nil : proposal.glossaryTerm
            ))
            taken[match.segmentIndex, default: []].append(match.wordRange)
        }
        return items
    }

    private static func quoteKey(_ proposal: ReviewProposal) -> String {
        "\(proposal.segment)|\(QuoteMatcher.comparable(proposal.quote))"
    }

    // MARK: - Garde-fous des corrections appliquées d'office

    /// Ressemblance minimale (lettres) entre l'original et une correction appliquée d'office.
    static let minimumSimilarity = 0.4

    /// Une correction n'est appliquée d'office que si rien ne laisse de doute :
    /// - la citation a été trouvée telle quelle (accents près) dans le tour indiqué, et n'y apparaît pas plus
    ///   de fois que le LLM n'a donné d'éléments pour elle (sinon on ne sait pas laquelle il visait) ;
    /// - le remplacement n'a pas plus de 2 mots de plus que la citation et lui ressemble un peu (même son) ;
    /// - il ne change ni un nombre ni une date.
    /// Sinon, elle devient une suggestion.
    static func isSafeAutomaticFix(match: QuoteMatcher.Match, replacement: String, proposalsForQuote: Int) -> Bool {
        guard match.isCertain, match.occurrences <= max(1, proposalsForQuote), !replacement.isEmpty else { return false }
        let quoted = match.original.split(whereSeparator: \.isWhitespace).count
        let proposed = replacement.split(whereSeparator: \.isWhitespace).count
        guard proposed <= quoted + 2 else { return false }
        guard QuoteMatcher.similarity(match.original, replacement) >= minimumSimilarity else { return false }
        return !changesNumberOrDate(match.original, replacement)
    }

    /// Vrai si les nombres, jours, mois ou repères de date diffèrent entre les deux textes.
    static func changesNumberOrDate(_ original: String, _ replacement: String) -> Bool {
        numberAndDateWords(original) != numberAndDateWords(replacement)
    }

    /// Chiffres et mots de nombre ou de date d'un texte (casse et accents ignorés), triés.
    static func numberAndDateWords(_ text: String) -> [String] {
        text.split { $0.isWhitespace || "'’-".contains($0) }
            .map { QuoteMatcher.normalize($0, foldingAccents: true) }
            .filter { word in !word.isEmpty && (word.contains(where: \.isNumber) || numberAndDateVocabulary.contains(word)) }
            .sorted()
    }

    /// Nombres en lettres, ordinaux, jours, mois et repères de date, en français et en anglais (sans accents).
    /// « un », « une », « one » n'y sont pas : ce sont surtout des articles.
    static let numberAndDateVocabulary: Set<String> = Set("""
    deux trois quatre cinq six sept huit neuf dix onze douze treize quatorze quinze seize vingt vingts trente \
    quarante cinquante soixante septante octante nonante cent cents mille million millions milliard milliards \
    premier premiere deuxieme second seconde troisieme quatrieme cinquieme sixieme septieme huitieme neuvieme \
    dixieme moitie demi demie quart lundi mardi mercredi jeudi vendredi samedi dimanche janvier fevrier mars \
    avril mai juin juillet aout septembre octobre novembre decembre hier demain aujourd \
    two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen \
    eighteen nineteen twenty thirty forty fifty sixty seventy eighty ninety hundred thousand billion first \
    third fourth fifth half quarter monday tuesday wednesday thursday friday saturday sunday january february \
    march april may june july august september october november december yesterday tomorrow today tonight
    """.split(whereSeparator: \.isWhitespace).map(String.init))
}
