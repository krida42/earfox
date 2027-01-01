import Foundation

/// Fusion des deux pistes d'un appel, transcrites chacune à part (SPEC : « Transcription d'un appel »).
///
/// 1. L'écho résiduel est retiré du micro (`EchoFilter`).
/// 2. Les voix du micro deviennent "S1"…"Sk", celles de l'appel continuent la numérotation ("S(k+1)"…), chaque
///    piste par ordre de première prise de parole. Une voix ne passe jamais d'une piste à l'autre.
/// 3. Les segments sont rangés par horodatage. Un segment pendant lequel l'autre piste prend la parole est coupé
///    à cet endroit, comme le ferait la diarisation d'un seul fichier : « A… | B : oui | A (suite)… ».
nonisolated enum CallTranscriptMerger {
    struct Merged: Hashable, Sendable {
        var segments: [TranscriptSegment]
        /// Voix du micro, "S1"…"Sk" (vide si le micro n'a rien dit).
        var microphoneSpeakerIDs: [String]
        /// Voix de l'appel, "S(k+1)"…
        var systemSpeakerIDs: [String]
        /// Écho retiré du micro (nombre de mots et passages), nil si rien n'a été retiré. Noté dans
        /// `recording.json` (`Recording.echoRemoval`).
        var echoRemoval: EchoRemoval? = nil
    }

    static func merge(microphone: [TranscriptSegment], system: [TranscriptSegment]) -> Merged {
        let systemSegments = sortedNonEmpty(system)
        let filtered = EchoFilter.removingEcho(from: sortedNonEmpty(microphone), heardIn: systemSegments)
        let mic = renumbered(filtered.segments, firstNumber: 1)
        let call = renumbered(systemSegments, firstNumber: mic.ids.count + 1)
        return Merged(
            segments: interleaved(mic.segments, call.segments),
            microphoneSpeakerIDs: mic.ids,
            systemSpeakerIDs: call.ids,
            echoRemoval: filtered.removal
        )
    }

    /// Speakers d'un appel : ceux du micro puis ceux de l'appel, dans l'ordre des numéros, une couleur chacun.
    static func makeSpeakers(_ merged: Merged) -> [Speaker] {
        (merged.microphoneSpeakerIDs + merged.systemSpeakerIDs).enumerated().map { index, id in
            Speaker(id: id, colorIndex: index)
        }
    }

    /// SPEC « Toi » : en appel, si le micro n'a qu'une voix, elle reçoit le prénom de l'utilisateur.
    /// Jamais à la place d'un nom déjà là (repris d'une transcription précédente ou donné à la main),
    /// ni si un autre speaker porte déjà ce prénom.
    static func suggestingUserName(_ firstName: String?, microphoneSpeakerIDs: [String], in speakers: [Speaker]) -> [Speaker] {
        let name = firstName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !name.isEmpty, microphoneSpeakerIDs.count == 1,
              let index = speakers.firstIndex(where: { $0.id == microphoneSpeakerIDs[0] }),
              !speakers[index].isNamed,
              !speakers.contains(where: { $0.isNamed && $0.displayName.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame })
        else { return speakers }
        var result = speakers
        result[index].name = name
        return result
    }

    // MARK: - Étapes

    /// Segments non vides, du plus ancien au plus récent (ordre d'origine à égalité).
    static func sortedNonEmpty(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        segments.enumerated()
            .filter { !$0.element.words.isEmpty }
            .sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }
            .map(\.element)
    }

    /// Renomme les voix d'une piste "S<firstNumber>", "S<firstNumber + 1>"… par ordre de première prise de parole.
    static func renumbered(_ segments: [TranscriptSegment], firstNumber: Int) -> (segments: [TranscriptSegment], ids: [String]) {
        var mapping: [String: String] = [:]
        var ids: [String] = []
        let renamed = segments.map { segment -> TranscriptSegment in
            var segment = segment
            if let id = mapping[segment.speakerID] {
                segment.speakerID = id
            } else {
                let id = "S\(firstNumber + ids.count)"
                mapping[segment.speakerID] = id
                ids.append(id)
                segment.speakerID = id
            }
            return segment
        }
        return (renamed, ids)
    }

    /// Range les segments des deux pistes par horodatage. Chaque segment est coupé là où l'autre piste commence
    /// un segment pendant qu'il parle (au premier mot qui commence après), pour que la réponse s'intercale.
    /// À égalité, le micro passe d'abord.
    static func interleaved(_ microphone: [TranscriptSegment], _ system: [TranscriptSegment]) -> [TranscriptSegment] {
        let microphoneStarts = microphone.map(\.start)
        let systemStarts = system.map(\.start)
        let pieces = microphone.flatMap { split($0, at: systemStarts) }.map { (segment: $0, track: 0) }
            + system.flatMap { split($0, at: microphoneStarts) }.map { (segment: $0, track: 1) }
        return pieces.enumerated()
            .sorted { ($0.element.segment.start, $0.element.track, $0.offset) < ($1.element.segment.start, $1.element.track, $1.offset) }
            .map(\.element.segment)
    }

    /// Coupe un segment aux instants `cuts` qui tombent pendant qu'il parle, entre deux mots.
    static func split(_ segment: TranscriptSegment, at cuts: [TimeInterval]) -> [TranscriptSegment] {
        let words = segment.words
        guard words.count > 1 else { return [segment] }
        var indices = Set<Int>()
        for cut in cuts where cut > segment.start && cut < segment.end {
            if let index = words.firstIndex(where: { $0.start >= cut }), index > 0 {
                indices.insert(index)
            }
        }
        guard !indices.isEmpty else { return [segment] }
        var pieces: [TranscriptSegment] = []
        var lower = 0
        for index in indices.sorted() + [words.count] {
            let slice = Array(words[lower..<index])
            // Le premier morceau garde l'identifiant du segment d'origine.
            pieces.append(pieces.isEmpty
                ? TranscriptSegment(id: segment.id, speakerID: segment.speakerID, words: slice)
                : TranscriptSegment(speakerID: segment.speakerID, words: slice))
            lower = index
        }
        return pieces
    }
}

/// Écho : sur haut-parleurs, le micro capte la voix de l'appel (l'annulation d'écho de macOS est désactivée par défaut,
/// et même active elle en laisse passer).
/// Sa transcription répète alors, juste après, ce que dit la piste de l'appel. Ces mots sont retirés du micro.
/// Le retrait est réversible : les transcriptions de chaque piste, telles que sorties du moteur, sont gardées
/// (`LibraryStore.saveTrackTranscript`).
///
/// **Paires.** Un mot du micro répond à un mot de l'appel s'ils sont identiques une fois normalisés (casse, accents
/// et ponctuation ignorés) et si le mot du micro commence entre `maximumLead` avant et `maximumLag` après celui de
/// l'appel : un écho ne peut pas précéder le son qu'il répète.
///
/// **Passages candidats.**
/// - une suite d'au moins `minimumRun` mots consécutifs qui répondent à autant de mots consécutifs de l'appel ;
/// - un passage très semblable : au moins `minimumSimilarPairs` mots alignés dans l'ordre (une lettre d'écart
///   permise pour les mots de 4 lettres ou plus), et au moins `similarityThreshold` des mots du passage expliqués
///   par l'appel. Un mot non aligné au milieu n'est expliqué que s'il ressemble à ce que dit l'appel au même
///   endroit (« que on » pour « qu'on ») : une vraie intervention de l'utilisateur reste.
///
/// **Preuve.** Un passage candidat n'est retiré que si l'écho est avéré autour de lui : dans les
/// `evidenceWindow` secondes de part et d'autre, au moins `minimumEvidence` mots de l'appel sont répétés par le
/// micro, soit au moins `minimumCoverage` de ce que dit l'appel. Un écho touche tout ce qui sort des haut-parleurs ;
/// une phrase dite en même temps que l'autre (« merci, bonne journée, au revoir », finir sa phrase) reste isolée.
///
/// Toujours gardés : « oui », « d'accord » et toute reprise courte, une suite d'un seul mot répété
/// (« oui oui oui »), une répétition décalée, les sons (« (rires) ») et les passages non transcrits du micro.
nonisolated enum EchoFilter {
    /// Avance maximale du mot du micro sur celui de l'appel (imprécision des horodatages).
    static let maximumLead: TimeInterval = 0.1
    /// Retard maximal du mot du micro sur celui de l'appel (latence de sortie, haut-parleur Bluetooth…).
    static let maximumLag: TimeInterval = 0.4
    static let minimumRun = 3
    static let minimumSimilarPairs = 5
    static let similarityThreshold = 0.75
    /// Mots non alignés tolérés entre deux mots alignés d'un même passage.
    static let maximumGap = 2
    /// Silence du micro au-delà duquel deux mots alignés ne font plus partie du même passage.
    static let maximumPause: TimeInterval = 1.0
    /// Ressemblance minimale (0…1, lettres) d'un mot non aligné avec ce que dit l'appel au même endroit.
    static let gapSimilarity = 0.6
    /// Preuve de l'écho : fenêtre de part et d'autre d'un passage, mots de l'appel répétés, part de l'appel répétée.
    static let evidenceWindow: TimeInterval = 120
    static let minimumEvidence = 12
    static let minimumCoverage = 0.3

    static func removeEcho(from microphone: [TranscriptSegment], heardIn system: [TranscriptSegment]) -> [TranscriptSegment] {
        removingEcho(from: microphone, heardIn: system).segments
    }

    /// Comme `removeEcho`, et dit ce qui a été retiré : nombre de mots et passages (`removal`, nil si rien).
    /// Un passage regroupe des mots retirés qui se suivent parmi les mots comparables du micro.
    static func removingEcho(
        from microphone: [TranscriptSegment], heardIn system: [TranscriptSegment]
    ) -> (segments: [TranscriptSegment], removal: EchoRemoval?) {
        let mic = tokens(microphone).sorted { ($0.start, $0.end) < ($1.start, $1.end) }
        let call = tokens(system).sorted { ($0.start, $0.end) < ($1.start, $1.end) }
        guard mic.count >= minimumRun, call.count >= minimumRun else { return (microphone, nil) }

        let echo = echoIndices(mic: mic, call: call)
        guard !echo.isEmpty else { return (microphone, nil) }

        var removed = Set<WordPosition>()
        for index in echo { removed.insert(mic[index].position) }
        let segments = microphone.enumerated().compactMap { segmentIndex, segment -> TranscriptSegment? in
            var segment = segment
            segment.words = segment.words.enumerated()
                .filter { !removed.contains(WordPosition(segment: segmentIndex, word: $0.offset)) }
                .map(\.element)
            return segment.words.isEmpty ? nil : segment
        }
        return (segments, EchoRemoval(count: echo.count, ranges: passages(of: echo, in: mic)))
    }

    /// Plages des mots retirés : des mots qui se suivent dans `mic`, sans silence de plus de `maximumPause` entre
    /// eux, forment un passage.
    static func passages(of indices: Set<Int>, in mic: [Token]) -> [ClosedRange<TimeInterval>] {
        var result: [ClosedRange<TimeInterval>] = []
        var current: (first: Int, last: Int)?
        func close() {
            guard let run = current else { return }
            let start = mic[run.first].start
            let end = (run.first...run.last).map { mic[$0].end }.max() ?? start
            result.append(start...max(start, end))
        }
        for index in indices.sorted() {
            if let run = current, index == run.last + 1, mic[index].start - mic[run.last].end <= maximumPause {
                current = (run.first, index)
            } else {
                close()
                current = (index, index)
            }
        }
        close()
        return result
    }

    /// Mot ramené à ses lettres et chiffres, en minuscules, sans accents : « D'accord, » → « daccord ».
    static func normalized(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        return String(String.UnicodeScalarView(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }))
    }

    // MARK: - Détection

    struct WordPosition: Hashable {
        var segment: Int
        var word: Int
    }

    struct Token {
        var key: String
        var start: TimeInterval
        var end: TimeInterval
        var position: WordPosition
    }

    /// Passage du micro qui pourrait être de l'écho.
    struct Candidate {
        var micIndices: Set<Int>
        var callIndices: Set<Int>
        var start: TimeInterval
        var end: TimeInterval
    }

    /// Mots comparables (vrais mots, non vides une fois normalisés), dans l'ordre.
    static func tokens(_ segments: [TranscriptSegment]) -> [Token] {
        var result: [Token] = []
        for (segmentIndex, segment) in segments.enumerated() {
            for (wordIndex, word) in segment.words.enumerated() where word.kind == .word {
                let key = normalized(word.text)
                guard !key.isEmpty else { continue }
                result.append(Token(
                    key: key, start: word.start, end: max(word.end, word.start),
                    position: WordPosition(segment: segmentIndex, word: wordIndex)
                ))
            }
        }
        return result
    }

    /// Indices (dans `mic`) des mots qui sont de l'écho.
    static func echoIndices(mic: [Token], call: [Token]) -> Set<Int> {
        let candidates = candidatePassages(mic: mic, call: call)
        var echo = Set<Int>()
        for candidate in candidates {
            let low = candidate.start - evidenceWindow
            let high = candidate.end + evidenceWindow
            var repeated = Set<Int>()
            for other in candidates where other.end >= low && other.start <= high {
                repeated.formUnion(other.callIndices)
            }
            let spoken = call.count { $0.start >= low && $0.start <= high }
            guard repeated.count >= minimumEvidence, spoken > 0,
                  Double(repeated.count) / Double(spoken) >= minimumCoverage
            else { continue }
            echo.formUnion(candidate.micIndices)
        }
        return echo
    }

    /// Passages du micro qui répètent l'appel (suites exactes et passages très semblables), sans la preuve.
    static func candidatePassages(mic: [Token], call: [Token]) -> [Candidate] {
        let candidates = timeCandidates(mic: mic, call: call)
        var result: [Candidate] = []
        func add(_ micIndices: Set<Int>, _ callIndices: Set<Int>) {
            guard let first = micIndices.min(), let last = micIndices.max() else { return }
            result.append(Candidate(micIndices: micIndices, callIndices: callIndices, start: mic[first].start, end: mic[last].end))
        }

        // 1. Suites exactes : longueur de la suite qui finit sur (mot du micro, mot de l'appel). Une suite ne
        // franchit pas un silence du micro de plus de `maximumPause` (deux passages sans rapport).
        var previous: [Int: Int] = [:]
        var runs: [Int: (mic: ClosedRange<Int>, call: ClosedRange<Int>)] = [:]   // plus longue suite par fin d'appel
        for micIndex in mic.indices {
            var current: [Int: Int] = [:]
            if micIndex > 0, mic[micIndex].start - mic[micIndex - 1].end > maximumPause { previous = [:] }
            for callIndex in candidates[micIndex] where call[callIndex].key == mic[micIndex].key {
                let length = (previous[callIndex - 1] ?? 0) + 1
                current[callIndex] = length
                let micRun = (micIndex - length + 1)...micIndex
                if length >= minimumRun, Set(micRun.map { mic[$0].key }).count >= 2 {
                    // Une suite qui se prolonge remplace la précédente (même début).
                    runs[micRun.lowerBound * 1_000_003 + (callIndex - length + 1)] = (micRun, (callIndex - length + 1)...callIndex)
                }
            }
            previous = current
        }
        for run in runs.values { add(Set(run.mic), Set(run.call)) }

        // 2. Passages très semblables : plus longue suite de paires alignées dans l'ordre (mots proches),
        // découpée là où trop de mots non alignés séparent deux paires.
        var pairs: [(mic: Int, call: Int)] = []
        for micIndex in mic.indices {
            for callIndex in candidates[micIndex] where isClose(mic[micIndex].key, call[callIndex].key) {
                pairs.append((micIndex, callIndex))
            }
        }
        for cluster in clusters(of: longestChain(pairs), mic: mic) {
            guard cluster.count >= minimumSimilarPairs, Set(cluster.map { mic[$0.mic].key }).count >= 2 else { continue }
            var explained = Set(cluster.map(\.mic))
            // Mots non alignés entre deux paires : comptés comme écho seulement s'ils ressemblent à ce que dit
            // l'appel au même endroit (« que on » pour « qu'on ») ; une intervention de l'utilisateur reste.
            for (left, right) in zip(cluster, cluster.dropFirst()) where right.mic - left.mic > 1 {
                let micGap = mic[(left.mic + 1)..<right.mic].map(\.key).joined()
                let callGap = right.call - left.call > 1 ? call[(left.call + 1)..<right.call].map(\.key).joined() : ""
                if !callGap.isEmpty, similarity(micGap, callGap) >= gapSimilarity {
                    explained.formUnion((left.mic + 1)..<right.mic)
                }
            }
            let span = cluster[cluster.count - 1].mic - cluster[0].mic + 1
            guard Double(explained.count) / Double(span) >= similarityThreshold else { continue }
            add(explained, Set(cluster.map(\.call)))
        }
        return result
    }

    /// Pour chaque mot du micro, les mots de l'appel qu'il peut répéter : ceux qui commencent entre `maximumLag`
    /// avant et `maximumLead` après lui (fenêtre causale).
    static func timeCandidates(mic: [Token], call: [Token]) -> [[Int]] {
        mic.map { word in
            let earliest = word.start - maximumLag
            var low = 0
            var high = call.count
            while low < high {
                let middle = (low + high) / 2
                if call[middle].start < earliest { low = middle + 1 } else { high = middle }
            }
            var result: [Int] = []
            var index = low
            while index < call.count, call[index].start <= word.start + maximumLead {
                result.append(index)
                index += 1
            }
            return result
        }
    }

    /// Plus longue suite de paires strictement croissante des deux côtés (plus longue sous-suite croissante).
    static func longestChain(_ pairs: [(mic: Int, call: Int)]) -> [(mic: Int, call: Int)] {
        // Ordre : micro croissant, puis appel décroissant, pour ne jamais prendre deux paires du même mot du micro.
        let ordered = pairs.sorted { $0.mic != $1.mic ? $0.mic < $1.mic : $0.call > $1.call }
        var tails: [Int] = []          // indice dans `ordered` de la plus petite fin de chaque longueur
        var parent = [Int](repeating: -1, count: ordered.count)
        for (index, pair) in ordered.enumerated() {
            var low = 0
            var high = tails.count
            while low < high {
                let middle = (low + high) / 2
                if ordered[tails[middle]].call < pair.call { low = middle + 1 } else { high = middle }
            }
            parent[index] = low > 0 ? tails[low - 1] : -1
            if low == tails.count { tails.append(index) } else { tails[low] = index }
        }
        var chain: [(mic: Int, call: Int)] = []
        var cursor = tails.last ?? -1
        while cursor >= 0 {
            chain.append(ordered[cursor])
            cursor = parent[cursor]
        }
        return chain.reversed()
    }

    /// Coupe la suite de paires en passages : là où plus de `maximumGap` mots séparent deux paires, d'un côté ou
    /// de l'autre, ou plus de `maximumPause` secondes de silence au micro.
    static func clusters(of chain: [(mic: Int, call: Int)], mic: [Token]) -> [[(mic: Int, call: Int)]] {
        var result: [[(mic: Int, call: Int)]] = []
        var current: [(mic: Int, call: Int)] = []
        for pair in chain {
            if let last = current.last,
               pair.mic - last.mic - 1 > maximumGap || pair.call - last.call - 1 > maximumGap
                || mic[pair.mic].start - mic[last.mic].end > maximumPause {
                result.append(current)
                current = []
            }
            current.append(pair)
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    /// Mots identiques, ou à une lettre près pour les mots de 4 lettres ou plus (« pense » / « penses »).
    static func isClose(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        guard min(lhs.count, rhs.count) >= 4, abs(lhs.count - rhs.count) <= 1 else { return false }
        return editDistance(lhs, rhs) <= 1
    }

    /// Ressemblance de deux textes entre 0 et 1 (1 − distance d'édition / longueur du plus long).
    static func similarity(_ lhs: String, _ rhs: String) -> Double {
        let length = max(lhs.count, rhs.count)
        guard length > 0 else { return 1 }
        return 1 - Double(editDistance(lhs, rhs)) / Double(length)
    }

    /// Distance de Levenshtein (insertions, suppressions, substitutions).
    static func editDistance(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs)
        let b = Array(rhs)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}
