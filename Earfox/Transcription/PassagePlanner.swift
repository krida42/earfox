import Accelerate
import Foundation

/// Plan de la transcription locale : la diarisation dit où l'on parle, Whisper transcrit ces passages.
///
/// Logique pure, sans modèle (testée dans `PassagePlannerTests`) :
/// 1. les tours de parole deviennent des **passages parlés** : tours qui se chevauchent ou se suivent de près,
///    fusionnés. S'y ajoutent les passages assez forts pour être de la voix (`EnergyEnvelope.loudSpans`) :
///    une voix faible ou une réponse très courte échappe parfois à la diarisation, Whisper doit quand même l'entendre ;
/// 2. les passages sont regroupés dans l'ordre en **fenêtres** Whisper d'au plus `maxWindowLength`, coupées
///    seulement entre deux passages ; un passage plus long est coupé sur un creux d'énergie ;
/// 3. la **langue** est détectée sur les fenêtres où la diarisation a trouvé le plus de parole (`languageWeights`) :
///    jamais sur un générique ou une intro musicale ;
/// 4. après Whisper : **garde-fou** contre les hallucinations (`removeHallucinations`), puis **vérification**
///    que chaque passage où la diarisation a trouvé quelqu'un a du texte (`retrySpans`, `verify`) ; un passage
///    ou un long trou sans mot est retranscrit seul, et ce qui reste vide reçoit un repère « non transcrit »
///    (`placeholders`) : rien ne disparaît en silence. Les passages trouvés par l'énergie seule ne sont pas
///    vérifiés (un rire, une porte, de la musique ne doivent pas devenir des « passages non transcrits ») et leurs
///    mots passent un filtre plus strict (`keepEnergyOnlyWords`).
nonisolated enum PassagePlanner {
    /// Deux tours séparés de moins que ça forment un seul passage.
    static let mergeGap: TimeInterval = 0.5
    /// Durée maximale de parole dans une fenêtre (Whisper lit 30 s ; on garde de la place pour les marges).
    static let maxWindowLength: TimeInterval = 28
    /// Marge d'audio gardée autour de la parole de chaque fenêtre.
    static let windowPadding: TimeInterval = 0.3
    /// Un passage plus court n'est pas vérifié : souvent un bruit, un souffle ou un « hm ».
    static let minCheckedDuration: TimeInterval = 0.8
    /// Dans un passage, un trou sans aucun mot à partir de cette durée est vérifié lui aussi.
    static let minHoleDuration: TimeInterval = 3
    /// Un mot à plus de cette distance de tout passage parlé est une hallucination.
    static let outsideTolerance: TimeInterval = 0.5
    /// Marge et durée minimale d'un extrait retranscrit seul (WhisperKit ne décode rien d'un extrait
    /// de moins d'une seconde : il ne commence jamais une lecture dans la dernière seconde).
    static let retryPadding: TimeInterval = 0.5
    static let minRetryLength: TimeInterval = 2
    /// Un mot retranscrit au même texte qu'un mot voisin déjà là, à moins de cette distance (entre leurs milieux),
    /// est ce même mot entendu une seconde fois, un peu décalé (« tests tests »).
    static let duplicateDistance: TimeInterval = 0.6
    /// Confiance moyenne minimale (probabilité Whisper par mot) d'un groupe de mots entendus seulement grâce à
    /// l'énergie, loin de toute parole de la diarisation (voir `keepEnergyOnlyWords`).
    static let minEnergyOnlyConfidence = 0.5
    /// Un groupe de mots entendus grâce à l'énergie qui commence ou finit à moins de cette distance d'une parole
    /// de la diarisation la prolonge (tour de parole coupé un peu tôt) : il est gardé même peu sûr, car il ne
    /// serait ni retranscrit ni signalé (voir `keepEnergyOnlyWords`).
    static let adjacentToSpeech: TimeInterval = 1.5

    /// Un intervalle de temps, en secondes depuis le début du fichier.
    struct Span: Hashable, Sendable {
        var start: TimeInterval
        var end: TimeInterval

        init(start: TimeInterval, end: TimeInterval) {
            self.start = start
            self.end = end
        }

        var duration: TimeInterval { end - start }
    }

    /// Un appel à Whisper : l'extrait d'audio lu (`start`…`end`, marges comprises) et les passages qu'il contient.
    struct Window: Hashable, Sendable {
        var start: TimeInterval
        var end: TimeInterval
        var regions: [Span]

        /// Durée des passages lus (parole de la diarisation et passages trouvés par l'énergie).
        var speechDuration: TimeInterval { regions.reduce(0) { $0 + $1.duration } }
    }

    struct Plan: Hashable, Sendable {
        /// Passages lus par Whisper : parole de la diarisation et passages assez forts pour être de la voix.
        /// Triés, disjoints, chacun d'au plus `maxWindowLength`. Un mot loin de tous ces passages est retiré.
        var regions: [Span]
        /// Passages où la diarisation a trouvé quelqu'un : chacun doit finir avec du texte ou un repère.
        /// Vide si la diarisation n'a trouvé personne (Whisper lit alors les seuls passages trouvés par l'énergie).
        var speech: [Span]
        var windows: [Window]
    }

    // MARK: - Passages et fenêtres

    /// Passages et fenêtres Whisper à partir des tours de la diarisation et de l'énergie de l'audio.
    /// Sans aucun tour de parole (un « oui » trop court pour la diarisation, une voix seule très faible), Whisper lit
    /// les passages trouvés par l'énergie, sans vérification ni repère. Le plan n'est vide que s'il n'y a ni parole
    /// ni passage assez fort : l'audio est silencieux.
    static func plan(
        turns: [TranscriptBuilder.SpeakerTurn],
        duration: TimeInterval,
        energy: EnergyEnvelope
    ) -> Plan {
        let speech = speechRegions(from: turns, duration: duration)
        let loud = energy.loudSpans().map { Span(start: $0.start, end: min($0.end, duration)) }
        let regions = merge(speech + loud).flatMap { split($0, maxLength: maxWindowLength, energy: energy) }
        return Plan(
            regions: regions,
            speech: speech.flatMap { split($0, maxLength: maxWindowLength, energy: energy) },
            windows: planWindows(regions: regions, duration: duration)
        )
    }

    /// Fusionne les tours qui se chevauchent (plusieurs voix) ou se suivent à moins de `mergeGap`.
    static func speechRegions(
        from turns: [TranscriptBuilder.SpeakerTurn],
        duration: TimeInterval,
        mergeGap: TimeInterval = mergeGap
    ) -> [Span] {
        merge(turns.map { Span(start: max(0, $0.start), end: min(duration, $0.end)) }, gap: mergeGap)
    }

    /// Fusionne les intervalles qui se chevauchent ou sont séparés de moins de `gap` ; ignore les vides.
    static func merge(_ spans: [Span], gap: TimeInterval = mergeGap) -> [Span] {
        var merged: [Span] = []
        for span in spans.filter({ $0.end > $0.start }).sorted(by: { $0.start < $1.start }) {
            if let last = merged.last, span.start <= last.end + gap {
                merged[merged.count - 1].end = max(last.end, span.end)
            } else {
                merged.append(span)
            }
        }
        return merged
    }

    /// Coupe un passage trop long pour une fenêtre, à l'endroit le plus calme de la seconde moitié
    /// de chaque morceau (jamais un morceau de moins de 2 s à la fin).
    static func split(_ region: Span, maxLength: TimeInterval, energy: EnergyEnvelope) -> [Span] {
        var pieces: [Span] = []
        var cursor = region.start
        while region.end - cursor > maxLength {
            let lower = cursor + maxLength / 2
            let upper = min(cursor + maxLength, region.end - 2)
            let cut = energy.quietestTime(in: lower...max(lower, upper))
            pieces.append(Span(start: cursor, end: cut))
            cursor = cut
        }
        pieces.append(Span(start: cursor, end: region.end))
        return pieces
    }

    /// Range les passages dans l'ordre, dans des fenêtres d'au plus `maxLength` de la première à la dernière
    /// parole. Une fenêtre ne coupe jamais un passage. Les marges s'arrêtent à mi-chemin du passage voisin :
    /// deux extraits ne se recouvrent jamais, donc aucun mot n'est transcrit deux fois.
    static func planWindows(
        regions: [Span],
        duration: TimeInterval,
        maxLength: TimeInterval = maxWindowLength,
        padding: TimeInterval = windowPadding
    ) -> [Window] {
        var groups: [[Span]] = []
        for region in regions.sorted(by: { $0.start < $1.start }) {
            if let first = groups.last?.first, region.end - first.start <= maxLength {
                groups[groups.count - 1].append(region)
            } else {
                groups.append([region])
            }
        }
        return groups.indices.map { index in
            let group = groups[index]
            let speechStart = group.first!.start
            let speechEnd = group.last!.end
            var start = max(0, speechStart - padding)
            if index > 0 { start = max(start, (groups[index - 1].last!.end + speechStart) / 2) }
            var end = min(duration, speechEnd + padding)
            if index < groups.count - 1 { end = min(end, (speechEnd + groups[index + 1].first!.start) / 2) }
            return Window(start: start, end: max(start, end), regions: group)
        }
    }

    // MARK: - Langue

    /// Poids de chaque fenêtre pour la langue : ses secondes de parole selon la diarisation (`speech`). Les passages
    /// trouvés par l'énergie seule (intro musicale, jingle, générique) ne comptent pas : une minute de musique ne
    /// doit pas imposer l'anglais à un podcast en français. Sans aucune parole de la diarisation, faute de mieux,
    /// les passages lus de la fenêtre.
    static func languageWeights(_ windows: [Window], speech: [Span]) -> [TimeInterval] {
        guard !speech.isEmpty else { return windows.map(\.speechDuration) }
        return windows.map { window in
            speech.reduce(0) { total, span in
                total + max(0, min(span.end, window.end) - max(span.start, window.start))
            }
        }
    }

    /// Fenêtres où détecter la langue : les `count` de plus fort poids (`languageWeights`), dans l'ordre du fichier.
    /// Une fenêtre sans parole n'est jamais choisie.
    static func languageProbeWindows(_ weights: [TimeInterval], count: Int = 3) -> [Int] {
        weights.indices
            .filter { weights[$0] > 0 }
            .sorted { (weights[$0], $1) > (weights[$1], $0) }
            .prefix(count)
            .sorted()
    }

    /// Log-probabilité de `language` dans une détection Whisper. Une langue absente des probabilités n'a aucune
    /// confiance, jamais une confiance de 1 (WhisperKit répond « en », sans probabilité, quand la langue entendue
    /// n'est pas prise en charge).
    static func logProbability(of language: String, in probabilities: [String: Float]) -> Float {
        probabilities[language] ?? -.infinity
    }

    /// Une détection de langue sur une fenêtre.
    struct LanguageVote: Hashable, Sendable {
        var language: String
        /// Log-probabilité de la langue détectée (-∞ si inconnue).
        var logProbability: Float
        /// Secondes de parole de la fenêtre (`languageWeights`).
        var weight: Double
    }

    /// Langue choisie pour tout le fichier : vote pondéré par la parole de chaque fenêtre et la confiance.
    static func chooseLanguage(_ votes: [LanguageVote]) -> String? {
        var scores: [String: Double] = [:]
        for vote in votes where !vote.language.isEmpty {
            let probability = Double(exp(vote.logProbability))
            let confidence = probability.isFinite ? min(max(probability, 0.01), 1) : 0.01
            scores[vote.language, default: 0] += max(vote.weight, 0.01) * confidence
        }
        return scores.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key
    }

    // MARK: - Mots d'un extrait

    /// Remet à l'heure du fichier les mots d'un extrait commençant à `offset`, bornés à `range`.
    static func shift(_ words: [TranscriptWord], by offset: TimeInterval, within range: Span) -> [TranscriptWord] {
        words.map { word in
            var word = word
            word.start = min(max(word.start + offset, range.start), range.end)
            word.end = min(max(word.end + offset, word.start), range.end)
            return word
        }
    }

    // MARK: - Garde-fou contre les hallucinations

    /// Retire ce que Whisper invente, en restant prudent (un vrai mot ne doit jamais disparaître) :
    /// - un mot entièrement hors des passages lus (`regions`, à plus de `tolerance`) : Whisper ne peut pas
    ///   l'avoir entendu ;
    /// - les génériques de sous-titres (jamais prononcés), partout, et jamais un mot qui les entoure ;
    /// - les formules de fin de vidéo formant tout un segment, seulement hors de la parole de la diarisation
    ///   (`speech`) : dans un passage où quelqu'un parle, « Merci d'avoir regardé » peut être une vraie phrase ;
    /// - les mots entendus seulement grâce à l'énergie, s'ils ne passent pas `keepEnergyOnlyWords`.
    /// - `segments` : les mots, groupés par segment Whisper.
    static func removeHallucinations(
        _ segments: [[TranscriptWord]],
        regions: [Span],
        speech: [Span],
        tolerance: TimeInterval = outsideTolerance
    ) -> [TranscriptWord] {
        let sortedRegions = regions.sorted { $0.start < $1.start }
        let sortedSpeech = speech.sorted { $0.start < $1.start }
        return segments.flatMap { segment in
            let cleaned = removeBoilerplate(segment, removeClosings: !isMostlyInSpeech(segment, speech: sortedSpeech))
            let heard = cleaned.filter { isNearSpeech($0, regions: sortedRegions, tolerance: tolerance) }
            return keepEnergyOnlyWords(heard, speech: sortedSpeech, tolerance: tolerance)
        }
    }

    /// Mots d'un segment entendus seulement grâce à l'énergie (à plus de `tolerance` de toute parole de la
    /// diarisation : la diarisation n'y a trouvé personne, ce peut être de la musique, un jingle, un bruit).
    /// Ils sont jugés par groupes de mots consécutifs, et un groupe n'est gardé que si :
    /// - ce n'est pas une formule de fin connue (`Boilerplate.closings`), ni de la ponctuation seule ;
    /// - Whisper en est assez sûr : confiance moyenne d'au moins `minEnergyOnlyConfidence` (une voix faible que
    ///   la diarisation a manquée est reconnue nettement ; un texte inventé sur de la musique l'est rarement).
    ///   Sur les enregistrements de test, les groupes trouvés ainsi (débuts et fins de répliques un peu hors des
    ///   tours) sont tous de vrais mots, à 0,63–1,00 avec Whisper Small et 0,93–1,00 avec Large v3 Turbo.
    /// Les mots proches de la parole de la diarisation sont toujours gardés, et un groupe qui la prolonge
    /// (à moins de `adjacentToSpeech`) n'a pas besoin d'être sûr : une fin de phrase après un tour coupé trop tôt
    /// ne doit pas disparaître sans trace.
    static func keepEnergyOnlyWords(
        _ segment: [TranscriptWord],
        speech: [Span],
        tolerance: TimeInterval = outsideTolerance
    ) -> [TranscriptWord] {
        var kept: [TranscriptWord] = []
        var group: [TranscriptWord] = []
        func judgeGroup() {
            defer { group = [] }
            guard let first = group.first, let last = group.last else { return }
            let tokens = group.flatMap { normalizedTokens($0.text) }
            guard !tokens.isEmpty, !closingTokens.contains(tokens) else { return }
            let confidence = group.reduce(0) { $0 + ($1.confidence ?? 0) } / Double(group.count)
            let extendsSpeech = isNearSpeech(first, regions: speech, tolerance: adjacentToSpeech)
                || isNearSpeech(last, regions: speech, tolerance: adjacentToSpeech)
            if confidence >= minEnergyOnlyConfidence || extendsSpeech {
                kept += group
            }
        }
        for word in segment {
            if word.kind == .untranscribed || isNearSpeech(word, regions: speech, tolerance: tolerance) {
                judgeGroup()
                kept.append(word)
            } else {
                group.append(word)
            }
        }
        judgeGroup()
        return kept
    }

    /// Vrai si au moins la moitié du segment (du premier au dernier mot) tombe dans la parole de la diarisation.
    /// `speech` est trié et disjoint.
    static func isMostlyInSpeech(_ segment: [TranscriptWord], speech: [Span]) -> Bool {
        let timed = segment.filter { $0.kind != .untranscribed }
        guard let first = timed.map(\.start).min(), let last = timed.map(wordEnd).max() else { return false }
        let inside = speech.reduce(0) { $0 + max(0, min($1.end, last) - max($1.start, first)) }
        return inside >= (last - first) / 2
    }

    /// Vrai si le mot touche un passage parlé, à `tolerance` près. `regions` est trié et disjoint.
    static func isNearSpeech(_ word: TranscriptWord, regions: [Span], tolerance: TimeInterval) -> Bool {
        // Premier passage qui ne finit pas avant le mot.
        var low = 0
        var high = regions.count
        while low < high {
            let mid = (low + high) / 2
            if regions[mid].end + tolerance < word.start { low = mid + 1 } else { high = mid }
        }
        guard low < regions.count else { return false }
        return regions[low].start - tolerance <= max(word.end, word.start)
    }

    /// Formules que Whisper hallucine (apprises sur les sous-titres de vidéos).
    /// Uniquement des phrases exactes, comparées sans casse, accents ni ponctuation.
    enum Boilerplate {
        /// Génériques de sous-titres : jamais prononcés, retirés partout, même au milieu d'un segment.
        static let credits: [String] = [
            "Sous-titrage Société Radio-Canada",
            "Sous-titrage ST' 501",
            "Sous-titres réalisés par la communauté d'Amara.org",
            "Sous-titres réalisés para la communauté d'Amara.org",
            "Sous-titres réalisés par les membres de la communauté d'Amara.org",
            "Subtitles by the Amara.org community",
        ]
        /// Formules de fin de vidéo : retirées seulement quand elles forment tout un segment, hors de la parole
        /// de la diarisation.
        static let closings: [String] = [
            "Merci d'avoir regardé",
            "Merci d'avoir regardé cette vidéo",
            "Thanks for watching",
            "Thank you for watching",
        ]
    }

    private static let creditTokens = Boilerplate.credits.map(normalizedTokens)
    private static let closingTokens = Set(Boilerplate.closings.map(normalizedTokens))

    /// Retire d'un segment Whisper les génériques de `Boilerplate`, et les formules de fin si `removeClosings`.
    static func removeBoilerplate(_ segment: [TranscriptWord], removeClosings: Bool) -> [TranscriptWord] {
        // Jetons normalisés de chaque mot, avec l'index du mot.
        var tokens: [(token: String, word: Int)] = []
        for (index, word) in segment.enumerated() where word.kind != .untranscribed {
            tokens += normalizedTokens(word.text).map { ($0, index) }
        }
        guard !tokens.isEmpty else { return segment }
        if removeClosings, closingTokens.contains(tokens.map(\.token)) { return [] }

        var removed = Set<Int>()
        for phrase in creditTokens where phrase.count <= tokens.count {
            var start = 0
            while start + phrase.count <= tokens.count {
                let end = start + phrase.count - 1
                let matches = zip(tokens[start...end], phrase).allSatisfy { $0.token == $1 }
                // Mots entiers seulement : la formule commence au premier jeton d'un mot et finit au dernier.
                let firstWord = tokens[start].word
                let lastWord = tokens[end].word
                let wholeWords = (start == 0 || tokens[start - 1].word != firstWord)
                    && (end == tokens.count - 1 || tokens[end + 1].word != lastWord)
                if matches, wholeWords {
                    removed.formUnion(firstWord...lastWord)
                    start = end + 1
                } else {
                    start += 1
                }
            }
        }
        guard !removed.isEmpty else { return segment }
        return segment.enumerated().filter { !removed.contains($0.offset) }.map(\.element)
    }

    /// « Sous-titres réalisés… d'Amara.org » → ["sous", "titres", "realises", …, "d", "amara", "org"].
    static func normalizedTokens(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }

    // MARK: - Vérification

    /// Ce qu'il faut retranscrire seul, parmi les passages parlés `regions` (ceux de la diarisation) :
    /// chaque passage d'au moins `minRegionDuration` sans aucun mot, chaque trou d'au moins `minHoleDuration`
    /// sans mot dans un passage, et tous les passages sans mot d'une fenêtre qui n'a rien donné
    /// (`emptyWindows`), même courts. Triés, sans doublon.
    static func retrySpans(
        regions: [Span],
        emptyWindows: [Window] = [],
        words: [TranscriptWord],
        minRegionDuration: TimeInterval = minCheckedDuration,
        minHoleDuration: TimeInterval = minHoleDuration
    ) -> [Span] {
        let words = words.filter { $0.kind != .untranscribed }.sorted { $0.start < $1.start }
        var spans: [Span] = []
        var firstCandidate = 0
        for region in regions.sorted(by: { $0.start < $1.start }) {
            while firstCandidate < words.count, wordEnd(words[firstCandidate]) <= region.start { firstCandidate += 1 }
            var inside: [TranscriptWord] = []
            var index = firstCandidate
            while index < words.count, words[index].start < region.end {
                if wordEnd(words[index]) > region.start { inside.append(words[index]) }
                index += 1
            }
            if inside.isEmpty {
                if region.duration >= minRegionDuration { spans.append(region) }
                continue
            }
            var cursor = region.start
            for word in inside {
                if word.start - cursor >= minHoleDuration { spans.append(Span(start: cursor, end: word.start)) }
                cursor = max(cursor, min(wordEnd(word), region.end))
            }
            if region.end - cursor >= minHoleDuration { spans.append(Span(start: cursor, end: region.end)) }
        }
        // Fenêtre vide : tous ses passages parlés, même courts, ont droit à une seconde chance.
        for window in emptyWindows {
            for region in regions where region.start < window.end && region.end > window.start && !spans.contains(region) {
                let hasWord = words.contains { $0.start < region.end && wordEnd($0) > region.start }
                if !hasWord { spans.append(region) }
            }
        }
        return spans.sorted { ($0.start, $0.end) < ($1.start, $1.end) }
    }

    /// Extrait lu pour retranscrire `span` seul : avec une marge, et assez long pour que Whisper le lise.
    static func retrySlice(
        for span: Span,
        duration: TimeInterval,
        padding: TimeInterval = retryPadding,
        minLength: TimeInterval = minRetryLength
    ) -> Span {
        var start = span.start - padding
        var end = span.end + padding
        if end - start < minLength {
            let middle = (span.start + span.end) / 2
            start = middle - minLength / 2
            end = middle + minLength / 2
        }
        if start < 0 { end -= start; start = 0 }
        if end > duration { start -= end - duration; end = duration }
        return Span(start: max(0, start), end: max(max(0, start), end))
    }

    /// Mots d'une retranscription gardés pour `span` : ceux dont le milieu tombe dans le passage
    /// (la marge de l'extrait peut contenir la fin du mot voisin) et qui ne doublent pas un mot déjà là :
    /// ni en recouvrant plus de la moitié d'un mot voisin, ni en répétant son texte à moins de
    /// `duplicateDistance` (le même mot réentendu, un peu décalé).
    static func wordsForSpan(_ candidates: [TranscriptWord], span: Span, existing: [TranscriptWord]) -> [TranscriptWord] {
        let tolerance = 0.15
        let neighbours = existing
            .filter { $0.kind != .untranscribed && $0.start < span.end + 1 && wordEnd($0) > span.start - 1 }
            .map { (word: $0, text: comparableText($0.text)) }
        return candidates.filter { word in
            let middle = wordMiddle(word)
            guard middle >= span.start - tolerance, middle <= span.end + tolerance else { return false }
            let length = max(wordEnd(word) - word.start, 0.01)
            let text = comparableText(word.text)
            return !neighbours.contains { other in
                let overlaps = min(wordEnd(word), wordEnd(other.word)) - max(word.start, other.word.start) > length / 2
                let repeats = !text.isEmpty && text == other.text
                    && abs(middle - wordMiddle(other.word)) <= duplicateDistance
                return overlaps || repeats
            }
        }
    }

    /// Ce qui reste à retranscrire de `span` après un essai qui y a trouvé `found` : le passage entier si l'essai
    /// n'a rien donné, sinon ses trous d'au moins `minHoleDuration` sans aucun mot de `words` (tous les mots
    /// connus, `found` compris). Un seul « Bon. » trouvé dans un passage de 20 s n'en couvre pas les 19 autres.
    static func remainingSpans(
        of span: Span,
        found: [TranscriptWord],
        words: [TranscriptWord],
        minHoleDuration: TimeInterval = minHoleDuration
    ) -> [Span] {
        guard !found.isEmpty else { return [span] }
        let inside = words.filter { $0.kind != .untranscribed && $0.start < span.end && wordEnd($0) > span.start }
        guard !inside.isEmpty else { return [span] }
        return retrySpans(regions: [span], words: inside, minRegionDuration: 0, minHoleDuration: minHoleDuration)
    }

    /// Vérification : chaque passage de `pending` (voir `retrySpans`) est retranscrit seul, essai après essai
    /// (`attempts` décodages), jusqu'à avoir du texte. Après chaque essai, ce qui reste d'un passage est recalculé
    /// (`remainingSpans`) et seul ce reste passe à l'essai suivant ; ce qui reste vide à la fin reçoit un repère
    /// « non transcrit ». Les mots retranscrits passent le même garde-fou que ceux des fenêtres.
    /// - `transcribe(attempt, slices)` : pour chaque extrait (`retrySlice`), les segments Whisper (mots à l'heure
    ///   du fichier), ou nil si l'extrait a échoué.
    /// - Renvoie tous les mots, ceux de départ compris, et les repères, triés.
    static func verify(
        pending: [Span],
        words: [TranscriptWord],
        attempts: Int,
        plan: Plan,
        duration: TimeInterval,
        transcribe: (_ attempt: Int, _ slices: [Span]) async throws -> [[[TranscriptWord]]?]
    ) async throws -> [TranscriptWord] {
        var words = words
        var pending = pending
        for attempt in 0..<max(attempts, 0) where !pending.isEmpty {
            try Task.checkCancellation()
            let outcomes = try await transcribe(attempt, pending.map { retrySlice(for: $0, duration: duration) })
            var remaining: [Span] = []
            for (index, span) in pending.enumerated() {
                let segments = index < outcomes.count ? outcomes[index] : nil
                let candidates = segments.map { removeHallucinations($0, regions: plan.regions, speech: plan.speech) } ?? []
                let found = wordsForSpan(candidates, span: span, existing: words)
                words += found
                remaining += remainingSpans(of: span, found: found, words: words)
            }
            pending = remaining
        }
        words += placeholders(for: pending)
        words.sort { ($0.start, $0.end) < ($1.start, $1.end) }
        return words
    }

    /// Repères « non transcrit » pour les passages restés sans mot (les plus courts sont ignorés).
    static func placeholders(for spans: [Span], minDuration: TimeInterval = minCheckedDuration) -> [TranscriptWord] {
        spans
            .filter { $0.duration >= minDuration }
            .map { TranscriptWord.untranscribed(start: $0.start, end: $0.end) }
    }

    /// Fin d'un mot, avec une durée minimale pour les mots de durée nulle.
    private static func wordEnd(_ word: TranscriptWord) -> TimeInterval {
        max(word.end, word.start + 0.01)
    }

    private static func wordMiddle(_ word: TranscriptWord) -> TimeInterval {
        (word.start + max(word.end, word.start)) / 2
    }

    /// Texte comparable de deux mots : « Tests, » et « tests » sont le même mot.
    private static func comparableText(_ text: String) -> String {
        normalizedTokens(text).joined(separator: " ")
    }
}

/// Énergie (RMS) de l'audio par tranches courtes, pour couper un long passage là où c'est le plus calme.
nonisolated struct EnergyEnvelope: Sendable {
    var frameDuration: TimeInterval
    var values: [Float]

    init(frameDuration: TimeInterval, values: [Float]) {
        self.frameDuration = frameDuration
        self.values = values
    }

    init(samples: [Float], sampleRate: Double, frameDuration: TimeInterval = 0.02) {
        self.frameDuration = frameDuration
        let frame = max(1, Int(sampleRate * frameDuration))
        let count = samples.count / frame
        var values = [Float](repeating: 0, count: count)
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            for index in 0..<count {
                vDSP_rmsqv(base + index * frame, 1, &values[index], vDSP_Length(frame))
            }
        }
        self.values = values
    }

    /// Passages assez forts pour être de la voix : à plus de 15 dB au-dessus du bruit de fond (10e centile
    /// des tranches non muettes) et à moins de 40 dB des plus forts (95e centile). Les creux de moins de
    /// `bridge` sont comblés, les passages de moins de `minDuration` (clics) ignorés.
    func loudSpans(minDuration: TimeInterval = 0.25, bridge: TimeInterval = 0.3) -> [PassagePlanner.Span] {
        let levels = values.map { 20 * log10(max(Double($0), 1e-7)) }
        let audible = levels.filter { $0 > -100 }.sorted()
        guard audible.count >= 10, frameDuration > 0 else { return [] }
        let noise = audible[Int(Double(audible.count - 1) * 0.1)]
        let loudest = audible[Int(Double(audible.count - 1) * 0.95)]
        let threshold = max(noise + 15, loudest - 40)
        var spans: [PassagePlanner.Span] = []
        var runStart: Int?
        for (index, level) in levels.enumerated() {
            if level > threshold {
                if runStart == nil { runStart = index }
            } else if let start = runStart {
                spans.append(.init(start: Double(start) * frameDuration, end: Double(index) * frameDuration))
                runStart = nil
            }
        }
        if let start = runStart {
            spans.append(.init(start: Double(start) * frameDuration, end: Double(levels.count) * frameDuration))
        }
        return PassagePlanner.merge(spans, gap: bridge).filter { $0.duration >= minDuration }
    }

    /// Instant le plus calme de `range`, en moyenne sur `smoothing` secondes (une pause, pas un creux isolé).
    /// À égalité, le plus tardif ; sans énergie connue, la fin de `range`.
    func quietestTime(in range: ClosedRange<TimeInterval>, smoothing: TimeInterval = 0.3) -> TimeInterval {
        guard !values.isEmpty, frameDuration > 0 else { return range.upperBound }
        let first = min(max(0, Int(range.lowerBound / frameDuration)), values.count - 1)
        let last = min(max(first, Int(range.upperBound / frameDuration)), values.count - 1)
        let half = max(0, Int(smoothing / frameDuration / 2))
        var best = range.upperBound
        var bestEnergy = Float.infinity
        for center in first...last {
            let lower = max(0, center - half)
            let upper = min(values.count - 1, center + half)
            var sum: Float = 0
            for index in lower...upper { sum += values[index] }
            let mean = sum / Float(upper - lower + 1)
            if mean <= bestEnergy {
                bestEnergy = mean
                best = (Double(center) + 0.5) * frameDuration
            }
        }
        return min(max(best, range.lowerBound), range.upperBound)
    }
}
