import Foundation

/// Une transcription prête à être lue : texte relu (propositions en vigueur appliquées), découpé en passages.
nonisolated struct ReadableTranscript: Sendable {
    /// Un mot, une correction ou le repère d'un passage non transcrit (`isSpoken` faux), avec son moment dans l'audio.
    struct Piece: Sendable {
        var text: String
        var start: TimeInterval
        var isSpoken = true
    }

    /// Un tour de parole, ou un morceau d'un tour très long.
    struct Passage: Sendable {
        /// Numéro stable, à partir de 1 : il ne dépend que de la transcription brute, pas des décisions de relecture.
        var number: Int
        var segmentIndex: Int
        var speaker: String
        var pieces: [Piece]

        var start: TimeInterval { pieces.first?.start ?? 0 }
        var text: String { pieces.map(\.text).joined(separator: " ") }
    }

    /// Un tour plus long est coupé tous les 150 mots : un monologue d'une heure reste lisible page par page.
    static let wordsPerPassage = 150

    let recording: Recording
    let transcript: Transcript
    let review: Review?
    /// Pourquoi la relecture n'a pas été utilisée, s'il y en a une.
    let reviewNote: String?
    let passages: [Passage]

    init(recording: Recording, transcript: Transcript, review: Review?, reviewNote: String? = nil) {
        self.recording = recording
        self.transcript = transcript
        self.review = review
        self.reviewNote = reviewNote
        passages = Self.passages(recording: recording, transcript: transcript, review: review)
    }

    private static func passages(recording: Recording, transcript: Transcript, review: Review?) -> [Passage] {
        // Une relecture vide rend les mots bruts : un seul chemin pour les deux cas.
        let review = review ?? Review(modelID: "", modelName: "", transcriptCreatedAt: transcript.createdAt, items: [])
        var passages: [Passage] = []
        var firstNumber = 1
        for (segmentIndex, segment) in transcript.segments.enumerated() {
            let speaker = recording.speaker(segment.speakerID)?.displayName
                ?? Speaker(id: segment.speakerID, colorIndex: 0).displayName
            var groups: [Int: [Piece]] = [:]
            for piece in review.pieces(for: segment) {
                let index: Int
                let text: String
                var isSpoken = true
                switch piece {
                case .word(let wordIndex):
                    index = wordIndex
                    let word = segment.words[wordIndex]
                    isSpoken = !word.isUntranscribed
                    text = word.isUntranscribed
                        ? "[untranscribed passage \(clock(word.start))–\(clock(word.end))]"
                        : word.text
                case .item(let item):
                    index = item.wordRange.lowerBound
                    text = item.displayText
                }
                let line = singleLine(text)
                guard !line.isEmpty else { continue }
                groups[index / wordsPerPassage, default: []].append(Piece(text: line, start: segment.words[index].start, isSpoken: isSpoken))
            }
            for (group, pieces) in groups.sorted(by: { $0.key < $1.key }) {
                passages.append(Passage(
                    number: firstNumber + group, segmentIndex: segmentIndex, speaker: singleLine(speaker), pieces: pieces
                ))
            }
            firstNumber += (segment.words.count + wordsPerPassage - 1) / wordsPerPassage
        }
        return passages
    }

    /// 75 → "1:15", 3 675 → "1:01:15".
    static func clock(_ seconds: TimeInterval) -> String {
        // Un fichier abîmé ne doit pas arrêter le serveur.
        guard (0..<1e9).contains(seconds) else { return "0:00" }
        let total = Int(seconds)
        let (hours, minutes, rest) = (total / 3600, total / 60 % 60, total % 60)
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, rest)
            : String(format: "%d:%02d", minutes, rest)
    }

    /// Texte sur une seule ligne : un titre ou un mot ne peut pas imiter une autre ligne du résultat.
    static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
