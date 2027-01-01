import AppKit
import Observation

/// État d'interface partagé entre la fenêtre et les commandes de menu.
@Observable
final class AppState {
    /// Enregistrement sélectionné dans la barre latérale.
    var selection: UUID? {
        didSet {
            if selection != oldValue {
                closeReviewItem()
                toast = nil
            }
        }
    }
    /// Panneau de droite (à vérifier, contexte, glossaire).
    var isInspectorPresented = false

    /// Nombre de fenêtres principales ouvertes (mis à jour par `ContentView`).
    var mainWindowCount = 0
    /// Fenêtre principale (posée par `ContentView`), pour la ramener au premier plan depuis la barre des menus.
    @ObservationIgnored weak var mainWindow: NSWindow?
    /// Incrémenté par la commande ⌘O : la fenêtre principale active ouvre le sélecteur d'import.
    var importRequest = 0
    /// ⌘O alors qu'aucune fenêtre n'était ouverte : la prochaine fenêtre ouvre le sélecteur à son apparition.
    var hasPendingImport = false

    /// Réglages d'interface gardés d'un lancement à l'autre (la vue choisie).
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        transcriptViewMode = TranscriptViewMode.stored(in: defaults)
    }

    // MARK: - Vue de la transcription

    /// Brut, Relu ou Propre ; gardée d'un lancement à l'autre. Les cartes de relecture ne s'ouvrent qu'en vue Relu.
    var transcriptViewMode: TranscriptViewMode {
        didSet {
            guard transcriptViewMode != oldValue else { return }
            transcriptViewMode.store(in: defaults)
            if transcriptViewMode != .reviewed { closeReviewItem() }
        }
    }

    // MARK: - Export

    /// Incrémenté par ⌘E (menu Fichier) : la transcription affichée ouvre la feuille d'export.
    var exportRequest = 0

    /// Enregistrement dont la transcription est chargée et affichée (posé par `TranscriptView`). Observé, au
    /// contraire du cache des transcriptions du store : ⌘E et ⇧⌘C s'activent dès qu'elle apparaît.
    private(set) var shownTranscriptID: UUID?

    /// La transcription de cet enregistrement est affichée.
    func transcriptShown(_ id: UUID) {
        if shownTranscriptID != id { shownTranscriptID = id }
    }

    /// Elle ne l'est plus (sans effet si une autre a pris sa place entre-temps).
    func transcriptHidden(_ id: UUID) {
        if shownTranscriptID == id { shownTranscriptID = nil }
    }

    // MARK: - Message passager

    /// Petit message en bas de la transcription (« Texte copié », « Ajouté au glossaire · Annuler »).
    private(set) var toast: Toast?

    func showToast(_ toast: Toast) { self.toast = toast }

    /// Masque le message s'il est toujours celui-ci (un plus récent reste affiché).
    func dismissToast(_ id: UUID? = nil) {
        guard let current = toast, id == nil || current.id == id else { return }
        toast = nil
    }

    // MARK: - Relecture

    /// Proposition de la relecture dont la carte est ouverte sous son paragraphe (une seule à la fois).
    private(set) var openReviewItemID: UUID?
    /// Dernière demande de défilement vers une proposition (inspecteur, ⌘↩) ; la transcription s'y rend.
    private(set) var reviewScrollRequest: ReviewScrollRequest?

    /// Ouvre la carte d'une proposition ; `scroll` fait défiler la transcription jusqu'à elle. Les cartes ne
    /// s'ouvrent qu'en vue Relu : la transcription y passe.
    func openReviewItem(_ item: ReviewItem, scroll: Bool) {
        if transcriptViewMode != .reviewed { transcriptViewMode = .reviewed }
        openReviewItemID = item.id
        if scroll {
            reviewScrollRequest = ReviewScrollRequest(
                segmentID: item.segmentID,
                serial: (reviewScrollRequest?.serial ?? 0) + 1
            )
        }
    }

    func closeReviewItem() {
        if openReviewItemID != nil { openReviewItemID = nil }
    }
}

/// Défilement demandé vers le tour de parole d'une proposition. `serial` distingue deux demandes identiques.
struct ReviewScrollRequest: Equatable {
    var segmentID: UUID
    var serial: Int
}

/// Message passager : un texte et, au besoin, une action (« Annuler »).
struct Toast: Identifiable, Equatable {
    let id = UUID()
    var message: String
    var systemImage: String
    var actionTitle: String?
    /// Exécutée au clic sur l'action ; le message disparaît ensuite.
    var action: (() -> Void)?

    static func == (lhs: Toast, rhs: Toast) -> Bool { lhs.id == rhs.id }

    /// « Ajouté au glossaire : Marc Hélou · Retirer du glossaire » après une décision qui a créé un terme.
    /// L'action retire le terme s'il n'a pas changé depuis, sinon seulement la forme ajoutée
    /// (`ReviewCoordinator.undoGlossaryAddition`).
    static func glossaryAddition(_ addition: GlossaryAddition, reviewer: ReviewCoordinator) -> Toast {
        Toast(
            message: String(localized: "Ajouté au glossaire : \(addition.term)"),
            systemImage: "character.book.closed",
            actionTitle: String(localized: "Retirer du glossaire"),
            action: { [reviewer] in reviewer.undoGlossaryAddition(addition) }
        )
    }
}
