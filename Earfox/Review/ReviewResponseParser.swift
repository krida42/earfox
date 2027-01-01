import Foundation

/// Une proposition telle que le LLM l'a écrite, avant d'être retrouvée dans les mots de la transcription.
nonisolated struct ReviewProposal: Hashable, Sendable {
    /// Numéro du tour cité (`ReviewPrompt.Turn.number`).
    var segment: Int
    var quote: String
    var replacement: String
    var level: ReviewItem.Level
    var reason: String
    var question: String
    var alternatives: [String]
    var glossaryTerm: String

    init(
        segment: Int,
        quote: String,
        replacement: String,
        level: ReviewItem.Level,
        reason: String = "",
        question: String = "",
        alternatives: [String] = [],
        glossaryTerm: String = ""
    ) {
        self.segment = segment
        self.quote = quote
        self.replacement = replacement
        self.level = level
        self.reason = reason
        self.question = question
        self.alternatives = alternatives
        self.glossaryTerm = glossaryTerm
    }
}

/// Lit la réponse du LLM sans exiger qu'elle soit parfaite : bloc ```json, texte autour, réponse coupée…
/// Chaque entrée invalide est écartée seule ; l'erreur n'arrive que s'il n'y a aucun JSON lisible.
nonisolated enum ReviewResponseParser {
    /// Citation plus longue que demandé (`ReviewPrompt.maxQuoteWords`) mais encore acceptée.
    static let maxQuoteWords = ReviewPrompt.maxQuoteWords + 2

    static func parse(_ text: String) throws -> [ReviewProposal] {
        if let root = jsonRoot(in: text) {
            let entries = entries(in: root)
            // Pas de liste « items » (réponse coupée, enveloppe inattendue), ou liste vide alors que le texte cite
            // des mots (exemple recopié) : les objets complets du texte l'emportent s'ils sont plus nombreux.
            if itemsArray(in: root) == nil || entries.isEmpty, text.contains("\"quote\"") {
                let salvaged = quotedObjects(in: text)
                if salvaged.count > entries.count { return salvaged.compactMap(proposal(from:)) }
            }
            return entries.compactMap(proposal(from:))
        }
        // Réponse coupée ou entourée de texte illisible : on garde les entrées complètes qu'on y trouve.
        let salvaged = quotedObjects(in: text)
        guard !salvaged.isEmpty else {
            throw LLMError.invalidResponse(String(localized: "aucun JSON lisible"))
        }
        return salvaged.compactMap(proposal(from:))
    }

    // MARK: - Trouver le JSON

    /// L'objet ou le tableau JSON de la réponse. Candidats : le texte entier, les blocs ```…```, puis chaque
    /// {…} / […] équilibré du texte. Préférés dans l'ordre : celui dont la liste `items` (cherchée en
    /// profondeur) n'est pas vide, puis celui qui a une liste `items`, puis le premier lisible.
    static func jsonRoot(in text: String) -> Any? {
        var candidates = [text.trimmingCharacters(in: .whitespacesAndNewlines)]
        candidates += fencedBlocks(in: text)
        candidates += topLevelBlocks(in: text).map(String.init)

        var parsed: [Any] = []
        for candidate in candidates where !candidate.isEmpty {
            guard let data = candidate.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data),
                  object is [Any] || object is [String: Any]
            else { continue }
            parsed.append(object)
        }
        if let withEntries = parsed.first(where: { !(itemsArray(in: $0) ?? []).isEmpty }) { return withEntries }
        if let withItems = parsed.first(where: { itemsArray(in: $0) != nil }) { return withItems }
        return parsed.first
    }

    /// La liste `items`, cherchée en largeur dans les objets et tableaux imbriqués.
    static func itemsArray(in root: Any) -> [Any]? {
        var queue: [Any] = [root]
        var index = 0
        while index < queue.count {
            let node = queue[index]
            index += 1
            if let object = node as? [String: Any] {
                if let items = object["items"] as? [Any] { return items }
                queue += object.keys.sorted().compactMap { object[$0] }
            } else if let array = node as? [Any] {
                queue += array
            }
        }
        return nil
    }

    /// Les blocs {…} et […] équilibrés qui ne sont pas à l'intérieur d'un autre, dans l'ordre du texte.
    static func topLevelBlocks(in text: String) -> [Substring] {
        var blocks: [Substring] = []
        var index = text.startIndex
        while let start = text[index...].firstIndex(where: { $0 == "{" || $0 == "[" }) {
            if let block = balancedBlock(in: text, from: start) {
                blocks.append(block)
                index = block.endIndex
            } else {
                index = text.index(after: start)
            }
        }
        return blocks
    }

    /// Contenu des blocs ```…``` (l'étiquette de langue, par exemple "json", est retirée).
    static func fencedBlocks(in text: String) -> [String] {
        let pieces = text.components(separatedBy: "```")
        guard pieces.count >= 3 else { return [] }
        return stride(from: 1, to: pieces.count - 1, by: 2).map { index in
            var block = Substring(pieces[index])
            if let newline = block.firstIndex(of: "\n"),
               block[..<newline].allSatisfy({ $0.isLetter || $0.isWhitespace }) {
                block = block[block.index(after: newline)...]
            }
            return block.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Bloc qui commence à `start` ({ ou [) jusqu'à sa fermeture, en ignorant ce qui est entre guillemets.
    static func balancedBlock(in text: String, from start: String.Index) -> Substring? {
        var depth = 0
        var inString = false
        var escaped = false
        var index = start
        while index < text.endIndex {
            let character = text[index]
            if inString {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                }
            } else {
                switch character {
                case "\"": inString = true
                case "{", "[": depth += 1
                case "}", "]":
                    depth -= 1
                    if depth == 0 { return text[start...index] }
                    if depth < 0 { return nil }
                default: break
                }
            }
            index = text.index(after: index)
        }
        return nil
    }

    /// Les objets {…} complets et lisibles du texte qui ont une clé "quote" (les propositions), dans l'ordre.
    /// Un objet sans citation (enveloppe, réponse entière) est fouillé : on y cherche les propositions.
    static func quotedObjects(in text: String) -> [[String: Any]] {
        var objects: [[String: Any]] = []
        var index = text.startIndex
        while let start = text[index...].firstIndex(of: "{") {
            if let block = balancedBlock(in: text, from: start),
               let data = String(block).data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               object["quote"] != nil {
                objects.append(object)
                index = block.endIndex
            } else {
                index = text.index(after: start)
            }
        }
        return objects
    }

    /// Les entrées de la réponse : `items` (même imbriquée), sinon le tableau lui-même, sinon le premier
    /// tableau d'objets trouvé, sinon l'objet seul.
    static func entries(in root: Any) -> [[String: Any]] {
        if let items = itemsArray(in: root) { return items.compactMap { $0 as? [String: Any] } }
        if let array = root as? [Any] { return array.compactMap { $0 as? [String: Any] } }
        guard let object = root as? [String: Any] else { return [] }
        for key in object.keys.sorted() {
            if let array = object[key] as? [Any], array.contains(where: { $0 is [String: Any] }) {
                return array.compactMap { $0 as? [String: Any] }
            }
        }
        return object["quote"] != nil ? [object] : []
    }

    // MARK: - Une entrée

    /// Proposition lue dans une entrée, ou nil si elle est invalide.
    static func proposal(from entry: [String: Any]) -> ReviewProposal? {
        guard let segment = integer(entry["segment"]), segment > 0,
              let quote = string(entry["quote"])?.trimmingCharacters(in: .whitespacesAndNewlines), !quote.isEmpty,
              quote.split(whereSeparator: \.isWhitespace).count <= maxQuoteWords,
              let rawLevel = string(entry["level"]),
              let level = ReviewItem.Level(rawValue: rawLevel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        else { return nil }

        let replacement = (string(entry["replacement"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // Une correction ou une suggestion sans texte proposé n'a pas de sens.
        if level != .question && replacement.isEmpty { return nil }

        let alternatives: [String] = if let list = entry["alternatives"] as? [Any] {
            list.compactMap { string($0)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        } else if let single = string(entry["alternatives"])?.trimmingCharacters(in: .whitespacesAndNewlines), !single.isEmpty {
            [single]
        } else {
            []
        }

        return ReviewProposal(
            segment: segment,
            quote: quote,
            replacement: replacement,
            level: level,
            reason: (string(entry["reason"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            question: (string(entry["question"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            alternatives: alternatives,
            glossaryTerm: (string(entry["glossary_term"]) ?? string(entry["glossaryTerm"]) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    private static func string(_ value: Any?) -> String? {
        value as? String
    }

    /// Entier JSON (pas un booléen), ou texte comme "12" ou "[12]".
    private static func integer(_ value: Any?) -> Int? {
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let double = number.doubleValue
            guard double.isFinite, double == double.rounded(), abs(double) < 1e9 else { return nil }
            return Int(double)
        }
        if let text = value as? String {
            return Int(text.trimmingCharacters(in: CharacterSet(charactersIn: "[] \n\t")))
        }
        return nil
    }
}
