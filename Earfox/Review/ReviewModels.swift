import Foundation

// Relecture par un LLM (étape 2). La relecture est une couche à part (`review.json`) posée sur la
// transcription brute, qui n'est jamais modifiée : chaque proposition garde le texte d'origine et peut être annulée.

/// Une proposition du LLM sur quelques mots d'un tour de parole.
nonisolated struct ReviewItem: Codable, Hashable, Identifiable, Sendable {
    enum Level: String, Codable, Sendable, CaseIterable {
        /// Correction sûre : appliquée d'office, surlignée en bleu, annulable.
        case correction
        /// Suggestion : proposée, pas appliquée tant que l'utilisateur ne l'accepte pas.
        case suggestion
        /// Besoin de toi : le LLM voit un problème mais ne sait pas ce qui a été dit. Surlignée en ambre.
        case question
    }

    enum Decision: String, Codable, Sendable {
        /// Pas encore traitée. Une correction sûre en attente reste appliquée.
        case pending
        /// Proposition acceptée (ou correction sûre confirmée).
        case accepted
        /// Texte d'origine gardé.
        case rejected
        /// L'utilisateur a écrit son propre texte (`userText`).
        case edited
    }

    var id: UUID
    var level: Level
    /// Tour de parole concerné (`TranscriptSegment.id`).
    var segmentID: UUID
    /// Mots concernés : indices dans `segment.words` de la transcription brute, intervalle demi-ouvert, jamais vide.
    var wordRange: Range<Int>
    /// Texte d'origine de ces mots, tel que dans la transcription brute.
    var original: String
    /// Texte proposé. Peut être vide pour une question sans hypothèse.
    var replacement: String
    /// Autres possibilités (surtout pour les questions), sans doublon avec `replacement`.
    var alternatives: [String]
    /// Pourquoi, en une phrase courte, dans la langue de l'interface.
    var reason: String
    /// Pour `.question` : la question posée à l'utilisateur.
    var question: String?
    /// Terme à ajouter au glossaire si la proposition est acceptée (nom propre, jargon…).
    var glossaryTerm: String?
    var decision: Decision
    /// Texte saisi par l'utilisateur quand `decision == .edited`.
    var userText: String?
    var decidedAt: Date?

    init(
        id: UUID = UUID(),
        level: Level,
        segmentID: UUID,
        wordRange: Range<Int>,
        original: String,
        replacement: String,
        alternatives: [String] = [],
        reason: String,
        question: String? = nil,
        glossaryTerm: String? = nil,
        decision: Decision = .pending,
        userText: String? = nil,
        decidedAt: Date? = nil
    ) {
        self.id = id
        self.level = level
        self.segmentID = segmentID
        self.wordRange = wordRange
        self.original = original
        self.replacement = replacement
        self.alternatives = alternatives
        self.reason = reason
        self.question = question
        self.glossaryTerm = glossaryTerm
        self.decision = decision
        self.userText = userText
        self.decidedAt = decidedAt
    }

    /// Vrai si le texte affiché est celui proposé (ou saisi) et non l'original.
    var isInEffect: Bool {
        switch decision {
        case .rejected: false
        case .edited: userText != nil
        case .accepted: !replacement.isEmpty
        case .pending: level == .correction && !replacement.isEmpty
        }
    }

    /// Texte à afficher à la place des mots `wordRange`.
    var displayText: String {
        guard isInEffect else { return original }
        return decision == .edited ? (userText ?? original) : replacement
    }

    /// Demande l'attention de l'utilisateur : suggestion ou question pas encore traitée.
    var needsAttention: Bool { decision == .pending && level != .correction }
}

/// La relecture d'un enregistrement (`review.json`).
nonisolated struct Review: Codable, Hashable, Sendable {
    var formatVersion: Int = 1
    /// `LLMModel.id` du modèle qui a relu, par exemple "anthropic/claude-opus-5-5".
    var modelID: String
    /// Nom lisible, par exemple "Claude Opus 5.5".
    var modelName: String
    var createdAt: Date
    /// `Transcript.createdAt` de la transcription brute relue : la relecture ne vaut que pour cette version.
    var transcriptCreatedAt: Date
    /// Contexte donné au LLM, s'il y en avait un.
    var context: String?
    var items: [ReviewItem]
    /// Relecture partielle : tours (`TranscriptSegment.id`) que le LLM n'a pas pu relire (bloc en échec).
    /// nil ou vide quand tout a été relu. Une relance relit tout.
    var unreviewedSegmentIDs: [UUID]?

    init(
        modelID: String,
        modelName: String,
        createdAt: Date = .now,
        transcriptCreatedAt: Date,
        context: String? = nil,
        items: [ReviewItem],
        unreviewedSegmentIDs: [UUID]? = nil
    ) {
        self.modelID = modelID
        self.modelName = modelName
        self.createdAt = createdAt
        self.transcriptCreatedAt = transcriptCreatedAt
        self.context = context
        self.items = items
        self.unreviewedSegmentIDs = unreviewedSegmentIDs
    }

    /// Vrai si des tours n'ont pas été relus.
    var isPartial: Bool { !(unreviewedSegmentIDs ?? []).isEmpty }

    /// Vrai si cette relecture porte sur cette version de la transcription.
    func matches(_ transcript: Transcript) -> Bool {
        abs(transcriptCreatedAt.timeIntervalSince(transcript.createdAt)) < 0.001
    }

    func item(_ id: UUID) -> ReviewItem? { items.first { $0.id == id } }

    /// Propositions à traiter (suggestions et questions en attente), dans l'ordre du texte.
    func attentionItems(in transcript: Transcript) -> [ReviewItem] {
        ordered(in: transcript).filter(\.needsAttention)
    }

    /// Toutes les propositions dans l'ordre du texte (tour de parole, puis position dans le tour).
    func ordered(in transcript: Transcript) -> [ReviewItem] {
        let order = Dictionary(uniqueKeysWithValues: transcript.segments.enumerated().map { ($1.id, $0) })
        return items
            .filter { order[$0.segmentID] != nil }
            .sorted { (order[$0.segmentID]!, $0.wordRange.lowerBound) < (order[$1.segmentID]!, $1.wordRange.lowerBound) }
    }

    var pendingCount: Int { items.count { $0.needsAttention } }
    var appliedCount: Int { items.count { $0.isInEffect } }
}

/// Morceau d'un tour de parole relu : un mot brut ou une proposition qui couvre plusieurs mots.
nonisolated enum ReviewedPiece: Hashable, Sendable {
    /// Mot brut `segment.words[index]`, sans proposition.
    case word(index: Int)
    /// Proposition qui couvre `item.wordRange` ; afficher `item.displayText`.
    case item(ReviewItem)
}

extension Review {
    /// Découpe un tour de parole en mots bruts et propositions, dans l'ordre.
    /// Les propositions hors limites ou qui chevauchent une précédente sont ignorées ;
    /// celles qui touchent un passage non transcrit aussi (ce n'est pas du texte).
    nonisolated func pieces(for segment: TranscriptSegment) -> [ReviewedPiece] {
        let count = segment.words.count
        let candidates = items
            .filter { $0.segmentID == segment.id }
            .filter { !$0.wordRange.isEmpty && $0.wordRange.lowerBound >= 0 && $0.wordRange.upperBound <= count }
            .filter { item in !segment.words[item.wordRange].contains(where: \.isUntranscribed) }
            .sorted { $0.wordRange.lowerBound < $1.wordRange.lowerBound }

        var pieces: [ReviewedPiece] = []
        var index = 0
        for item in candidates where item.wordRange.lowerBound >= index {
            while index < item.wordRange.lowerBound {
                pieces.append(.word(index: index))
                index += 1
            }
            pieces.append(.item(item))
            index = item.wordRange.upperBound
        }
        while index < count {
            pieces.append(.word(index: index))
            index += 1
        }
        return pieces
    }

    /// Texte relu d'un tour de parole (propositions en vigueur appliquées), sans les passages non transcrits.
    nonisolated func revisedText(of segment: TranscriptSegment) -> String {
        pieces(for: segment).compactMap { piece -> String? in
            switch piece {
            case .word(let index):
                let word = segment.words[index]
                return word.isUntranscribed ? nil : word.text
            case .item(let item):
                let text = item.displayText.trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : text
            }
        }
        .joined(separator: " ")
    }
}

/// Un terme du glossaire global : noms propres, jargon… envoyé au moteur de transcription et au LLM.
nonisolated struct GlossaryEntry: Codable, Hashable, Identifiable, Sendable {
    enum Source: String, Codable, Sendable {
        /// Ajouté à la main.
        case manual
        /// Ajouté en acceptant une proposition de la relecture.
        case review
    }

    var id: UUID
    /// Orthographe correcte, par exemple "ElevenLabs".
    var term: String
    /// Formes mal entendues déjà vues, par exemple ["élevant l'ab"].
    var misheard: [String]
    /// Précision facultative, par exemple "entreprise d'IA vocale".
    var note: String?
    var source: Source
    var addedAt: Date
    /// Dernière fois que le terme a resservi (ajouté de nouveau, proposition acceptée). nil dans les fichiers
    /// écrits avant ce champ : `addedAt` fait alors foi (voir `recency`).
    var lastUsedAt: Date?

    init(
        id: UUID = UUID(),
        term: String,
        misheard: [String] = [],
        note: String? = nil,
        source: Source,
        addedAt: Date = .now,
        lastUsedAt: Date? = nil
    ) {
        self.id = id
        self.term = term
        self.misheard = misheard
        self.note = note
        self.source = source
        self.addedAt = addedAt
        self.lastUsedAt = lastUsedAt
    }

    /// Date qui classe les termes envoyés au moteur et au LLM (les plus récents d'abord).
    var recency: Date { lastUsedAt ?? addedAt }
}

/// État d'une relecture en cours pour un enregistrement.
nonisolated enum ReviewRunState: Equatable, Sendable {
    case idle
    /// Relecture en cours ; `fraction` = part des passages déjà relus, si connue.
    case running(fraction: Double?)
    case failed(String)

    var isRunning: Bool { if case .running = self { true } else { false } }
}

/// Réglages de la relecture (UserDefaults, utilisables avec @AppStorage).
nonisolated enum ReviewSettings {
    /// `LLMModel.id` du modèle choisi.
    static let modelKey = "review.modelID"
    /// Relire automatiquement après chaque transcription (si le modèle est prêt).
    static let autoRunKey = "review.autoRun"
    static let autoRunDefault = true

    /// Modèle choisi (Claude Opus 5.5 si rien n'a été choisi ; il sert aussi à la mise en forme).
    ///
    /// Un modèle choisi autrefois qui n'est plus au catalogue (retiré d'une version d'Earfox) n'est **jamais**
    /// remplacé en douce par le défaut, qui peut coûter bien plus cher : il est rendu tel quel, marqué
    /// `isRetired`, et n'est jamais prêt (`LLMReadiness.retired` : « Ce modèle n'est plus proposé, choisis-en un
    /// autre »). Rien n'est envoyé tant que l'utilisateur n'a pas choisi un autre modèle.
    static var selectedModel: LLMModel { selectedModel(in: .standard) }

    static func selectedModel(in defaults: UserDefaults) -> LLMModel {
        let stored = defaults.string(forKey: modelKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !stored.isEmpty else { return LLMCatalog.model(id: LLMCatalog.defaultModelID)! }
        return LLMCatalog.model(id: stored) ?? retiredModel(id: stored)
    }

    /// Un modèle qui n'est plus au catalogue, d'après son identifiant enregistré ("<fournisseur>/<modèle>").
    static func retiredModel(id: String) -> LLMModel {
        let parts = id.split(separator: "/", maxSplits: 1).map(String.init)
        let provider = parts.count == 2 ? APIProvider(rawValue: parts[0]) : nil
        let modelID = parts.count == 2 ? parts[1] : id
        var model = LLMModel(
            provider: provider ?? .anthropic,
            modelID: modelID,
            displayName: modelID,
            detail: String(localized: "N'est plus proposé")
        )
        model.isRetired = true
        return model
    }

    static var autoRun: Bool {
        UserDefaults.standard.object(forKey: autoRunKey) as? Bool ?? autoRunDefault
    }
}
