import Foundation

/// Construit des segments propres à partir de mots horodatés et d'étiquettes de speakers.
/// Utilisé par tous les moteurs pour produire le même format.
nonisolated enum TranscriptBuilder {
    /// Un tour de parole issu de la diarisation.
    struct SpeakerTurn: Hashable, Sendable {
        var speaker: String
        var start: TimeInterval
        var end: TimeInterval
    }

    /// Un mot accompagné de l'étiquette brute de son speaker (format du moteur : "speaker_0", "3"…).
    struct LabeledWord: Hashable, Sendable {
        var word: TranscriptWord
        var speaker: String?
    }

    /// Attribue à chaque mot le speaker dont le tour le recouvre le plus.
    /// Sans recouvrement, prend le tour le plus proche s'il est à moins de `maxGap` secondes,
    /// sinon le speaker du mot précédent.
    static func assignSpeakers(words: [TranscriptWord], turns: [SpeakerTurn], maxGap: TimeInterval = 1.0) -> [LabeledWord] {
        let turns = turns.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        guard !turns.isEmpty else { return words.map { LabeledWord(word: $0, speaker: nil) } }

        var result: [LabeledWord] = []
        result.reserveCapacity(words.count)
        var firstCandidate = 0
        var previousSpeaker: String?

        for word in words {
            let wordStart = word.start
            let wordEnd = max(word.end, word.start + 0.01)
            // Les tours qui finissent avant ce mot ne serviront plus (les mots sont dans l'ordre).
            while firstCandidate < turns.count - 1, turns[firstCandidate].end < wordStart - maxGap {
                firstCandidate += 1
            }

            var best: (speaker: String, overlap: Double)?
            var nearest: (speaker: String, distance: Double)?
            var index = firstCandidate
            while index < turns.count, turns[index].start <= wordEnd + maxGap {
                let turn = turns[index]
                let overlap = min(wordEnd, turn.end) - max(wordStart, turn.start)
                if overlap > 0, overlap > (best?.overlap ?? 0) {
                    best = (turn.speaker, overlap)
                }
                let distance = overlap > 0 ? 0 : min(abs(turn.start - wordEnd), abs(wordStart - turn.end))
                if distance < (nearest?.distance ?? .infinity) {
                    nearest = (turn.speaker, distance)
                }
                index += 1
            }

            let speaker: String?
            if let best {
                speaker = best.speaker
            } else if let nearest, nearest.distance <= maxGap {
                speaker = nearest.speaker
            } else if let previousSpeaker {
                speaker = previousSpeaker
            } else {
                // Mots avant le premier tour (intro non détectée par la diarisation) :
                // le tour le plus proche, sans limite, plutôt qu'un speaker fantôme.
                speaker = nearestTurn(toStart: wordStart, end: wordEnd, in: turns)?.speaker
            }
            previousSpeaker = speaker ?? previousSpeaker
            result.append(LabeledWord(word: word, speaker: speaker))
        }
        return result
    }

    /// Regroupe des mots étiquetés en segments.
    /// - Les étiquettes brutes sont renommées "S1", "S2"… par ordre de première prise de parole.
    /// - Un nouveau segment commence à chaque changement de speaker, après une pause de plus de `maxPause`,
    ///   ou quand un segment dépasse `maxDuration` et que le mot termine une phrase.
    static func makeSegments(
        from labeled: [LabeledWord],
        maxPause: TimeInterval = 2.5,
        maxDuration: TimeInterval = 75
    ) -> [TranscriptSegment] {
        var mapping: [String: String] = [:]
        func normalized(_ raw: String) -> String {
            if let existing = mapping[raw] { return existing }
            let id = "S\(mapping.count + 1)"
            mapping[raw] = id
            return id
        }

        // Un mot sans étiquette (bruit, rire, trou de la diarisation) garde le speaker précédent,
        // ou prend le suivant s'il est en tête : jamais de speaker inventé ni de coupure de segment.
        // Les mots vides sont retirés, sauf les repères de passages non transcrits (texte vide par nature).
        let kept = labeled.filter {
            $0.word.isUntranscribed || !$0.word.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        var resolved: [String?] = kept.map { label in
            guard let speaker = label.speaker, !speaker.isEmpty else { return nil }
            return speaker
        }
        var previous: String?
        for index in resolved.indices {
            if let speaker = resolved[index] { previous = speaker } else { resolved[index] = previous }
        }
        let firstKnown = resolved.first(where: { $0 != nil }) ?? nil
        let fallback = firstKnown ?? "default"

        var segments: [TranscriptSegment] = []
        var current: TranscriptSegment?

        for (item, rawSpeaker) in zip(kept, resolved) {
            var word = item.word
            word.text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let speakerID = normalized(rawSpeaker ?? fallback)

            if var segment = current {
                let pause = word.start - segment.end
                let tooLong = segment.end - segment.start > maxDuration && endsSentence(segment.words.last?.text)
                if segment.speakerID == speakerID, pause <= maxPause, !tooLong {
                    segment.words.append(word)
                    current = segment
                    continue
                }
                segments.append(segment)
            }
            current = TranscriptSegment(speakerID: speakerID, words: [word])
        }
        if let current { segments.append(current) }
        return segments
    }

    /// Speakers par défaut d'une transcription, sans nom, avec une couleur chacun.
    static func makeSpeakers(for transcript: Transcript) -> [Speaker] {
        transcript.speakerIDs.enumerated().map { index, id in
            Speaker(id: id, colorIndex: index)
        }
    }

    /// Reporte les noms donnés aux speakers d'une ancienne transcription sur ceux d'une nouvelle
    /// (retranscription). Un nom n'est repris que si les deux speakers parlent nettement aux mêmes moments :
    /// au moins la moitié du temps de parole de chacun se recouvre. Chaque ancien nom sert au plus une fois.
    static func carryOverNames(
        from previous: Transcript,
        previousSpeakers: [Speaker],
        to transcript: Transcript,
        speakers: [Speaker]
    ) -> [Speaker] {
        let named = Dictionary(uniqueKeysWithValues: previousSpeakers.filter(\.isNamed).map { ($0.id, $0) })
        guard !named.isEmpty else { return speakers }

        let oldSegments = previous.segments.filter { named[$0.speakerID] != nil }.sorted { $0.start < $1.start }
        let newSegments = transcript.segments.sorted { $0.start < $1.start }
        var oldDuration: [String: Double] = [:]
        for segment in oldSegments { oldDuration[segment.speakerID, default: 0] += segment.end - segment.start }
        var newDuration: [String: Double] = [:]
        for segment in newSegments { newDuration[segment.speakerID, default: 0] += segment.end - segment.start }

        // Recouvrement total entre chaque nouveau speaker et chaque ancien speaker nommé (balayage linéaire).
        var overlap: [String: [String: Double]] = [:]
        var firstOld = 0
        for segment in newSegments {
            while firstOld < oldSegments.count, oldSegments[firstOld].end <= segment.start { firstOld += 1 }
            var index = firstOld
            while index < oldSegments.count, oldSegments[index].start < segment.end {
                let old = oldSegments[index]
                let shared = min(segment.end, old.end) - max(segment.start, old.start)
                if shared > 0 { overlap[segment.speakerID, default: [:]][old.speakerID, default: 0] += shared }
                index += 1
            }
        }

        let pairs = overlap
            .flatMap { newID, row in row.map { (newID: newID, oldID: $0.key, shared: $0.value) } }
            // Ordre déterministe : plus grand recouvrement d'abord, puis identifiants (le dictionnaire n'a pas d'ordre).
            .sorted { ($0.shared, $1.newID, $1.oldID) > ($1.shared, $0.newID, $0.oldID) }
        var result = speakers
        var usedOld = Set<String>()
        var usedNew = Set<String>()
        for pair in pairs where !usedOld.contains(pair.oldID) && !usedNew.contains(pair.newID) {
            guard let newTotal = newDuration[pair.newID], newTotal > 0,
                  let oldTotal = oldDuration[pair.oldID], oldTotal > 0,
                  // Majorité stricte des deux côtés : une voix qui fusionne deux anciens speakers à parts égales n'hérite d'aucun nom.
                  pair.shared > 0.5 * newTotal, pair.shared > 0.5 * oldTotal,
                  let index = result.firstIndex(where: { $0.id == pair.newID }),
                  let name = named[pair.oldID]?.name
            else { continue }
            result[index].name = name
            usedOld.insert(pair.oldID)
            usedNew.insert(pair.newID)
        }
        return result
    }

    /// Tour le plus proche d'un intervalle, sans limite de distance.
    private static func nearestTurn(toStart start: TimeInterval, end: TimeInterval, in turns: [SpeakerTurn]) -> SpeakerTurn? {
        turns.min { lhs, rhs in
            distance(start, end, lhs) < distance(start, end, rhs)
        }
    }

    private static func distance(_ start: TimeInterval, _ end: TimeInterval, _ turn: SpeakerTurn) -> TimeInterval {
        if turn.end < start { return start - turn.end }
        if turn.start > end { return turn.start - end }
        return 0
    }

    private static func endsSentence(_ text: String?) -> Bool {
        guard let last = text?.last else { return false }
        return ".!?…".contains(last)
    }
}
