import Foundation

/// Met en forme une transcription relue : règles fixes, puis ponctuation et paragraphes par un LLM facultatif.
///
/// API :
/// - `FormattingEngine(client:options:)` puis `format(transcript:review:previous:progress:shouldContinue:)`. Sans
///   client, ou si le LLM échoue, le résultat est celui des règles fixes (tours `.rulesOnly`) et `llmIssue` dit
///   pourquoi : seule l'annulation lève une erreur (`CancellationError`, tâche annulée ou `shouldContinue` faux).
///   Avec `previous` (mise à jour), seuls les tours `.outdated` ou `.rulesOnly` sont renvoyés au LLM ; les tours
///   encore ponctués sont gardés. Un tour à mettre à jour que le LLM n'a pas pu refaire (pas de client, échec)
///   reprend sa mise en forme d'avant telle quelle (ancienne empreinte, `.punctuated`) : la réconciliation le
///   montre de nouveau « à mettre à jour », avec la ponctuation reportée, au lieu de la perdre.
/// - `FormattingEngine.rulesOnly(transcript:review:options:)` : règles fixes seules, sans appel (aperçu immédiat).
/// - `FormattedTranscript.reconciled(with:review:)` (`FormattingCache.swift`) : péremption après un changement de
///   décision de relecture.
///
/// Le texte nettoyé est envoyé par blocs d'environ `targetWordsPerBlock` mots (moins pour un modèle à petite
/// fenêtre de contexte : `LLMModel.maxWordsPerRequest`), sans couper un tour (un très long tour est coupé à une
/// fin de phrase). Chaque réponse passe par `FormattingAligner` : aucun mot perdu, aucun mot inventé. Une réponse
/// qui retrouve trop peu de mots est réessayée ; un tour dont trop de mots manquent garde les règles fixes ; une
/// réponse dont toute la fin manque, ou coupée par le plafond de jetons, fait redécouper le bloc en deux. Une clé
/// refusée ou un crédit épuisé, Apple Intelligence indisponible, ou deux blocs de suite en échec, arrêtent les
/// appels : la suite garde les règles fixes.
nonisolated struct FormattingEngine: Sendable {
    let client: (any LLMClient)?
    var options: FormattingOptions
    var targetWordsPerBlock = 1000
    /// Attente avant de réessayer un bloc (zéro dans les tests).
    var retryDelay: Duration = .seconds(2)
    /// Plafond de la réponse par bloc, réflexion comprise (accepté par tous les fournisseurs du catalogue).
    var maxOutputTokens = 16_000
    /// Un bloc coupé (réponse tronquée) de moins de deux fois ce nombre de mots n'est plus redécoupé.
    var minimumWordsPerSplit = 60
    /// Part minimale des mots envoyés retrouvés dans la réponse ; en dessous, la réponse est jugée illisible.
    var minimumMatchRatio = 0.6
    /// Part minimale des mots d'un tour retrouvés dans la réponse ; en dessous, le tour garde les règles fixes.
    var minimumTurnMatchRatio = 0.85

    init(client: (any LLMClient)?, options: FormattingOptions = FormattingOptions()) {
        self.client = client
        self.options = options
    }

    // MARK: - Mise en forme

    /// Met en forme la transcription. `review` est ignorée si elle porte sur une autre version.
    /// `previous` : mise en forme précédente (mêmes options) dont les tours encore ponctués sont gardés tels quels,
    /// et dont les tours ponctués à mettre à jour sont repris si le LLM ne peut pas les refaire.
    /// `progress` reçoit la part du texte déjà traitée (0…1). `shouldContinue` est consulté avant chaque bloc :
    /// faux (enregistrement supprimé, mise en forme remplacée) arrête tout, sans rien payer de plus.
    @concurrent
    func format(
        transcript: Transcript,
        review: Review?,
        previous: FormattedTranscript? = nil,
        createdAt: Date = .now,
        progress: @Sendable (Double) async -> Void = { _ in },
        shouldContinue: @Sendable () async -> Bool = { true }
    ) async throws -> FormattedTranscript {
        var result = Self.rulesOnly(transcript: transcript, review: review, options: options, createdAt: createdAt)
        var kept = Set<Int>()
        // Tours ponctués d'avant dont le texte relu a changé : remis tels quels si le LLM ne les refait pas.
        var fallback: [Int: FormattedTurn] = [:]
        if let previous, previous.options == options, let current = previous.reconciled(with: transcript, review: review) {
            let stored = Dictionary(previous.turns.map { ($0.segmentID, $0) }, uniquingKeysWith: { first, _ in first })
            for (index, turn) in current.turns.enumerated() {
                if turn.status == .punctuated {
                    result.turns[index] = turn
                    kept.insert(index)
                } else if let old = stored[turn.segmentID], old.status == .punctuated {
                    fallback[index] = old
                }
            }
        }

        guard let client else {
            let restored = Self.finishStatuses(&result, kept: kept, anySuccess: false, failed: [], fallback: fallback)
            if !kept.isEmpty || !restored.isEmpty { (result.modelID, result.modelName) = (previous?.modelID, previous?.modelName) }
            return result
        }

        var queue = Self.blocks(for: result.turns, targetWords: Self.wordsPerBlock(targetWordsPerBlock, model: client.model)) { !kept.contains($0) }
        let totalWords = max(1, queue.reduce(0) { $0 + Self.wordCount($1, turns: result.turns) })
        var doneWords = 0
        var failedTurns = Set<Int>()
        var anySuccess = false
        var stopped = false
        var consecutiveFailures = 0
        await progress(0)

        while !queue.isEmpty {
            try Task.checkCancellation()
            guard await shouldContinue() else { throw CancellationError() }
            let block = queue.removeFirst()
            let turnsOfBlock = Set(block.parts.map(\.turn))
            let input = Self.inputPieces(block, turns: result.turns)
            if stopped {
                failedTurns.formUnion(turnsOfBlock)
            } else if !input.isEmpty {
                // (Un bloc sans mot à aligner, fait de passages non transcrits, n'est pas envoyé.)
                do {
                    let aligned = try await align(block, input: input, turns: result.turns, languageCode: transcript.languageCode, client: client)
                    let incomplete = Self.apply(aligned, to: &result.turns, minimumTurnMatchRatio: minimumTurnMatchRatio)
                    if !incomplete.isEmpty {
                        failedTurns.formUnion(incomplete)
                        result.llmIssue = result.llmIssue ?? String(localized: "Le modèle a sauté une partie du texte : ces passages gardent les règles fixes.")
                    }
                    anySuccess = true
                    consecutiveFailures = 0
                } catch {
                    if Self.isCancellation(error) { throw CancellationError() }
                    if case .truncated? = error as? LLMError,
                       let halves = Self.split(block, turns: result.turns, minimumWords: minimumWordsPerSplit) {
                        queue.insert(contentsOf: [halves.0, halves.1], at: 0)
                        continue
                    }
                    result.llmIssue = result.llmIssue ?? error.localizedDescription
                    failedTurns.formUnion(turnsOfBlock)
                    consecutiveFailures += 1
                    if !Self.isWorthRetrying(error) || consecutiveFailures >= 2 { stopped = true }
                }
            }
            doneWords += Self.wordCount(block, turns: result.turns)
            await progress(min(1, Double(doneWords) / Double(totalWords)))
        }

        let restored = Self.finishStatuses(&result, kept: kept, anySuccess: anySuccess, failed: failedTurns, fallback: fallback)
        if anySuccess {
            result.modelID = client.model.id
            result.modelName = client.model.displayName
        } else if !kept.isEmpty || !restored.isEmpty {
            (result.modelID, result.modelName) = (previous?.modelID, previous?.modelName)
        }
        return result
    }

    /// Statut final de chaque tour : gardés de la mise en forme précédente, ponctués, repris d'avant (`fallback`,
    /// quand le LLM n'a pas pu les refaire), ou règles fixes. Un tour sans rien à ponctuer (non envoyé) suit le
    /// reste. Renvoie les tours repris d'avant ; l'empreinte de l'ensemble suit alors celles des tours.
    @discardableResult
    private static func finishStatuses(
        _ result: inout FormattedTranscript,
        kept: Set<Int>,
        anySuccess: Bool,
        failed: Set<Int>,
        fallback: [Int: FormattedTurn]
    ) -> Set<Int> {
        var restored = Set<Int>()
        var empty: [Int] = []
        for index in result.turns.indices where !kept.contains(index) {
            guard result.turns[index].tokens.contains(where: isCountedWord) else {
                empty.append(index)
                continue
            }
            if anySuccess && !failed.contains(index) {
                result.turns[index].status = .punctuated
            } else if let old = fallback[index] {
                result.turns[index] = old
                restored.insert(index)
            } else {
                result.turns[index].status = .rulesOnly
            }
        }
        let llmUsed = anySuccess || !kept.isEmpty || !restored.isEmpty
        for index in empty { result.turns[index].status = llmUsed ? .punctuated : .rulesOnly }
        if !restored.isEmpty {
            result.reviewFingerprint = ReviewedText.combinedFingerprint(result.turns.map { ($0.segmentID, $0.reviewFingerprint) })
        }
        return restored
    }

    /// Règles fixes seules, sans appel : chaque tour est `.rulesOnly`.
    static func rulesOnly(transcript: Transcript, review: Review?, options: FormattingOptions, createdAt: Date = .now) -> FormattedTranscript {
        var cache = FormattingCache()
        return cache.rulesOnly(transcript: transcript, review: review, options: options, createdAt: createdAt)
    }

    // MARK: - Blocs

    /// Une partie de tour envoyée au LLM : indices de ses jetons.
    struct BlockPart: Hashable, Sendable {
        /// Indice du tour dans `transcript.segments`.
        var turn: Int
        var tokens: Range<Int>
    }

    struct Block: Hashable, Sendable {
        var parts: [BlockPart]
    }

    /// Taille visée des blocs pour ce modèle : `target`, ou moins si le modèle limite la taille des demandes.
    static func wordsPerBlock(_ target: Int, model: LLMModel) -> Int {
        min(target, model.maxWordsPerRequest ?? target)
    }

    /// Mot visible qui compte pour la taille d'un bloc et s'aligne : un mot gardé, pas un son, une balise de son,
    /// un passage non transcrit ni de la ponctuation seule.
    static func isCountedWord(_ token: FormattedToken) -> Bool {
        token.isVisible && token.kind == .word && !FormattingText.key(token.text).isEmpty && !FormattingText.isBracketedTag(token.text)
    }

    static func wordCount(_ block: Block, turns: [FormattedTurn]) -> Int {
        block.parts.reduce(0) { total, part in
            total + turns[part.turn].tokens[part.tokens].count(where: isCountedWord)
        }
    }

    /// Blocs d'environ `targetWords` mots sans couper un tour ; un tour de plus d'une fois et demie `targetWords`
    /// est coupé à une fin de phrase. Seuls les tours `sending` sont envoyés, et pas ceux sans rien de visible.
    static func blocks(for turns: [FormattedTurn], targetWords: Int, sending: (Int) -> Bool = { _ in true }) -> [Block] {
        let target = max(1, targetWords)
        var blocks: [Block] = []
        var current: [BlockPart] = []
        var currentWords = 0
        for (turnIndex, turn) in turns.enumerated() where sending(turnIndex) {
            for range in pieces(of: turn.tokens, target: target) {
                let slice = turn.tokens[range]
                guard slice.contains(where: { $0.isVisible && ($0.kind != .word || !FormattingText.key($0.text).isEmpty) }) else { continue }
                let words = slice.count(where: isCountedWord)
                if currentWords > 0, currentWords + words > target {
                    blocks.append(Block(parts: current))
                    current = []
                    currentWords = 0
                }
                current.append(BlockPart(turn: turnIndex, tokens: range))
                currentWords += words
            }
        }
        if !current.isEmpty { blocks.append(Block(parts: current)) }
        return blocks
    }

    /// Découpe d'un long tour : après la première fin de phrase passé `target` mots, ou de force à une fois et demie.
    private static func pieces(of tokens: [FormattedToken], target: Int) -> [Range<Int>] {
        let limit = target + target / 2
        guard tokens.count(where: isCountedWord) > limit else { return [0..<tokens.count] }
        var ranges: [Range<Int>] = []
        var start = 0
        var words = 0
        for index in tokens.indices where isCountedWord(tokens[index]) {
            words += 1
            let endsSentence = FormattingText.endsSentence(tokens[index].text)
                || (index + 1 < tokens.count && FormattingText.isPunctuationOnly(tokens[index + 1].text)
                    && FormattingText.endsSentence(tokens[index + 1].text))
            if (words >= target && endsSentence) || words >= limit {
                // La ponctuation seule qui suit reste avec son mot.
                var end = index + 1
                while end < tokens.count, FormattingText.isPunctuationOnly(tokens[end].text), tokens[end].kind == .word { end += 1 }
                ranges.append(start..<end)
                start = end
                words = 0
            }
        }
        if start < tokens.count {
            ranges.append(start..<tokens.count)
        }
        return ranges
    }

    /// Coupe un bloc en deux au milieu de ses mots ; nil s'il est trop petit.
    static func split(_ block: Block, turns: [FormattedTurn], minimumWords: Int) -> (Block, Block)? {
        let total = wordCount(block, turns: turns)
        guard total >= 2 * max(1, minimumWords) else { return nil }
        var count = 0
        for (partIndex, part) in block.parts.enumerated() {
            for tokenIndex in part.tokens where isCountedWord(turns[part.turn].tokens[tokenIndex]) {
                count += 1
                guard count >= total / 2 else { continue }
                var first = Array(block.parts[..<partIndex])
                first.append(BlockPart(turn: part.turn, tokens: part.tokens.lowerBound..<(tokenIndex + 1)))
                var second: [BlockPart] = []
                if tokenIndex + 1 < part.tokens.upperBound {
                    second.append(BlockPart(turn: part.turn, tokens: (tokenIndex + 1)..<part.tokens.upperBound))
                }
                second += block.parts[(partIndex + 1)...]
                guard !second.isEmpty else { return nil }
                return (Block(parts: first), Block(parts: second))
            }
        }
        return nil
    }

    // MARK: - Appel au LLM et alignement

    /// Un bloc aligné : les morceaux envoyés et ce que le garde-fou en garde.
    struct AlignedBlock: Sendable {
        var input: [FormattingAligner.InputPiece]
        var result: FormattingAligner.Result
    }

    /// Envoie le bloc et aligne la réponse ; un échec (réseau, service, réponse illisible ou trop différente) est
    /// réessayé une fois. Une clé absente ou refusée, un crédit épuisé ou une réponse coupée (plafond de jetons,
    /// ou toute la fin du bloc absente) ne sont pas réessayés.
    private func align(
        _ block: Block,
        input: [FormattingAligner.InputPiece],
        turns: [FormattedTurn],
        languageCode: String?,
        client: any LLMClient
    ) async throws -> AlignedBlock {
        let request = LLMRequest(
            system: FormattingPrompt.system,
            prompt: FormattingPrompt.userMessage(turns: Self.promptTurns(block, turns: turns, languageCode: languageCode), languageCode: languageCode),
            maxOutputTokens: min(maxOutputTokens, client.model.maxOutputTokens ?? maxOutputTokens)
        )
        let turnNumbers = Set(block.parts.map { $0.turn + 1 })
        var attempt = 1
        while true {
            do {
                try Task.checkCancellation()
                let response = try await client.complete(request)
                try Task.checkCancellation()
                let result = FormattingAligner.align(input: input, output: FormattingAligner.parse(response.text, turnNumbers: turnNumbers))
                // Les répétitions réduites par le LLM (« non non non » → « Non. ») ne comptent pas comme des mots perdus.
                var forms = result.forms
                Self.redistributeRepetitions(&forms, input: input)
                guard Double(forms.count) >= minimumMatchRatio * Double(input.count) else {
                    throw LLMError.invalidResponse(String(localized: "texte trop différent de la transcription"))
                }
                // Toute la fin du bloc manque d'un seul tenant : réponse coupée, même sans le dire.
                let missingTail = input.count - 1 - (forms.keys.max() ?? -1)
                if missingTail >= 5, Double(missingTail) >= 0.1 * Double(input.count) {
                    throw LLMError.truncated
                }
                return AlignedBlock(input: input, result: result)
            } catch {
                if Self.isCancellation(error) { throw CancellationError() }
                guard attempt < 2, Self.isWorthRetrying(error), (error as? LLMError) != .truncated else { throw error }
                attempt += 1
                try await Task.sleep(for: waitBeforeRetry(after: error))
            }
        }
    }

    /// Texte de chaque partie du bloc tel qu'envoyé : mots gardés, « … » des hésitations, sons, « […] ».
    static func promptTurns(_ block: Block, turns: [FormattedTurn], languageCode: String? = nil) -> [FormattingPrompt.Turn] {
        block.parts.map { part in
            let paragraphs = FormattingRenderer.paragraphs(of: turns[part.turn].tokens[part.tokens], languageCode: languageCode) { _ in
                FormattingPrompt.untranscribedMark
            }
            return FormattingPrompt.Turn(number: part.turn + 1, text: paragraphs.joined(separator: " "))
        }
    }

    /// Morceaux à aligner, dans l'ordre du texte envoyé : mots gardés et sons (pas les passages non transcrits ni
    /// la ponctuation seule).
    static func inputPieces(_ block: Block, turns: [FormattedTurn]) -> [FormattingAligner.InputPiece] {
        var pieces: [FormattingAligner.InputPiece] = []
        for part in block.parts {
            let tokens = turns[part.turn].tokens
            let firstAlignable = tokens.firstIndex { $0.isVisible && $0.kind != .untranscribed && !FormattingText.keys($0.text).isEmpty }
            for tokenIndex in part.tokens {
                let token = tokens[tokenIndex]
                guard token.isVisible, token.kind != .untranscribed else { continue }
                let locked = token.kind != .word || FormattingText.isBracketedTag(token.text)
                var rank = 0
                for (subword, text) in token.text.split(whereSeparator: \.isWhitespace).enumerated() {
                    let key = FormattingText.key(text)
                    guard !key.isEmpty else { continue }
                    pieces.append(FormattingAligner.InputPiece(
                        key: key,
                        core: String(FormattingText.parts(of: text).core),
                        turn: part.turn,
                        token: tokenIndex,
                        piece: rank,
                        subword: subword,
                        acceptsForm: !locked,
                        startsTurn: tokenIndex == firstAlignable && rank == 0
                    ))
                    rank += 1
                }
            }
        }
        return pieces
    }

    private struct TokenPosition: Hashable {
        var turn: Int
        var token: Int
    }

    /// Applique la ponctuation, la casse et les coupures acceptées par le garde-fou. Renvoie les tours laissés aux
    /// règles fixes parce que trop de leurs mots manquent dans la réponse.
    static func apply(_ aligned: AlignedBlock, to turns: inout [FormattedTurn], minimumTurnMatchRatio: Double) -> Set<Int> {
        let input = aligned.input
        // 1. Répétitions réduites par le LLM, puis tours trop incomplets : rien n'y est appliqué.
        var forms = aligned.result.forms
        redistributeRepetitions(&forms, input: input)
        var total: [Int: Int] = [:]
        var matched: [Int: Int] = [:]
        for (index, piece) in input.enumerated() {
            total[piece.turn, default: 0] += 1
            if forms[index] != nil { matched[piece.turn, default: 0] += 1 }
        }
        let incomplete = Set(total.compactMap { turn, count -> Int? in
            let found = matched[turn] ?? 0
            let missing = count - found
            let complete = missing == 0 || Double(found) >= minimumTurnMatchRatio * Double(count) || (count >= 2 && missing <= 1)
            return complete ? nil : turn
        })
        forms = forms.filter { !incomplete.contains(input[$0.key].turn) }

        // 2. Forme de chaque jeton aligné.
        var formsByToken: [TokenPosition: [Int: FormattingAligner.OutputWord]] = [:]
        for (pieceIndex, output) in forms {
            let piece = input[pieceIndex]
            formsByToken[TokenPosition(turn: piece.turn, token: piece.token), default: [:]][piece.subword] = output
        }
        var formed = Set<TokenPosition>()
        for (position, subwordForms) in formsByToken {
            var token = turns[position.turn].tokens[position.token]
            if token.kind != .word || FormattingText.isBracketedTag(token.text) {
                // Son : jamais retouché, mais il garde le signe de fin que le LLM y a mis (« (rires) ! »).
                let last = subwordForms.keys.max().flatMap { subwordForms[$0] }
                let mark = FormattingText.sanitizedTrailing(last?.trailing ?? "", allowed: FormattingText.soundTrailing)
                guard !mark.isEmpty, FormattingText.lastMark(token.text).map(FormattingText.soundTrailing.contains) != true else { continue }
                token.text += mark
            } else {
                let subwords = token.text.split(whereSeparator: \.isWhitespace)
                token.text = subwords.enumerated().compactMap { index, subword -> String? in
                    if let output = subwordForms[index] { return FormattingAligner.form(of: subword, alignedWith: output) }
                    // La ponctuation seule d'un mot à espaces cède la place à celle du LLM.
                    return FormattingText.isPunctuationOnly(subword) ? nil : String(subword)
                }
                .joined(separator: " ")
            }
            turns[position.turn].tokens[position.token] = token
            formed.insert(position)
        }

        // 3. Ponctuation donnée comme un mot à part : remplacée par celle du LLM sur le mot voisin.
        let touchedTurns = Set(formed.map(\.turn))
        for turn in touchedTurns {
            removeDetachedPunctuation(in: &turns[turn].tokens, formed: Set(formed.filter { $0.turn == turn }.map(\.token)))
        }

        // 4. Coupures de paragraphe.
        for pieceIndex in aligned.result.paragraphStarts where !incomplete.contains(input[pieceIndex].turn) {
            let piece = input[pieceIndex]
            turns[piece.turn].tokens[piece.token].paragraphBreakBefore = true
        }

        // 5. Guillemets et parenthèses sans leur pendant.
        for turn in touchedTurns {
            balancePairs(in: &turns[turn].tokens, formed: Set(formed.filter { $0.turn == turn }.map(\.token)))
        }
        return incomplete
    }

    /// « non non non » rendu « Non. » par le LLM : la majuscule et la ponctuation de début vont sur la première
    /// occurrence, la ponctuation de fin sur la dernière, la virgule entre deux répétitions sur celles du milieu.
    static func redistributeRepetitions(_ forms: inout [Int: FormattingAligner.OutputWord], input: [FormattingAligner.InputPiece]) {
        var start = 0
        while start < input.count {
            var end = start + 1
            while end < input.count, input[end].key == input[start].key, input[end].turn == input[start].turn,
                  input[end].acceptsForm, input[start].acceptsForm { end += 1 }
            defer { start = end }
            let run = start..<end
            let outputs = run.compactMap { forms[$0] }
            guard run.count >= 2, !outputs.isEmpty, outputs.count < run.count else { continue }
            let first = outputs[0]
            let last = outputs[outputs.count - 1]
            let separator = outputs.count >= 2 && first.trailing.allSatisfy { $0 == "," || $0 == ";" } ? first.trailing : ""
            for index in run {
                var word = FormattingAligner.OutputWord(leading: "", core: input[index].core, trailing: separator, key: input[index].key)
                if index == run.lowerBound {
                    word.leading = first.leading
                    word.core = first.core
                    word.paragraphBreakBefore = first.paragraphBreakBefore
                }
                if index == run.upperBound - 1 { word.trailing = last.trailing }
                forms[index] = word
            }
        }
    }

    /// Marque `removed` (raison `.punctuation`) la ponctuation seule dont le mot voisin a reçu la forme du LLM :
    /// ouvrante (« « », « ( », « ¿ ») vers le mot suivant, sinon vers le précédent.
    private static func removeDetachedPunctuation(in tokens: inout [FormattedToken], formed: Set<Int>) {
        func isAttachable(_ index: Int) -> Bool {
            !tokens[index].removed && tokens[index].kind != .untranscribed && !FormattingText.isPunctuationOnly(tokens[index].text)
        }
        for index in tokens.indices {
            let token = tokens[index]
            guard !token.removed, token.kind == .word, FormattingText.isPunctuationOnly(token.text) else { continue }
            let opens = token.text.allSatisfy { FormattingText.opening.contains($0) || $0.isWhitespace }
            let anchor = opens
                ? ((index + 1)..<tokens.count).first { !tokens[$0].removed && !FormattingText.isPunctuationOnly(tokens[$0].text) }
                : (0..<index).last { !tokens[$0].removed && !FormattingText.isPunctuationOnly(tokens[$0].text) }
            guard let anchor, isAttachable(anchor), formed.contains(anchor) else { continue }
            tokens[index].removed = true
            tokens[index].removalReason = .punctuation
        }
    }

    /// Retire, sur les mots retouchés par le LLM, les guillemets « », “ ” et parenthèses sans leur pendant dans le
    /// tour, et le dernier guillemet droit s'ils sont en nombre impair.
    private static func balancePairs(in tokens: inout [FormattedToken], formed: Set<Int>) {
        struct Mark { var token: Int; var leading: Bool; var offset: Int }
        var toRemove: [Int: (leading: Set<Int>, trailing: Set<Int>)] = [:]
        func remove(_ mark: Mark) {
            var entry = toRemove[mark.token] ?? ([], [])
            if mark.leading { entry.leading.insert(mark.offset) } else { entry.trailing.insert(mark.offset) }
            toRemove[mark.token] = entry
        }
        let pairs: [(Character, Character)] = [("«", "»"), ("“", "”"), ("(", ")")]
        var stacks: [[Mark]] = Array(repeating: [], count: pairs.count)
        var straight: [Mark] = []
        for index in tokens.indices where formed.contains(index) && !tokens[index].removed && tokens[index].kind == .word {
            let (leading, _, trailing) = FormattingText.parts(of: tokens[index].text)
            for (isLeading, edge) in [(true, leading), (false, trailing)] {
                for (offset, character) in edge.enumerated() {
                    let mark = Mark(token: index, leading: isLeading, offset: offset)
                    if character == "\"" { straight.append(mark); continue }
                    for (pairIndex, pair) in pairs.enumerated() {
                        if character == pair.0 {
                            stacks[pairIndex].append(mark)
                        } else if character == pair.1 {
                            if stacks[pairIndex].popLast() == nil { remove(mark) }
                        }
                    }
                }
            }
        }
        stacks.joined().forEach(remove)
        if straight.count % 2 == 1, let last = straight.last { remove(last) }
        for (index, offsets) in toRemove {
            let (leading, core, trailing) = FormattingText.parts(of: tokens[index].text)
            let newLeading = leading.enumerated().filter { !offsets.leading.contains($0.offset) }.map(\.element)
            let newTrailing = trailing.enumerated().filter { !offsets.trailing.contains($0.offset) }.map(\.element)
            tokens[index].text = String(newLeading) + core + String(newTrailing)
        }
    }

    // MARK: - Erreurs

    static func isWorthRetrying(_ error: Error) -> Bool {
        switch error as? LLMError {
        case .missingAPIKey, .invalidAPIKey, .noCredit, .modelUnavailable: false
        default: true
        }
    }

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError || Task.isCancelled { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return (error as NSError).domain == NSURLErrorDomain && (error as NSError).code == NSURLErrorCancelled
    }

    private func waitBeforeRetry(after error: Error) -> Duration {
        guard retryDelay > .zero else { return .zero }
        if case .rateLimited(let retryAfter)? = error as? LLMError, let retryAfter, retryAfter.isFinite {
            return max(retryDelay, .seconds(min(retryAfter, 60)))
        }
        return retryDelay
    }
}
