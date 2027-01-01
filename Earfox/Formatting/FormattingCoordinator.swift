import AppKit
import Foundation
import Observation

/// Ce dont la mise en forme a besoin hors de l'app : modèle choisi, clés API, clients LLM, options. Remplacé dans
/// les tests. Le modèle est celui de la relecture, sauf réglage contraire.
struct FormattingServices {
    var selectedModel: () -> LLMModel = { FormattingSettings.selectedModel }
    var hasKey: (APIProvider) -> Bool = { APIKeyStore.hasKey(for: $0) }
    /// État d'un modèle sans clé, sur le Mac (Apple Intelligence prête ou non).
    var localReadiness: (APIProvider) -> LLMReadiness = { LLMCatalog.localReadiness(for: $0) }
    /// Lue hors du thread principal : macOS peut demander l'autorisation d'accès au Trousseau.
    var apiKey: (APIProvider) async throws -> String? = { try await APIKeyStore.loadKey(for: $0) }
    var makeClient: (LLMModel, String) -> any LLMClient = { LLMCatalog.makeClient(for: $0, apiKey: $1) }
    var options: () -> FormattingOptions = { FormattingSettings.options }
    /// Attente avant de réessayer un bloc en échec.
    var retryDelay: Duration = .seconds(2)
    /// Appelé juste avant d'écrire `formatted.json` (les tests y annulent la mise en forme, comme un « Arrêter »
    /// pendant l'écriture).
    var beforeSave: (UUID) async -> Void = { _ in }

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

/// Lance et suit les mises en forme, et donne leur résultat à jour de la relecture.
///
/// API (pour l'interface et l'export) :
/// - `start(_:)` / `cancel(_:)` / `state(for:)` : lancement, annulation, état (`FormattingRunState`).
///   Sans clé pour le modèle choisi (ou Apple Intelligence indisponible), la mise en forme se fait quand même,
///   avec les règles fixes seules, et `llmIssue` le dit. Une erreur du LLM n'est jamais un échec : seules
///   l'absence de transcription et une écriture impossible le sont.
/// - `update(_:)` : « Mettre à jour » ; seuls les tours à mettre à jour ou sans ponctuation repartent au LLM
///   (tout, si les options ont changé). Un tour que le LLM n'a pas pu refaire garde sa mise en forme d'avant.
/// - `retry(_:)` : « Réessayer » après un échec, la même opération (`update` dès qu'une mise en forme existe).
/// - `recordingRemoved(_:)` : enregistrement mis à la Corbeille ; arrête la mise en forme et oublie tout.
/// - `saveError(for:)` / `dismissFailure(_:)` : écriture impossible de `formatted.json`, à montrer.
/// - `needsUpdate(for:)` / `optionsChanged(for:)` : un tour est à mettre à jour, ou les réglages ont changé.
/// - `load(_:)` : charge `formatted.json` (hors du thread principal), avec la relecture.
/// - `formatted(for:)` : la mise en forme enregistrée, réconciliée avec la relecture actuelle (tours `.outdated`
///   à mettre à jour, `needsUpdate`). Nil tant qu'il n'y en a pas ou qu'elle n'est pas chargée.
/// - `rulesPreview(for:)` : règles fixes seules, calculées à la volée, sans rien enregistrer.
/// - `cleanText(for:)` / `reviewedText(for:)` : texte propre et texte brut relu, pour copier ou exporter.
/// - `transcriptDidChange(_:)` : à appeler quand la transcription brute change (archive `formatted.json`).
/// - `isLLMReady`, `llmReadiness`, `selectedModel`, `keysRevision` (à incrémenter quand une clé ou le modèle
///   choisi change ; aussi incrémenté quand l'app redevient active, pour suivre Apple Intelligence).
@Observable
final class FormattingCoordinator {
    /// État des mises en forme, par enregistrement (absent = `.idle`).
    private(set) var states: [UUID: FormattingRunState] = [:]
    /// Change quand une clé API est ajoutée ou retirée, ou le modèle changé, pour réévaluer `isLLMReady` ; aussi
    /// quand l'app redevient active (Apple Intelligence a pu être activée ou finir de se télécharger entre-temps).
    var keysRevision = 0
    /// Dernière erreur d'écriture de `formatted.json`, par enregistrement ; retirée après une écriture réussie.
    private(set) var saveErrors: [UUID: String] = [:]

    /// Mises en forme telles qu'enregistrées (observées : l'interface suit chaque nouvelle mise en forme).
    private var saved: [UUID: FormattedTranscript] = [:]
    @ObservationIgnored private var missing: Set<UUID> = []
    @ObservationIgnored private var revisions: [UUID: Int] = [:]
    @ObservationIgnored private var reconciledCache: [UUID: CacheEntry] = [:]
    @ObservationIgnored private var previewCache: [UUID: CacheEntry] = [:]
    /// Tours déjà calculés, par enregistrement : seuls ceux qu'une décision touche sont refaits.
    @ObservationIgnored private var turnCaches: [UUID: FormattingCache] = [:]
    @ObservationIgnored private var previewTurnCaches: [UUID: FormattingCache] = [:]
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    /// Jeton de la mise en forme en cours : le résultat d'une mise en forme annulée ou remplacée est ignoré.
    @ObservationIgnored private var tokens: [UUID: UUID] = [:]
    /// Dernière opération lancée, refaite par « Réessayer ».
    @ObservationIgnored private var lastOperations: [UUID: Operation] = [:]
    @ObservationIgnored private var activationObserver: (any NSObjectProtocol)?

    private enum Operation {
        case start
        case update
    }

    private let library: LibraryStore
    let store: FormattingStore
    @ObservationIgnored private let services: FormattingServices

    convenience init(library: LibraryStore) {
        self.init(library: library, services: FormattingServices())
    }

    init(library: LibraryStore, services: FormattingServices) {
        self.library = library
        self.store = FormattingStore(library: library)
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

    /// Modèle qui ajoute la ponctuation : celui de la relecture, sauf réglage contraire.
    var selectedModel: LLMModel {
        _ = keysRevision
        return services.selectedModel()
    }

    /// Vrai si le modèle choisi a sa clé (ou si Apple Intelligence est prête) : la ponctuation et les paragraphes
    /// seront faits par le LLM.
    var isLLMReady: Bool { llmReadiness.isReady }

    /// Ce qui manque au modèle choisi (clé, Apple Intelligence), ou `.ready`. `message` dit quoi faire.
    var llmReadiness: LLMReadiness {
        _ = keysRevision
        return services.readiness(of: selectedModel)
    }

    func state(for recordingID: UUID) -> FormattingRunState { states[recordingID] ?? .idle }

    /// Erreur d'écriture de la dernière mise en forme de cet enregistrement, nil après une écriture réussie.
    func saveError(for recordingID: UUID) -> String? { saveErrors[recordingID] }

    /// L'utilisateur a lu le message d'échec (état en échec et erreur d'écriture).
    func dismissFailure(_ recordingID: UUID) {
        if case .failed = state(for: recordingID) { states[recordingID] = nil }
        saveErrors[recordingID] = nil
    }

    // MARK: - Résultat

    /// Charge la mise en forme enregistrée (et la relecture, pour la réconcilier). Une mise en forme d'une autre
    /// version de la transcription est archivée.
    @discardableResult
    func load(_ recordingID: UUID) async -> FormattedTranscript? {
        guard library.recording(recordingID) != nil,
              let transcript = await library.loadRawTranscript(for: recordingID)
        else { return nil }
        _ = await library.loadReview(for: recordingID)
        if let cached = saved[recordingID] {
            if cached.matches(transcript) { return formatted(for: recordingID) }
            forget(recordingID)
            store.archive(for: recordingID)
        }
        if missing.contains(recordingID) { return nil }
        let loaded = await store.load(for: recordingID, transcript: transcript)
        // Une mise en forme terminée pendant la lecture passe avant ce qui était sur le disque.
        guard library.recording(recordingID) != nil, saved[recordingID] == nil else { return formatted(for: recordingID) }
        if let loaded {
            remember(loaded, for: recordingID)
        } else {
            missing.insert(recordingID)
        }
        return formatted(for: recordingID)
    }

    /// La mise en forme enregistrée, réconciliée avec la relecture actuelle : les tours dont le texte relu a changé
    /// sont retombés sur les règles fixes (`.outdated`). Nil s'il n'y en a pas, si elle n'est pas encore chargée
    /// (`load`), ou si la transcription brute a changé depuis.
    func formatted(for recordingID: UUID) -> FormattedTranscript? {
        guard let saved = saved[recordingID],
              let transcript = library.cachedRawTranscript(for: recordingID)
        else { return nil }
        let review = library.cachedReview(for: recordingID)
        let key = CacheKey(revision: revisions[recordingID] ?? 0, transcriptCreatedAt: transcript.createdAt, review: review, options: saved.options)
        if let entry = reconciledCache[recordingID], entry.key == key { return entry.value }
        // Retirée du dictionnaire le temps du calcul : modifiée sur place, sans copie.
        var cache = turnCaches.removeValue(forKey: recordingID) ?? FormattingCache()
        let value = saved.reconciled(with: transcript, review: review, cache: &cache)
        turnCaches[recordingID] = cache
        reconciledCache[recordingID] = CacheEntry(key: key, value: value)
        return value
    }

    /// Vrai si les options de la mise en forme enregistrée diffèrent des réglages actuels (relancer pour les appliquer).
    func optionsChanged(for recordingID: UUID) -> Bool {
        guard let saved = saved[recordingID] else { return false }
        return saved.options != services.options()
    }

    /// Vrai s'il faut relancer : un tour est à mettre à jour, ou les options ont changé.
    func needsUpdate(for recordingID: UUID) -> Bool {
        guard let formatted = formatted(for: recordingID) else { return false }
        return formatted.needsUpdate(currentOptions: services.options())
    }

    /// Règles fixes seules, sans LLM ni enregistrement : l'aperçu du texte propre avant toute mise en forme.
    /// Nil si la transcription n'est pas chargée.
    func rulesPreview(for recordingID: UUID) -> FormattedTranscript? {
        guard let transcript = library.cachedRawTranscript(for: recordingID) else { return nil }
        let review = library.cachedReview(for: recordingID)
        let options = services.options()
        let key = CacheKey(revision: 0, transcriptCreatedAt: transcript.createdAt, review: review, options: options)
        if let entry = previewCache[recordingID], entry.key == key { return entry.value }
        var cache = previewTurnCaches.removeValue(forKey: recordingID) ?? FormattingCache()
        let value = cache.rulesOnly(transcript: transcript, review: review, options: options, createdAt: .now)
        previewTurnCaches[recordingID] = cache
        previewCache[recordingID] = CacheEntry(key: key, value: value)
        return value
    }

    /// Texte propre (paragraphes, noms des speakers) de la mise en forme réconciliée, ou des règles fixes seules
    /// s'il n'y en a pas encore.
    func cleanText(for recordingID: UUID) -> String? {
        guard let recording = library.recording(recordingID),
              let transcript = library.cachedRawTranscript(for: recordingID),
              let formatted = formatted(for: recordingID) ?? rulesPreview(for: recordingID)
        else { return nil }
        return FormattingRenderer.cleanText(
            formatted, transcript: transcript, speakers: recording.speakers,
            review: library.cachedReview(for: recordingID)
        )
    }

    /// Texte brut relu (propositions en vigueur appliquées), sans mise en forme.
    func reviewedText(for recordingID: UUID) -> String? {
        guard let recording = library.recording(recordingID),
              let transcript = library.cachedRawTranscript(for: recordingID)
        else { return nil }
        return FormattingRenderer.reviewedText(
            transcript: transcript, review: library.cachedReview(for: recordingID), speakers: recording.speakers
        )
    }

    /// La transcription brute a changé (nouvelle transcription) : la mise en forme ne vaut plus, elle est archivée.
    func transcriptDidChange(_ recordingID: UUID) {
        cancel(recordingID)
        forget(recordingID)
        store.archive(for: recordingID)
        missing.insert(recordingID)
    }

    /// L'enregistrement part à la Corbeille : la mise en forme en cours s'arrête (plus aucun bloc envoyé au LLM)
    /// et tout ce qui le concerne est oublié.
    func recordingRemoved(_ recordingID: UUID) {
        cancel(recordingID)
        forget(recordingID)
        missing.remove(recordingID)
        revisions[recordingID] = nil
        lastOperations[recordingID] = nil
        saveErrors[recordingID] = nil
    }

    private func remember(_ formatted: FormattedTranscript, for recordingID: UUID) {
        saved[recordingID] = formatted
        missing.remove(recordingID)
        revisions[recordingID, default: 0] += 1
        reconciledCache[recordingID] = nil
        turnCaches[recordingID]?.forgetReconciled()
    }

    private func forget(_ recordingID: UUID) {
        saved[recordingID] = nil
        revisions[recordingID, default: 0] += 1
        reconciledCache[recordingID] = nil
        previewCache[recordingID] = nil
        turnCaches[recordingID] = nil
        previewTurnCaches[recordingID] = nil
    }

    // MARK: - Lancement

    /// Met en forme la transcription actuelle avec la relecture actuelle et l'enregistre (remplace la précédente,
    /// qui ne contient aucune décision de l'utilisateur). Une mise en forme déjà en cours est annulée et relancée.
    func start(_ recordingID: UUID) {
        launch(recordingID, operation: .start, previous: nil)
    }

    /// « Mettre à jour » : garde les tours encore ponctués et ne renvoie au LLM que ceux à mettre à jour ou sans
    /// ponctuation. Si les options ont changé depuis, tout est refait.
    func update(_ recordingID: UUID) {
        launch(recordingID, operation: .update, previous: saved[recordingID])
    }

    /// « Réessayer » après un échec : la même opération que celle qui a échoué ; sans trace, une mise à jour dès
    /// qu'une mise en forme existe (les tours déjà ponctués ne sont pas repayés), sinon une mise en forme complète.
    func retry(_ recordingID: UUID) {
        switch lastOperations[recordingID] ?? (saved[recordingID] == nil ? .start : .update) {
        case .start: start(recordingID)
        case .update: update(recordingID)
        }
    }

    private func launch(_ recordingID: UUID, operation: Operation, previous: FormattedTranscript?) {
        guard library.recording(recordingID) != nil else { return }
        tasks[recordingID]?.cancel()
        tasks[recordingID] = nil
        tokens[recordingID] = nil
        lastOperations[recordingID] = operation

        let model = selectedModel
        let options = services.options()
        // Présence de la clé sans lire sa valeur (ou Apple Intelligence prête) ; la valeur est lue au début de la
        // tâche, hors du thread principal.
        let readiness = services.readiness(of: model)
        let services = services
        let token = UUID()
        tokens[recordingID] = token
        states[recordingID] = .running(fraction: nil)
        tasks[recordingID] = Task { [weak self] in
            var client: (any LLMClient)?
            var keyIssue: String?
            if readiness.isReady {
                do {
                    if let apiKey = try await services.loadKey(for: model) {
                        client = services.makeClient(model, apiKey)
                    } else {
                        keyIssue = LLMError.missingAPIKey(model.provider).localizedDescription
                    }
                } catch {
                    if FormattingEngine.isCancellation(error) {
                        self?.finish(recordingID, token: token, error: error)
                        return
                    }
                    keyIssue = error.localizedDescription
                }
            } else {
                keyIssue = readiness.message
            }
            await self?.run(recordingID, token: token, client: client, keyIssue: keyIssue, options: options, previous: previous)
        }
    }

    func cancel(_ recordingID: UUID) {
        tasks[recordingID]?.cancel()
        tasks[recordingID] = nil
        tokens[recordingID] = nil
        states[recordingID] = nil
    }

    private func run(
        _ recordingID: UUID,
        token: UUID,
        client: (any LLMClient)?,
        keyIssue: String?,
        options: FormattingOptions,
        previous: FormattedTranscript?
    ) async {
        guard let transcript = await library.loadRawTranscript(for: recordingID) else {
            finish(recordingID, token: token, error: FormattingError.noTranscript)
            return
        }
        guard transcript.wordCount > 0 else {
            finish(recordingID, token: token, error: FormattingError.emptyTranscript)
            return
        }
        let review = await library.loadReview(for: recordingID)
        guard tokens[recordingID] == token else { return }

        var engine = FormattingEngine(client: client, options: options)
        engine.retryDelay = services.retryDelay
        var formatted: FormattedTranscript
        do {
            formatted = try await engine.format(
                transcript: transcript,
                review: review,
                previous: previous,
                progress: { @MainActor [weak self] fraction in
                    guard let self, self.tokens[recordingID] == token else { return }
                    self.states[recordingID] = .running(fraction: fraction)
                },
                // Entre deux blocs : mise en forme remplacée, annulée ou enregistrement à la Corbeille → arrêt,
                // sans payer le LLM pour rien.
                shouldContinue: { @MainActor [weak self] in
                    guard let self else { return false }
                    return self.tokens[recordingID] == token && self.library.recording(recordingID) != nil
                }
            )
        } catch {
            finish(recordingID, token: token, error: error)
            return
        }
        if client == nil, formatted.unpunctuatedTurnCount > 0 { formatted.llmIssue = keyIssue }

        // Enregistrement supprimé ou transcription changée pendant la mise en forme : résultat ignoré.
        guard tokens[recordingID] == token else { return }
        guard library.recording(recordingID) != nil,
              let current = await library.loadRawTranscript(for: recordingID),
              formatted.matches(current)
        else {
            finish(recordingID, token: token, error: nil)
            return
        }
        guard tokens[recordingID] == token else { return }
        await services.beforeSave(recordingID)
        do {
            try await store.save(formatted, for: recordingID)
        } catch {
            // Annulée ou remplacée pendant l'écriture : son échec ne concerne plus personne.
            guard tokens[recordingID] == token else { return }
            let message = String(localized: "Impossible d'enregistrer la mise en forme : \(error.localizedDescription)")
            saveErrors[recordingID] = message
            finish(recordingID, token: token, error: FormattingError.saveFailed(message))
            return
        }
        guard tokens[recordingID] == token else {
            // Annulée (ou remplacée, ou transcription changée) pendant l'écriture : ce fichier ne doit pas
            // réapparaître au prochain chargement.
            await discardUnwantedWrite(recordingID)
            return
        }
        saveErrors[recordingID] = nil
        if library.recording(recordingID) != nil { remember(formatted, for: recordingID) }
        finish(recordingID, token: token, error: nil)
    }

    /// Une mise en forme annulée a quand même été écrite : elle est archivée (rien n'est perdu, mais elle ne revient
    /// pas), et celle qui est affichée, s'il y en a une, est réécrite à sa place. Une mise en forme relancée
    /// entre-temps écrira la sienne.
    private func discardUnwantedWrite(_ recordingID: UUID) async {
        guard library.recording(recordingID) != nil else { return }
        store.archive(for: recordingID)
        if let shown = saved[recordingID] {
            try? await store.save(shown, for: recordingID)
        } else if tokens[recordingID] == nil {
            missing.insert(recordingID)
        }
    }

    private func finish(_ recordingID: UUID, token: UUID, error: Error?) {
        guard tokens[recordingID] == token else { return }
        tasks[recordingID] = nil
        tokens[recordingID] = nil
        if let error, !FormattingEngine.isCancellation(error) {
            states[recordingID] = .failed(error.localizedDescription)
        } else {
            states[recordingID] = nil
        }
    }

    // MARK: - Cache

    private struct CacheKey: Equatable {
        var revision: Int
        var transcriptCreatedAt: Date
        var review: Review?
        var options: FormattingOptions
    }

    private struct CacheEntry {
        var key: CacheKey
        var value: FormattedTranscript?
    }
}
