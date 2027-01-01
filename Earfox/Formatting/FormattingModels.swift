import Foundation

// Mise en forme (étape 4), style « verbatim nettoyé ». Couche à part, `formatted.json`, posée sur le texte relu :
// la transcription brute et la relecture ne sont jamais modifiées.
//
// API PUBLIQUE (dossier Earfox/Formatting)
//
// Données (ce fichier) :
// - `FormattedTranscript` : le résultat, enregistré dans `formatted.json`. Pour chaque tour (`FormattedTurn`,
//   repéré par `segmentID`), une liste de `FormattedToken` : texte affiché, indices des mots bruts, `removed`,
//   `ellipsis` (« … »), `paragraphBreakBefore`. Garde aussi les options, le modèle, les dates et l'empreinte
//   de la relecture.
// - `FormattingOptions` : `removeLexicalTics` (faux par défaut), `pauseThreshold` (0,6 s).
// - `FormattingSettings` : réglages dans UserDefaults (clé `formatting.removeLexicalTics`).
// - `FormattingRunState`, `FormattingError`.
//
// Moteur (`FormattingEngine.swift`) :
// - `FormattingEngine(client:options:).format(transcript:review:progress:)` : règles fixes, puis ponctuation et
//   paragraphes par le LLM (facultatif), avec le garde-fou d'alignement. Un échec du LLM n'est jamais une erreur :
//   les tours concernés gardent les règles fixes et `llmIssue` dit pourquoi.
// - `FormattingEngine.rulesOnly(transcript:review:options:)` : règles fixes seules, sans appel.
// - `FormattedTranscript.reconciled(with:review:)` : péremption. Les tours dont le texte relu a changé
//   retombent sur les règles fixes, avec le statut `.outdated` (« à mettre à jour ») ; les mots inchangés y gardent
//   la ponctuation et la casse du LLM (`FormattingCarryOver`).
//
// Stockage (`FormattingStore.swift`), coordinateur (`FormattingCoordinator.swift`) et texte pour l'export
// (`FormattingRenderer.swift`) : voir l'en-tête de chaque fichier.

/// Options de la mise en forme, enregistrées avec le résultat.
nonisolated struct FormattingOptions: Codable, Hashable, Sendable {
    /// Silence par défaut après un bruit de remplissage pour qu'il devienne « … ».
    static let defaultPauseThreshold: TimeInterval = 0.6

    /// Retire aussi les tics lexicaux (« du coup », « en fait », « genre », « tu vois » ; « like », « you know »,
    /// « I mean »). Faux par défaut : ils sont gardés.
    var removeLexicalTics: Bool
    /// Silence minimal (secondes) entre un bruit de remplissage et le mot suivant pour garder l'hésitation (« … »).
    var pauseThreshold: TimeInterval

    init(removeLexicalTics: Bool = false, pauseThreshold: TimeInterval = FormattingOptions.defaultPauseThreshold) {
        self.removeLexicalTics = removeLexicalTics
        self.pauseThreshold = pauseThreshold
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        removeLexicalTics = try container.decodeIfPresent(Bool.self, forKey: .removeLexicalTics) ?? false
        pauseThreshold = try container.decodeIfPresent(TimeInterval.self, forKey: .pauseThreshold) ?? Self.defaultPauseThreshold
    }
}

/// Un morceau d'un tour mis en forme : un mot du texte relu (ou un son, ou un passage non transcrit).
///
/// Les mots retirés restent dans la liste, marqués `removed`, pour que l'interface puisse les montrer en gris
/// (⌥ maintenue). Rien n'est donc perdu : chaque mot du texte relu a exactement un jeton.
nonisolated struct FormattedToken: Hashable, Sendable {
    enum RemovalReason: String, Codable, Sendable {
        /// Bruit de remplissage (« euh », « hum », « uh »…).
        case filler
        /// Tic lexical (« du coup », « like »…), retiré seulement avec l'option.
        case lexicalTic
        /// Ponctuation donnée comme un mot à part (« ? » de Scribe, Whisper ou OpenAI en français) : remplacée par
        /// celle que le LLM a posée sur le mot voisin, ou laissée seule en fin de tour.
        case punctuation
    }

    /// Texte à afficher. Pour un mot gardé : sa forme finale (ponctuation et casse du LLM quand le garde-fou les
    /// accepte). Pour un mot retiré : le mot relu, tel qu'à montrer en gris. Vide pour un passage non transcrit.
    /// Jamais d'espace insécable : la typographie est faite au rendu (`FormattingText.joinedForDisplay`).
    var text: String
    /// Indices des mots bruts d'origine dans `segment.words`. Un mot issu d'une proposition de la relecture qui
    /// change le nombre de mots porte toute la plage de la proposition.
    var sourceIndices: [Int]
    var kind: TranscriptWord.Kind
    var start: TimeInterval
    var end: TimeInterval
    /// Retiré du texte propre (montré en gris avec ⌥).
    var removed: Bool
    /// Pourquoi il est retiré ; nil s'il est gardé.
    var removalReason: RemovalReason?
    /// Mot retiré remplacé par « … » dans le texte propre (hésitation suivie d'une vraie pause).
    var ellipsis: Bool
    /// Un nouveau paragraphe commence à ce jeton.
    var paragraphBreakBefore: Bool
    /// Proposition de la relecture d'où vient ce mot, si elle est en vigueur.
    var reviewItemID: UUID?

    init(
        text: String,
        sourceIndices: [Int],
        kind: TranscriptWord.Kind = .word,
        start: TimeInterval,
        end: TimeInterval,
        removed: Bool = false,
        removalReason: RemovalReason? = nil,
        ellipsis: Bool = false,
        paragraphBreakBefore: Bool = false,
        reviewItemID: UUID? = nil
    ) {
        self.text = text
        self.sourceIndices = sourceIndices
        self.kind = kind
        self.start = start
        self.end = end
        self.removed = removed
        self.removalReason = removalReason
        self.ellipsis = ellipsis
        self.paragraphBreakBefore = paragraphBreakBefore
        self.reviewItemID = reviewItemID
    }

    /// Vrai si le jeton apparaît dans le texte propre (un « … » à la place d'un mot retiré n'en fait pas partie).
    var isVisible: Bool { !removed }
}

// Les valeurs par défaut ne sont pas écrites : `formatted.json` reste compact (un jeton par mot).
extension FormattedToken: Codable {
    private enum CodingKeys: String, CodingKey {
        case text, sourceIndices, kind, start, end, removed, removalReason, ellipsis, paragraphBreakBefore, reviewItemID
    }

    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decode(String.self, forKey: .text)
        sourceIndices = try container.decode([Int].self, forKey: .sourceIndices)
        kind = try container.decodeIfPresent(TranscriptWord.Kind.self, forKey: .kind) ?? .word
        start = try container.decode(TimeInterval.self, forKey: .start)
        end = try container.decode(TimeInterval.self, forKey: .end)
        removed = try container.decodeIfPresent(Bool.self, forKey: .removed) ?? false
        removalReason = try container.decodeIfPresent(RemovalReason.self, forKey: .removalReason)
        ellipsis = try container.decodeIfPresent(Bool.self, forKey: .ellipsis) ?? false
        paragraphBreakBefore = try container.decodeIfPresent(Bool.self, forKey: .paragraphBreakBefore) ?? false
        reviewItemID = try container.decodeIfPresent(UUID.self, forKey: .reviewItemID)
    }

    nonisolated func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(text, forKey: .text)
        try container.encode(sourceIndices, forKey: .sourceIndices)
        if kind != .word { try container.encode(kind, forKey: .kind) }
        try container.encode(start, forKey: .start)
        try container.encode(end, forKey: .end)
        if removed { try container.encode(true, forKey: .removed) }
        try container.encodeIfPresent(removalReason, forKey: .removalReason)
        if ellipsis { try container.encode(true, forKey: .ellipsis) }
        if paragraphBreakBefore { try container.encode(true, forKey: .paragraphBreakBefore) }
        try container.encodeIfPresent(reviewItemID, forKey: .reviewItemID)
    }
}

/// Un tour de parole mis en forme.
nonisolated struct FormattedTurn: Codable, Hashable, Identifiable, Sendable {
    enum Status: String, Codable, Sendable {
        /// Règles fixes, puis ponctuation et paragraphes du LLM.
        case punctuated
        /// Règles fixes seules : pas de LLM prêt, ou le LLM a échoué sur ce passage.
        case rulesOnly
        /// Le texte relu a changé depuis la mise en forme (décision de relecture) : le tour est retombé sur les
        /// règles fixes (les mots inchangés gardent la forme du LLM) et attend une nouvelle mise en forme. Jamais écrit sur le disque, seulement calculé
        /// par `FormattedTranscript.reconciled(with:review:)`.
        case outdated
    }

    /// `TranscriptSegment.id` du tour.
    var segmentID: UUID
    var status: Status
    /// Empreinte du texte relu du tour au moment de la mise en forme (voir `ReviewedText.fingerprint`).
    var reviewFingerprint: String
    var tokens: [FormattedToken]

    var id: UUID { segmentID }
    var needsUpdate: Bool { status == .outdated }
}

/// La mise en forme d'un enregistrement (`formatted.json`).
nonisolated struct FormattedTranscript: Codable, Hashable, Sendable {
    var formatVersion: Int = 1
    var options: FormattingOptions
    /// `LLMModel.id` du modèle qui a posé la ponctuation ; nil si aucun passage ne l'a été (règles fixes seules).
    var modelID: String?
    /// Nom lisible du modèle, par exemple "Claude Opus 5.5".
    var modelName: String?
    var createdAt: Date
    /// `Transcript.createdAt` de la transcription brute mise en forme : le résultat ne vaut que pour cette version.
    var transcriptCreatedAt: Date
    /// Empreinte du texte relu de tous les tours (donc des décisions de relecture en vigueur) au moment de la
    /// mise en forme. Différente de l'empreinte actuelle : au moins un tour est à mettre à jour.
    var reviewFingerprint: String
    /// Pourquoi la ponctuation du LLM manque sur tout ou partie du texte (clé absente, crédit épuisé, réseau…),
    /// à afficher sans bloquer : le texte reste mis en forme par les règles fixes. Nil si tout s'est bien passé.
    var llmIssue: String?
    var turns: [FormattedTurn]

    init(
        options: FormattingOptions,
        modelID: String?,
        modelName: String?,
        createdAt: Date = .now,
        transcriptCreatedAt: Date,
        reviewFingerprint: String,
        llmIssue: String? = nil,
        turns: [FormattedTurn]
    ) {
        self.options = options
        self.modelID = modelID
        self.modelName = modelName
        self.createdAt = createdAt
        self.transcriptCreatedAt = transcriptCreatedAt
        self.reviewFingerprint = reviewFingerprint
        self.llmIssue = llmIssue
        self.turns = turns
    }

    /// Vrai si cette mise en forme porte sur cette version de la transcription brute. Comparaison à la seconde :
    /// les fichiers gardent les dates à la seconde, la transcription en mémoire peut en avoir des fractions.
    func matches(_ transcript: Transcript) -> Bool {
        abs(transcriptCreatedAt.timeIntervalSince(transcript.createdAt)) < 1
    }

    func turn(_ segmentID: UUID) -> FormattedTurn? { turns.first { $0.segmentID == segmentID } }

    /// Tours à mettre à jour (texte relu changé depuis la mise en forme).
    var outdatedTurnCount: Int { turns.count { $0.status == .outdated } }
    var needsUpdate: Bool { outdatedTurnCount > 0 }
    /// Tours sans la ponctuation du LLM (règles fixes seules, ou à mettre à jour).
    var unpunctuatedTurnCount: Int { turns.count { $0.status != .punctuated } }
    /// Nombre de mots retirés (bruits de remplissage et tics).
    var removedWordCount: Int { turns.reduce(0) { $0 + $1.tokens.count(where: \.removed) } }
}

/// État d'une mise en forme en cours pour un enregistrement.
nonisolated enum FormattingRunState: Equatable, Sendable {
    case idle
    /// Mise en forme en cours ; `fraction` = part du texte déjà traitée, si connue.
    case running(fraction: Double?)
    /// Échec sans résultat (pas de transcription, écriture impossible). Un échec du LLM n'en est pas un :
    /// il est dans `FormattedTranscript.llmIssue`.
    case failed(String)

    var isRunning: Bool { if case .running = self { true } else { false } }
}

/// Erreurs propres à la mise en forme (celles des LLM sont des `LLMError`, rangées dans `llmIssue`).
nonisolated enum FormattingError: LocalizedError, Equatable {
    case noTranscript
    case emptyTranscript
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .noTranscript: String(localized: "Transcris d'abord cet enregistrement.")
        case .emptyTranscript: String(localized: "Rien à mettre en forme : la transcription est vide.")
        case .saveFailed(let message): message
        }
    }
}

/// Réglages de la mise en forme (UserDefaults, utilisables avec @AppStorage). Le modèle est celui de la relecture
/// (`ReviewSettings.selectedModel`), sauf si un autre a été choisi.
nonisolated enum FormattingSettings {
    /// `LLMModel.id` du modèle choisi pour la mise en forme ; vide ou absent : le même que la relecture.
    static let modelKey = "formatting.modelID"
    /// Retirer les tics lexicaux (faux par défaut).
    static let removeLexicalTicsKey = "formatting.removeLexicalTics"

    static var selectedModel: LLMModel { selectedModel(in: .standard) }

    /// Comme pour la relecture, un modèle retiré du catalogue n'est jamais remplacé en douce.
    static func selectedModel(in defaults: UserDefaults) -> LLMModel {
        selectedModel(id: defaults.string(forKey: modelKey) ?? "", reviewModel: ReviewSettings.selectedModel(in: defaults))
    }

    static func selectedModel(id: String, reviewModel: LLMModel) -> LLMModel {
        let stored = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stored.isEmpty else { return reviewModel }
        return LLMCatalog.model(id: stored) ?? ReviewSettings.retiredModel(id: stored)
    }

    static var options: FormattingOptions {
        FormattingOptions(removeLexicalTics: UserDefaults.standard.bool(forKey: removeLexicalTicsKey))
    }
}
