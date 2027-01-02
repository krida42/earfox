import AppKit
import Foundation
import Observation

/// Ce dont la relecture a besoin hors de l'app : réglages, clés API, clients LLM. Remplacé dans les tests.
struct ReviewServices {
    var selectedModel: () -> LLMModel = { ReviewSettings.selectedModel }
    var hasKey: (APIProvider) -> Bool = { APIKeyStore.hasKey(for: $0) }
    /// État d'un modèle sans clé, sur le Mac (Apple Intelligence prête ou non).
    var localReadiness: (APIProvider) -> LLMReadiness = { LLMCatalog.localReadiness(for: $0) }
    /// Lue hors du thread principal : macOS peut demander l'autorisation d'accès au Trousseau.
    var apiKey: (APIProvider) async throws -> String? = { try await APIKeyStore.loadKey(for: $0) }
    var makeClient: (LLMModel, String) -> any LLMClient = { LLMCatalog.makeClient(for: $0, apiKey: $1) }
    var autoRun: () -> Bool = { ReviewSettings.autoRun }
    /// Langue des raisons et des questions écrites par le LLM : celle de l'interface.
    var interfaceLanguage = ReviewServices.interfaceLanguage()
    /// Attente avant de réessayer un bloc en échec.
    var retryDelay: Duration = .seconds(2)
    /// Taille visée des blocs envoyés au LLM, en mots (moins pour un modèle à petite fenêtre de contexte).
    var targetWordsPerChunk = 4000

    /// Nom anglais de la langue de l'interface, pour la consigne du LLM : "English" si l'app s'affiche en anglais,
    /// "French" sinon (langue de développement). `preferredLocalizations` : langues choisies par macOS pour l'app,
    /// d'après les préférences de l'utilisateur et les traductions présentes.
    nonisolated static func interfaceLanguage(preferredLocalizations: [String] = Bundle.main.preferredLocalizations) -> String {
        let code = preferredLocalizations.first.flatMap { Locale(identifier: $0).language.languageCode?.identifier }
        return code == "en" ? "English" : "French"
    }

    /// Ce qui manque pour que le modèle réponde (clé ou Apple Intelligence), ou `.ready`.
    func readiness(of model: LLMModel) -> LLMReadiness {
        LLMCatalog.readiness(of: model, hasKey: hasKey, localReadiness: localReadiness)
    }

    /// La clé du modèle, lue hors du thread principal ; "" pour un modèle sans clé. Nil si elle a disparu.
    func loadKey(for model: LLMModel) async throws -> String? {
        guard model.provider.requiresKey else { return "" }
        return try await apiKey(model.provider)
    }
}

/// Lance et suit les relectures par LLM, et applique les décisions de l'utilisateur.
/// CONTRAT (étape 2) : l'API publique ci-dessous est utilisée par l'interface.
@Observable
final class ReviewCoordinator {
    /// État des relectures, par enregistrement (absent = `.idle`).
    private(set) var states: [UUID: ReviewRunState] = [:]
    /// Change quand une clé API est ajoutée ou retirée (ou le modèle changé), pour réévaluer `isReady` ; aussi quand
    /// l'app redevient active (Apple Intelligence a pu être activée ou finir de se télécharger entre-temps).
    var keysRevision = 0
    /// Dernière erreur d'écriture de `review.json` (disque plein, dossier supprimé…), nil après une écriture
    /// réussie. La décision qui n'a pas pu être enregistrée n'est pas appliquée.
    private(set) var lastSaveError: String?
    /// Dernier terme créé dans le glossaire par une décision (« Ajouté au glossaire · Annuler »). Nil si la
    /// décision a seulement complété un terme existant.
    private(set) var lastGlossaryAddition: GlossaryAddition?

    private let store: LibraryStore
    private let glossary: GlossaryStore
    @ObservationIgnored private let services: ReviewServices
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    /// Jeton de la relecture en cours : le résultat d'une relecture annulée ou remplacée est ignoré.
    @ObservationIgnored private var tokens: [UUID: UUID] = [:]
    @ObservationIgnored private var activationObserver: (any NSObjectProtocol)?

    convenience init(store: LibraryStore, glossary: GlossaryStore) {
        self.init(store: store, glossary: glossary, services: ReviewServices())
    }

    init(store: LibraryStore, glossary: GlossaryStore, services: ReviewServices) {
        self.store = store
        self.glossary = glossary
        self.services = services
        // Apple Intelligence activée (ou téléchargée) dans les Réglages Système pendant que l'app était derrière.
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.keysRevision += 1 }
        }
    }

    isolated deinit {
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
    }

    /// Modèle choisi dans les réglages (Claude Opus 5.5 par défaut).
    var selectedModel: LLMModel {
        _ = keysRevision
        return services.selectedModel()
    }

    /// Vrai si le modèle choisi peut répondre : sa clé API est là, ou Apple Intelligence est prête.
    var isReady: Bool { readiness.isReady }

    /// Ce qui manque au modèle choisi (clé, Apple Intelligence), ou `.ready`.
    var readiness: LLMReadiness {
        _ = keysRevision
        return services.readiness(of: selectedModel)
    }

    /// Ce qu'il faut faire pour que le modèle choisi réponde, à afficher ; nil s'il est prêt.
    var readinessIssue: String? { readiness.message }

    /// Ce qui manque à un modèle du catalogue (Réglages › Relecture).
    func readiness(of model: LLMModel) -> LLMReadiness {
        _ = keysRevision
        return services.readiness(of: model)
    }

    /// Vrai si une nouvelle transcription doit être relue tout de suite : réglage « Relire automatiquement »
    /// activé et modèle prêt.
    var runsAutomatically: Bool { services.autoRun() && isReady }

    func state(for recordingID: UUID) -> ReviewRunState { states[recordingID] ?? .idle }

    /// L'utilisateur a lu le message d'erreur d'écriture.
    func dismissSaveError() { lastSaveError = nil }

    // MARK: - Relecture

    /// Lance la relecture de la transcription brute actuelle. Une relecture existante est remplacée
    /// (archivée), mais les décisions déjà prises sur les mêmes mots sont reprises.
    /// Une relecture déjà en cours pour cet enregistrement est annulée et relancée.
    func start(_ recordingID: UUID) {
        guard store.recording(recordingID) != nil else { return }
        tasks[recordingID]?.cancel()
        tasks[recordingID] = nil
        tokens[recordingID] = nil

        let model = selectedModel
        // Présence de la clé sans lire sa valeur (aucune fenêtre du Trousseau), ou Apple Intelligence prête ;
        // la valeur de la clé est lue au début de la tâche, hors du thread principal.
        if let error = services.readiness(of: model).error {
            states[recordingID] = .failed(error.localizedDescription)
            return
        }
        let services = services
        let token = UUID()
        tokens[recordingID] = token
        states[recordingID] = .running(fraction: nil)
        tasks[recordingID] = Task { [weak self] in
            let apiKey: String?
            do {
                apiKey = try await services.loadKey(for: model)
            } catch {
                self?.finish(recordingID, token: token, error: error)
                return
            }
            guard let apiKey else {
                self?.finish(recordingID, token: token, error: LLMError.missingAPIKey(model.provider))
                return
            }
            let client = services.makeClient(model, apiKey)
            await self?.run(recordingID, token: token, model: model, client: client)
        }
    }

    func cancel(_ recordingID: UUID) {
        tasks[recordingID]?.cancel()
        tasks[recordingID] = nil
        tokens[recordingID] = nil
        states[recordingID] = nil
    }

    private func run(_ recordingID: UUID, token: UUID, model: LLMModel, client: any LLMClient) async {
        guard let transcript = await store.loadRawTranscript(for: recordingID) else {
            finish(recordingID, token: token, error: ReviewError.noTranscript)
            return
        }
        guard transcript.wordCount > 0 else {
            finish(recordingID, token: token, error: ReviewError.emptyTranscript)
            return
        }
        guard tokens[recordingID] == token else { return }
        guard let recording = store.recording(recordingID) else {
            finish(recordingID, token: token, error: nil)
            return
        }

        let trimmedContext = recording.context?.trimmingCharacters(in: .whitespacesAndNewlines)
        let context = trimmedContext?.isEmpty == false ? trimmedContext : nil
        var engine = ReviewEngine(client: client, interfaceLanguage: services.interfaceLanguage)
        engine.retryDelay = services.retryDelay
        engine.targetWordsPerChunk = services.targetWordsPerChunk
        let outcome: ReviewEngine.Outcome
        do {
            outcome = try await engine.review(
                transcript: transcript,
                speakers: recording.speakers,
                context: context,
                glossary: glossary.entries,
                progress: { @MainActor [weak self] fraction in
                    guard let self, self.tokens[recordingID] == token else { return }
                    self.states[recordingID] = .running(fraction: fraction)
                },
                // Entre deux blocs : relecture remplacée, annulée ou enregistrement supprimé → arrêt.
                shouldContinue: { @MainActor [weak self] in
                    guard let self else { return false }
                    return self.tokens[recordingID] == token && self.store.recording(recordingID) != nil
                }
            )
        } catch {
            finish(recordingID, token: token, error: error)
            return
        }

        // Enregistrement supprimé ou transcription changée pendant la relecture : ses propositions visent
        // des mots qui n'existent plus, le résultat est ignoré.
        guard tokens[recordingID] == token else { return }
        guard store.recording(recordingID) != nil,
              let current = await store.loadRawTranscript(for: recordingID),
              abs(current.createdAt.timeIntervalSince(transcript.createdAt)) < 0.001
        else {
            finish(recordingID, token: token, error: nil)
            return
        }
        // Aucun bloc relu (clé refusée, service en panne…) : la relecture précédente reste en place.
        guard outcome.reviewedChunks > 0 else {
            finish(recordingID, token: token, error: outcome.failure ?? CancellationError())
            return
        }
        // Relue juste avant d'écrire : l'utilisateur a pu prendre des décisions pendant la relecture.
        let previous = await store.loadReview(for: recordingID)
        guard tokens[recordingID] == token, store.recording(recordingID) != nil else {
            finish(recordingID, token: token, error: nil)
            return
        }

        let unreviewed = outcome.unreviewed.map { transcript.segments[$0].id }
        let review = Review(
            modelID: model.id,
            modelName: model.displayName,
            transcriptCreatedAt: transcript.createdAt,
            context: context,
            items: Self.carryingOverDecisions(
                from: previous?.matches(transcript) == true ? previous : nil,
                into: Self.applyingModelCaution(outcome.items, model: model, glossary: glossary.entries),
                keepingAllIn: Set(unreviewed)
            ),
            unreviewedSegmentIDs: unreviewed.isEmpty ? nil : unreviewed
        )
        do {
            // Nouvelle écrite à part, ancienne archivée, puis échange : un échec laisse l'ancienne en place.
            try store.replaceReview(review, for: recordingID)
            lastSaveError = nil
        } catch {
            let message = String(localized: "Impossible d'enregistrer la relecture : \(error.localizedDescription)")
            lastSaveError = message
            finish(recordingID, token: token, error: ReviewError.saveFailed(message))
            return
        }
        if let failure = outcome.failure {
            // Relecture partielle enregistrée ; l'état reste en échec pour le dire.
            finish(recordingID, token: token, error: ReviewError.incomplete(
                unreviewedTurns: outcome.unreviewed.count, reason: failure.localizedDescription
            ))
        } else {
            finish(recordingID, token: token, error: nil)
        }
    }

    private func finish(_ recordingID: UUID, token: UUID, error: Error?) {
        guard tokens[recordingID] == token else { return }
        tasks[recordingID] = nil
        tokens[recordingID] = nil
        if let error, !TranscriptionCoordinator.isCancellation(error) {
            states[recordingID] = .failed(error.localizedDescription)
        } else {
            states[recordingID] = nil
        }
    }

    /// Reprend les décisions de la relecture précédente (même transcription). Les décisions de l'utilisateur
    /// passent avant les nouvelles propositions :
    /// - une proposition revenue sur les mêmes mots avec un texte semblable reprend la décision prise
    ///   (avec la nouvelle raison) ;
    /// - toute autre nouvelle proposition qui touche des mots déjà décidés (acceptés, réécrits ou refusés) est
    ///   écartée : un refus empêche qu'une correction revienne s'appliquer d'office, même citée autrement ;
    /// - les décisions sans nouvelle proposition sont gardées telles quelles ;
    /// - sur les tours non relus cette fois (`unreviewed`), les propositions en attente sont gardées aussi.
    /// Un modèle sur le Mac (Apple Intelligence, serveur local) est moins précis : ses corrections ne s'appliquent
    /// d'office que si elles rétablissent un terme du glossaire ; les autres deviennent des suggestions (rien n'est
    /// appliqué en douce).
    static func applyingModelCaution(_ items: [ReviewItem], model: LLMModel, glossary: [GlossaryEntry]) -> [ReviewItem] {
        guard !model.provider.requiresKey else { return items }
        let terms = Set(glossary.map { GlossaryStore.key($0.term) })
        return items.map { item in
            guard item.level == .correction else { return item }
            let replacement = GlossaryStore.key(item.replacement.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)))
            let restoresGlossaryTerm = terms.contains { !$0.isEmpty && replacement.contains($0) }
            guard !restoresGlossaryTerm else { return item }
            var cautious = item
            cautious.level = .suggestion
            return cautious
        }
    }

    static func carryingOverDecisions(
        from previous: Review?,
        into items: [ReviewItem],
        keepingAllIn unreviewed: Set<UUID> = []
    ) -> [ReviewItem] {
        guard let previous else { return items }
        let decided = previous.items.filter { $0.decision != .pending }
        var result: [ReviewItem] = []
        var reused = Set<UUID>()
        for item in items {
            let overlapping = decided.filter { $0.segmentID == item.segmentID && $0.wordRange.overlaps(item.wordRange) }
            guard !overlapping.isEmpty else {
                result.append(item)
                continue
            }
            if overlapping.count == 1, let old = overlapping.first, !reused.contains(old.id),
               old.wordRange == item.wordRange, QuoteMatcher.isSameText(decidedText(old), item.replacement) {
                var carried = item
                carried.decision = old.decision
                carried.userText = old.userText
                carried.decidedAt = old.decidedAt
                result.append(carried)
                reused.insert(old.id)
            }
        }
        result += decided.filter { !reused.contains($0.id) }
        let pending = previous.items.filter { old in
            old.decision == .pending && unreviewed.contains(old.segmentID)
                && !result.contains { $0.segmentID == old.segmentID && $0.wordRange.overlaps(old.wordRange) }
        }
        return result + pending
    }

    /// Le texte sur lequel l'utilisateur s'est prononcé : le sien s'il a réécrit, sinon celui proposé.
    private static func decidedText(_ item: ReviewItem) -> String {
        item.decision == .edited ? (item.userText ?? "") : item.replacement
    }

    // MARK: - Décisions

    /// Enregistre la décision de l'utilisateur sur une proposition. `text` sert pour `.edited`.
    /// Accepter une proposition qui porte un `glossaryTerm` l'ajoute au glossaire (avec la forme mal entendue).
    func decide(_ itemID: UUID, in recordingID: UUID, decision: ReviewItem.Decision, text: String? = nil) {
        guard var review = store.cachedReview(for: recordingID),
              let index = review.items.firstIndex(where: { $0.id == itemID })
        else { return }
        var item = review.items[index]
        switch decision {
        case .pending:
            item.userText = nil
            item.decidedAt = nil
        case .accepted, .rejected:
            item.userText = nil
            item.decidedAt = .now
        case .edited:
            guard let text else { return }
            item.userText = text.trimmingCharacters(in: .whitespacesAndNewlines)
            item.decidedAt = .now
        }
        item.decision = decision
        review.items[index] = item
        do {
            try store.saveReview(review, for: recordingID)
            lastSaveError = nil
        } catch {
            lastSaveError = String(localized: "Impossible d'enregistrer ta décision : \(error.localizedDescription)")
            return
        }
        // Revenir sur une décision ne retire jamais rien du glossaire.
        if decision == .accepted || decision == .edited { addToGlossary(item) }
    }

    /// Revient sur une décision (la proposition repasse en attente).
    func undoDecision(_ itemID: UUID, in recordingID: UUID) {
        decide(itemID, in: recordingID, decision: .pending)
    }

    /// Ajoute au glossaire le terme d'une proposition acceptée ou réécrite qui porte un `glossaryTerm`.
    /// - Acceptée : le terme proposé par le LLM.
    /// - Réécrite : seulement le texte de l'utilisateur ; vide ou de plus de 5 mots, rien n'entre.
    /// La forme mal entendue est l'original (le glossaire écarte les formes trop courtes ou trop courantes).
    /// C'est une acceptation explicite : l'orthographe d'un terme déjà présent (casse, accents) est mise à jour.
    private func addToGlossary(_ item: ReviewItem) {
        guard let suggested = item.glossaryTerm?.trimmingCharacters(in: .whitespacesAndNewlines),
              !suggested.isEmpty, item.isInEffect
        else { return }
        let forms = Self.glossaryForms(original: item.original, chosen: item.displayText)
        let term: String
        if item.decision == .edited {
            guard !forms.chosen.isEmpty, forms.chosen.split(whereSeparator: \.isWhitespace).count <= 5 else { return }
            term = forms.chosen
        } else {
            term = suggested
        }
        let isNew = glossary.entry(matching: term) == nil
        let entry = glossary.add(term: term, misheard: forms.original.isEmpty ? [] : [forms.original], source: .review, updatingSpelling: true)
        if isNew, let entry {
            lastGlossaryAddition = GlossaryAddition(
                entryID: entry.id, term: entry.term, entry: entry,
                misheard: entry.misheard.last { GlossaryStore.key($0) == GlossaryStore.key(forms.original) },
                serial: (lastGlossaryAddition?.serial ?? 0) + 1
            )
        }
    }

    /// « Retirer du glossaire » après un ajout : retire le terme créé par cette décision s'il est resté tel quel
    /// depuis. S'il a changé depuis (forme ajoutée par une autre décision, terme modifié à la main), seule la forme
    /// mal entendue ajoutée par cette décision est retirée. Un terme qui existait déjà n'est jamais retiré.
    func undoGlossaryAddition(_ addition: GlossaryAddition) {
        if let current = glossary.entries.first(where: { $0.id == addition.entryID }) {
            if current == addition.entry {
                glossary.remove(addition.entryID)
            } else if let form = addition.misheard,
                      let index = current.misheard.firstIndex(where: { GlossaryStore.key($0) == GlossaryStore.key(form) }) {
                var trimmed = current
                trimmed.misheard.remove(at: index)
                glossary.update(trimmed)
            }
        }
        if lastGlossaryAddition == addition { lastGlossaryAddition = nil }
    }

    /// Les mots qui diffèrent vraiment entre l'original et le texte choisi, sans les mots communs autour :
    /// « chez Eleven Lab, » / « chez ElevenLabs, » → « Eleven Lab » / « ElevenLabs ». La ponctuation de bord
    /// est retirée de l'original ; du texte choisi, seulement celle qui vient de la phrase (la même que dans
    /// l'original), pour garder celle du terme : « point net » / « .NET », « Yahoo » / « Yahoo! ».
    static func glossaryForms(original: String, chosen: String) -> (original: String, chosen: String) {
        var before = original.split(whereSeparator: \.isWhitespace).map(String.init)
        var after = chosen.split(whereSeparator: \.isWhitespace).map(String.init)
        func same(_ a: String, _ b: String) -> Bool {
            QuoteMatcher.normalize(a, foldingAccents: false) == QuoteMatcher.normalize(b, foldingAccents: false)
        }
        while before.count > 1, after.count > 1, same(before[0], after[0]) {
            before.removeFirst()
            after.removeFirst()
        }
        while before.count > 1, after.count > 1, same(before[before.count - 1], after[after.count - 1]) {
            before.removeLast()
            after.removeLast()
        }
        let originalText = before.joined(separator: " ")
        var chosenText = after.joined(separator: " ")
        let leading = String(originalText.prefix(while: \.isPunctuation))
        let trailing = String(originalText.reversed().prefix(while: \.isPunctuation).reversed())
        if !leading.isEmpty, chosenText.hasPrefix(leading) { chosenText.removeFirst(leading.count) }
        if !trailing.isEmpty, chosenText.hasSuffix(trailing) { chosenText.removeLast(trailing.count) }
        let edges = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines)
        return (
            originalText.trimmingCharacters(in: edges),
            chosenText.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}

/// Un terme que la dernière décision vient de créer dans le glossaire.
struct GlossaryAddition: Equatable {
    var entryID: UUID
    var term: String
    /// L'entrée telle que créée : « Retirer du glossaire » ne la retire entière que si elle n'a pas changé depuis.
    var entry: GlossaryEntry
    /// Forme mal entendue ajoutée avec le terme (nil si elle n'a pas été gardée).
    var misheard: String?
    /// Distingue deux ajouts successifs du même terme (ajouté, annulé, ajouté de nouveau).
    var serial: Int
}

/// Erreurs propres à la relecture (celles des LLM sont des `LLMError`).
nonisolated enum ReviewError: LocalizedError, Equatable {
    case noTranscript
    case emptyTranscript
    case saveFailed(String)
    /// Des blocs n'ont pas pu être relus : la relecture partielle est enregistrée.
    case incomplete(unreviewedTurns: Int, reason: String)

    var errorDescription: String? {
        switch self {
        case .noTranscript: String(localized: "Transcris d'abord cet enregistrement.")
        case .emptyTranscript: String(localized: "Rien à relire : la transcription est vide.")
        case .saveFailed(let message): message
        case .incomplete(let count, let reason):
            String(localized: "Relecture incomplète : \(count) tour(s) de parole non relu(s). \(reason) Relance la relecture pour tout relire.")
        }
    }
}
