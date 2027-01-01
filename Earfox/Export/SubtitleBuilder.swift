import Foundation

/// Sous-titres SRT et WebVTT, à partir des horodatages des mots de la version exportée (jetons de la mise en forme
/// en version propre ; en version relue, la plage des mots remplacés par une proposition).
///
/// Règles :
/// - au plus 2 lignes de 42 caractères (nom du speaker compris en SRT) ; un mot plus long est coupé ;
/// - de 1 à 6 s par sous-titre ;
/// - une coupe à chaque tour de parole (donc à chaque changement de speaker), après un silence de plus de 2 s et
///   autour d'un passage non transcrit (sous-titre à part) ; quand un sous-titre est plein, la coupe se fait de
///   préférence en fin de phrase ou de paragraphe, sinon après une virgule ;
/// - dans l'ordre, sans chevauchement (deux voix qui se chevauchent dans un appel se suivent) : quand il faut
///   choisir, la durée minimale l'emporte et le sous-titre suivant est décalé d'autant.
nonisolated enum SubtitleBuilder {
    static let maxLineLength = 42
    static let maxLines = 2
    /// Millisecondes.
    static let minDuration = 1000
    static let maxDuration = 6000
    /// Un silence plus long coupe toujours le sous-titre.
    static let maxGap = 2000
    /// Longueur maximale du nom d'un speaker dans un sous-titre, « … » compris.
    static let maxNameLength = 30

    /// Un sous-titre. Temps en millisecondes.
    struct Cue: Hashable, Sendable {
        var start: Int
        var end: Int
        /// Lignes affichées (en SRT, la première commence par « Julie : » si les noms sont demandés).
        var lines: [String]
        /// Nom complet du speaker (pour `<v …>` en VTT).
        var speakerName: String
    }

    /// Un morceau insécable d'un sous-titre : un mot, un son, un passage non transcrit, ou une partie d'un mot trop long.
    struct Unit: Hashable, Sendable {
        let text: String
        /// Nombre de caractères de `text`, calculé une fois.
        let length: Int
        var start: Int
        var end: Int
        /// Collé au précédent, sans espace (partie d'un mot coupé).
        var glued: Bool
        /// Sous-titre à lui seul (passage non transcrit).
        var standalone: Bool
        var startsParagraph: Bool

        init(text: String, start: Int, end: Int, glued: Bool = false, standalone: Bool = false, startsParagraph: Bool = false) {
            self.text = text
            self.length = text.count
            self.start = start
            self.end = end
            self.glued = glued
            self.standalone = standalone
            self.startsParagraph = startsParagraph
        }
    }

    // MARK: - Fichiers

    static func srt(_ turns: [TranscriptExporter.Turn], speakerNames: Bool) -> String {
        let cues = cues(for: turns, prefixNames: speakerNames)
        guard !cues.isEmpty else { return "" }
        return cues.enumerated().map { index, cue in
            "\(index + 1)\n\(timestamp(cue.start, separator: ",")) --> \(timestamp(cue.end, separator: ","))\n"
                + cue.lines.joined(separator: "\n")
        }
        .joined(separator: "\n\n") + "\n"
    }

    static func vtt(_ turns: [TranscriptExporter.Turn], speakerNames: Bool) -> String {
        let cues = cues(for: turns, prefixNames: false)
        var blocks = ["WEBVTT"]
        for cue in cues {
            var lines = cue.lines.map(escapeVTT)
            if speakerNames, !lines.isEmpty {
                lines[0] = "<v \(escapeVTT(cue.speakerName))>" + lines[0]
            }
            blocks.append("\(timestamp(cue.start, separator: ".")) --> \(timestamp(cue.end, separator: "."))\n" + lines.joined(separator: "\n"))
        }
        return blocks.joined(separator: "\n\n") + "\n"
    }

    /// 3_723_045 → « 01:02:03,045 » (SRT) ou « 01:02:03.045 » (VTT).
    static func timestamp(_ milliseconds: Int, separator: String) -> String {
        let value = max(0, milliseconds)
        let hours = value / 3_600_000
        let minutes = value / 60_000 % 60
        let seconds = value / 1000 % 60
        return String(format: "%02d:%02d:%02d", hours, minutes, seconds) + separator + String(format: "%03d", value % 1000)
    }

    /// « & », « < » et « > » en entités : le texte ne peut ni ouvrir une balise ni écrire « --> ».
    static func escapeVTT(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    // MARK: - Découpe

    /// Sous-titres de tous les tours, dans l'ordre, sans chevauchement, de 1 à 6 s. `prefixNames` : « Julie : » au
    /// début de chaque sous-titre (SRT).
    static func cues(for turns: [TranscriptExporter.Turn], prefixNames: Bool) -> [Cue] {
        var cues: [Cue] = []
        for turn in turns {
            let prefix = prefixNames ? String(localized: "\(subtitleName(turn.speakerName)) :") : nil
            cues += self.cues(units: units(of: turn), prefix: prefix, speakerName: turn.speakerName)
        }
        return timed(cues)
    }

    /// Nom du speaker raccourci s'il le faut, pour tenir sur une ligne avec du texte (préfixe SRT).
    static func subtitleName(_ name: String) -> String {
        guard name.count > maxNameLength else { return name }
        return String(name.prefix(maxNameLength - 1)).trimmingCharacters(in: .whitespaces) + FormattingText.ellipsis
    }

    /// Morceaux d'un tour : un par mot visible, les mots trop longs coupés.
    static func units(of turn: TranscriptExporter.Turn) -> [Unit] {
        var units: [Unit] = []
        for word in turn.words {
            let start = milliseconds(word.start)
            let end = max(start, milliseconds(word.end))
            if word.kind == .untranscribed {
                units.append(Unit(text: String(localized: "[passage non transcrit]"), start: start, end: end, standalone: true, startsParagraph: word.startsParagraph))
            } else {
                var pieces = split(Unit(text: word.text, start: start, end: end))
                if word.startsParagraph, !pieces.isEmpty { pieces[0].startsParagraph = true }
                units += pieces
            }
        }
        return units
    }

    /// Coupe un morceau de plus de 42 caractères : d'abord aux espaces, puis de force. La durée est répartie au
    /// prorata de la longueur.
    static func split(_ unit: Unit) -> [Unit] {
        guard unit.length > maxLineLength else { return [unit] }
        var pieces: [(text: String, glued: Bool)] = []
        for part in unit.text.split(separator: " ", omittingEmptySubsequences: true) {
            var rest = Substring(part)
            var glued = false
            while rest.count > maxLineLength {
                pieces.append((String(rest.prefix(maxLineLength)), glued))
                rest = rest.dropFirst(maxLineLength)
                glued = true
            }
            pieces.append((String(rest), glued))
        }
        let total = max(1, pieces.reduce(0) { $0 + $1.text.count })
        var result: [Unit] = []
        var consumed = 0
        for piece in pieces {
            let start = unit.start + (unit.end - unit.start) * consumed / total
            consumed += piece.text.count
            let end = unit.start + (unit.end - unit.start) * consumed / total
            result.append(Unit(text: piece.text, start: start, end: end, glued: piece.glued, standalone: unit.standalone))
        }
        return result
    }

    /// Sous-titres d'un tour, avant le calage des temps : chaque sous-titre prend le plus de mots possible
    /// (2 lignes de 42 caractères, 6 s), puis recule jusqu'à une fin de phrase s'il y en a une.
    static func cues(units: [Unit], prefix: String?, speakerName: String) -> [Cue] {
        var cues: [Cue] = []
        let measure = Measure(units, prefixLength: prefix?.count ?? 0)
        var first = 0
        while first < units.count {
            var last = first
            if !units[first].standalone {
                while last + 1 < units.count,
                      !isNaturalBreak(after: last, in: units),
                      units[last + 1].end - units[first].start <= maxDuration,
                      lineBreak(first..<(last + 2), in: units, measure: measure) != nil {
                    last += 1
                }
                if last + 1 < units.count, !isNaturalBreak(after: last, in: units) {
                    last = preferredBreak(from: first, to: last, in: units)
                }
            }
            let range = first..<(last + 1)
            let lines = lineBreak(range, in: units, measure: measure).map { split in
                split == range.upperBound
                    ? [lineText(units[range], prefix: prefix)]
                    : [lineText(units[first..<split], prefix: prefix), lineText(units[split..<range.upperBound], prefix: nil)]
            } ?? [lineText(units[range], prefix: prefix)]
            cues.append(Cue(start: units[first].start, end: max(units[first].start, units[last].end), lines: lines, speakerName: speakerName))
            first = last + 1
        }
        return cues
    }

    /// Coupe obligatoire après `index` : passage non transcrit d'un côté ou de l'autre, ou long silence.
    private static func isNaturalBreak(after index: Int, in units: [Unit]) -> Bool {
        let next = units[index + 1]
        return units[index].standalone || next.standalone || next.start - units[index].end > maxGap
    }

    /// Meilleure coupe d'un sous-titre plein : dernière fin de phrase ou de paragraphe, sinon dernière virgule
    /// (si elle garde au moins la moitié des mots), sinon le plus loin possible.
    private static func preferredBreak(from first: Int, to last: Int, in units: [Unit]) -> Int {
        if let index = (first...last).last(where: { FormattingText.endsSentence(units[$0].text) || units[$0 + 1].startsParagraph }) {
            return index
        }
        if let index = (first...last).last(where: { endsWithSoftPunctuation(units[$0].text) }),
           (index - first + 1) * 2 >= last - first + 1 {
            return index
        }
        return last
    }

    private static func endsWithSoftPunctuation(_ text: String) -> Bool {
        FormattingText.lastMark(text).map(FormattingText.softPunctuation.contains) ?? false
    }

    // MARK: - Lignes

    /// Le texte de morceaux sur une ligne, précédé du nom s'il y en a un.
    static func lineText(_ units: ArraySlice<Unit>, prefix: String?) -> String {
        var line = prefix ?? ""
        for (offset, unit) in units.enumerated() {
            // Un morceau collé ne l'est qu'au morceau d'avant sur la même ligne, jamais au nom.
            if !line.isEmpty, offset == 0 || !unit.glued { line += " " }
            line += unit.text
        }
        return line
    }

    /// Longueurs cumulées des morceaux d'un tour, pour mesurer une ligne en temps constant.
    struct Measure: Sendable {
        /// Caractères du nom en tête de la première ligne (0 sans nom).
        let prefixLength: Int
        /// `characters[i]` : caractères des morceaux `0..<i` ; `separated[i]` : morceaux non collés parmi `0..<i`.
        private let characters: [Int]
        private let separated: [Int]

        init(_ units: [Unit], prefixLength: Int) {
            self.prefixLength = prefixLength
            var characters = [0]
            var separated = [0]
            for unit in units {
                characters.append(characters[characters.count - 1] + unit.length)
                separated.append(separated[separated.count - 1] + (unit.glued ? 0 : 1))
            }
            self.characters = characters
            self.separated = separated
        }

        /// Longueur d'une ligne faite des morceaux `range`, précédés du nom si `withPrefix`. Un morceau collé ne
        /// l'est qu'au précédent sur la même ligne : le premier de la ligne suit le nom après une espace.
        func lineLength(_ range: Range<Int>, withPrefix: Bool) -> Int {
            let base = withPrefix ? prefixLength : 0
            guard !range.isEmpty else { return base }
            let text = characters[range.upperBound] - characters[range.lowerBound]
            let spaces = separated[range.upperBound] - separated[range.lowerBound + 1] + (base > 0 ? 1 : 0)
            return base + text + spaces
        }
    }

    /// Où passer à la seconde ligne pour les morceaux `range` : `range.upperBound` si tout tient sur une ligne,
    /// sinon l'indice du premier morceau de la seconde ; nil s'ils ne tiennent pas sur 2 lignes. La coupe équilibre
    /// les deux lignes, de préférence après une ponctuation, jamais au milieu du nom ; la première ligne peut ne
    /// porter que le nom.
    static func lineBreak(_ range: Range<Int>, in units: [Unit], measure: Measure) -> Int? {
        let single = measure.lineLength(range, withPrefix: true)
        if single <= maxLineLength { return range.upperBound }
        // Deux lignes ne peuvent pas tenir plus que leurs caractères et l'espace de la coupe.
        guard single <= maxLines * maxLineLength + 1 else { return nil }
        var best: (score: Int, split: Int)?
        let lowest = measure.prefixLength == 0 ? range.lowerBound + 1 : range.lowerBound
        guard lowest < range.upperBound else { return nil }
        for split in lowest..<range.upperBound {
            let top = measure.lineLength(range.lowerBound..<split, withPrefix: true)
            let bottom = measure.lineLength(split..<range.upperBound, withPrefix: false)
            guard top <= maxLineLength, bottom <= maxLineLength else { continue }
            // Plus court est mieux : la ligne la plus longue, moins un bonus pour une coupe après une ponctuation
            // ou un son, plus une pénalité pour une ligne qui finit sur un petit mot (« On / a signé »).
            var score = max(top, bottom)
            if split > range.lowerBound {
                let previous = units[split - 1]
                if FormattingText.endsSentence(previous.text) || units[split].startsParagraph {
                    score -= 12
                } else if endsWithSoftPunctuation(previous.text) || previous.text.last == ")" || previous.text.last == "]" {
                    score -= 6
                } else if previous.length <= 3 {
                    score += 4
                }
            }
            if units[split].glued { score += 10 }
            if best.map({ score < $0.score }) ?? true { best = (score, split) }
        }
        return best?.split
    }

    // MARK: - Temps

    /// Range les sous-titres dans l'ordre, puis cale les temps : au moins 1 s, au plus 6 s, jamais de chevauchement.
    static func timed(_ cues: [Cue]) -> [Cue] {
        let ordered = cues.enumerated()
            .sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }
            .map(\.element)
        var result: [Cue] = []
        var previousEnd = 0
        for (index, cue) in ordered.enumerated() {
            var timed = cue
            timed.start = max(cue.start, previousEnd)
            timed.end = min(max(cue.end, timed.start + minDuration), timed.start + maxDuration)
            if index + 1 < ordered.count {
                let nextStart = ordered[index + 1].start
                if nextStart < timed.end { timed.end = max(nextStart, timed.start + minDuration) }
            }
            result.append(timed)
            previousEnd = timed.end
        }
        return result
    }

    /// Secondes → millisecondes entières (un temps infini ou négatif vaut 0 ; plafonné à 100 000 heures).
    static func milliseconds(_ seconds: TimeInterval) -> Int {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return Int((min(seconds, 360_000_000) * 1000).rounded())
    }
}
