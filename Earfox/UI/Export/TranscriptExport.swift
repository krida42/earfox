import AppKit
import Observation

/// Ce que l'interface exporte ou copie, à partir de ce qui est en mémoire (transcription, relecture, mise en forme).
enum TranscriptExport {
    /// Clés des choix de la feuille d'export, gardés d'une fois à l'autre.
    static let formatKey = "export.format"
    static let timestampsKey = "export.includeTimestamps"
    static let speakerNamesKey = "export.speakerNamesInSubtitles"

    /// Les données d'un enregistrement transcrit, ou nil s'il n'a pas de transcription chargée.
    static func source(for recordingID: UUID, store: LibraryStore, formatter: FormattingCoordinator) -> ExportSource? {
        guard let recording = store.recording(recordingID),
              let transcript = store.cachedRawTranscript(for: recordingID)
        else { return nil }
        return ExportSource(
            recording: recording,
            transcript: transcript,
            review: store.cachedReview(for: recordingID),
            formatted: formatter.formatted(for: recordingID)
        )
    }

    /// Vrai si l'enregistrement a une transcription à exporter, chargée en mémoire.
    static func canExport(_ recordingID: UUID?, store: LibraryStore) -> Bool {
        guard let recordingID, let recording = store.recording(recordingID), recording.status != .transcribing else { return false }
        return store.cachedRawTranscript(for: recordingID) != nil
    }

    /// Commandes ⌘E et ⇧⌘C actives : fenêtre ouverte, transcription de l'enregistrement choisi affichée. Ne lit
    /// que des valeurs observées (le cache des transcriptions ne l'est pas) : le menu se met à jour dès qu'elle
    /// apparaît.
    static func canExportSelection(_ appState: AppState, store: LibraryStore) -> Bool {
        guard appState.mainWindowCount > 0, let id = appState.selection, appState.shownTranscriptID == id else { return false }
        return canExport(id, store: store)
    }

    /// Options d'export gardées (horodatages, noms dans les sous-titres) ; règles fixes des réglages actuels.
    static func options(defaults: UserDefaults) -> ExportOptions {
        ExportOptions(
            includeTimestamps: defaults.object(forKey: timestampsKey) as? Bool ?? true,
            speakerNamesInSubtitles: defaults.object(forKey: speakerNamesKey) as? Bool ?? true,
            formattingOptions: FormattingSettings.options
        )
    }

    /// Texte de la version affichée (Brut, Relu ou Propre), en texte simple, calculé hors du fil principal (une
    /// transcription de trois heures prend son temps). Propre sans mise en forme : l'aperçu des règles fixes, comme
    /// à l'écran.
    @concurrent
    nonisolated static func displayedText(_ source: ExportSource, mode: TranscriptViewMode, options: ExportOptions) async -> String? {
        try? TranscriptExporter.export(.plainText, version: mode.exportVersion, options: options, source: source).text
    }

    /// Met le texte dans le presse-papiers.
    static func copy(_ text: String, to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// ⇧⌘C : copie la version affichée de l'enregistrement sélectionné (texte calculé hors du fil principal).
    /// Faux s'il n'y a rien à copier.
    @discardableResult
    static func copyDisplayedText(
        of recordingID: UUID?,
        mode: TranscriptViewMode,
        store: LibraryStore,
        formatter: FormattingCoordinator,
        defaults: UserDefaults = .standard,
        pasteboard: NSPasteboard = .general
    ) async -> Bool {
        guard let recordingID, canExport(recordingID, store: store),
              let source = source(for: recordingID, store: store, formatter: formatter)
        else { return false }
        guard let text = await displayedText(source, mode: mode, options: options(defaults: defaults)), !text.isEmpty
        else { return false }
        copy(text, to: pasteboard)
        return true
    }

    /// Les premières lignes d'un texte exporté, « … » s'il y en a d'autres ; au plus `maxCharacters` caractères
    /// (une longue réplique tient sur une seule ligne). Ne parcourt que le début du texte.
    nonisolated static func preview(of text: String, maxLines: Int, maxCharacters: Int) -> String {
        let lines = text.split(separator: "\n", maxSplits: maxLines, omittingEmptySubsequences: false)
        var shown = lines.prefix(maxLines).joined(separator: "\n")
        var truncated = lines.count > maxLines
        if shown.count > maxCharacters {
            shown = String(shown.prefix(maxCharacters))
            truncated = true
        }
        return truncated ? shown + "\n…" : shown
    }
}

/// Feuille d'export : format, version, options, aperçu ; le fichier est recalculé à chaque choix, hors du fil
/// principal (`isComputing` pendant le calcul ; « Copier » et « Enregistrer… » attendent le résultat).
@Observable
final class ExportSheetModel: Identifiable {
    /// Lignes montrées dans l'aperçu.
    nonisolated static let previewLineCount = 12
    /// Caractères montrés dans l'aperçu, au plus.
    nonisolated static let previewCharacterLimit = 2_000

    let source: ExportSource
    /// Versions proposées, de la moins à la plus avancée (Propre toujours : règles fixes seules sans mise en forme).
    let versions: [ExportVersion]

    var format: ExportFormat {
        didSet {
            defaults.set(format.rawValue, forKey: TranscriptExport.formatKey)
            refresh()
        }
    }
    var version: ExportVersion { didSet { refresh() } }
    var includeTimestamps: Bool {
        didSet {
            defaults.set(includeTimestamps, forKey: TranscriptExport.timestampsKey)
            refresh()
        }
    }
    var speakerNamesInSubtitles: Bool {
        didSet {
            defaults.set(speakerNamesInSubtitles, forKey: TranscriptExport.speakerNamesKey)
            refresh()
        }
    }

    /// Le fichier tel qu'il sera copié ou enregistré ; nil pendant le calcul ou si l'export a échoué
    /// (`errorMessage`).
    private(set) var file: ExportedFile?
    /// Les premières lignes du fichier (`TranscriptExport.preview`), calculées avec lui.
    private(set) var preview = ""
    private(set) var errorMessage: String?
    /// Le fichier est en cours de calcul.
    private(set) var isComputing = false

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var computation: Task<Void, Never>?
    /// Seul le dernier calcul lancé compte.
    @ObservationIgnored private var generation = 0

    /// `version` : celle de départ, en général celle de la vue affichée ; par défaut, la vue gardée dans
    /// `defaults` (`TranscriptViewMode`). Une version indisponible (Relu sans relecture) donne la précédente.
    init(source: ExportSource, version: ExportVersion? = nil, defaults: UserDefaults = .standard) {
        self.source = source
        self.defaults = defaults
        let versions = TranscriptExporter.availableVersions(for: source)
        self.versions = versions
        let wanted = version ?? TranscriptViewMode.stored(in: defaults).exportVersion
        self.version = versions.last { $0 <= wanted } ?? .raw
        format = defaults.string(forKey: TranscriptExport.formatKey).flatMap(ExportFormat.init(rawValue:)) ?? .plainText
        let options = TranscriptExport.options(defaults: defaults)
        includeTimestamps = options.includeTimestamps
        speakerNamesInSubtitles = options.speakerNamesInSubtitles
        refresh()
    }

    isolated deinit {
        computation?.cancel()
    }

    var options: ExportOptions {
        var options = TranscriptExport.options(defaults: defaults)
        options.includeTimestamps = includeTimestamps
        options.speakerNamesInSubtitles = speakerNamesInSubtitles
        return options
    }

    /// Option « horodatages » : texte et Markdown seulement.
    var showsTimestampsOption: Bool { format == .plainText || format == .markdown }
    /// Option « noms des speakers » : sous-titres seulement.
    var showsSpeakerNamesOption: Bool { format.isSubtitles }
    /// Le choix de la version n'a de sens que s'il y en a plusieurs.
    var showsVersionPicker: Bool { versions.count > 1 }
    /// « Copier » et « Enregistrer… » sont actifs.
    var canExport: Bool { !isComputing && file?.text.isEmpty == false }

    /// Propre sans mise en forme enregistrée : les règles fixes seules (sans la ponctuation du modèle).
    var isCleanWithoutFormatting: Bool { version == .clean && source.formatted == nil }

    func copy(to pasteboard: NSPasteboard = .general) -> Bool {
        guard canExport, let file else { return false }
        TranscriptExport.copy(file.text, to: pasteboard)
        return true
    }

    /// Attend la fin du calcul en cours.
    func waitUntilComputed() async {
        while let computation {
            await computation.value
            if !isComputing { return }
        }
    }

    private func refresh() {
        computation?.cancel()
        generation += 1
        let current = generation
        isComputing = true
        let format = format
        let version = version
        let options = options
        let source = source
        computation = Task { [weak self] in
            let outcome = await Self.compute(format, version: version, options: options, source: source)
            guard let self, self.generation == current else { return }
            switch outcome {
            case .success(let result):
                self.file = result.file
                self.preview = result.preview
                self.errorMessage = nil
            case .failure(let error):
                self.file = nil
                self.preview = ""
                self.errorMessage = error.localizedDescription
            }
            self.isComputing = false
            self.computation = nil
        }
    }

    nonisolated private struct Computed: Sendable {
        var file: ExportedFile
        var preview: String
    }

    /// Le fichier et son aperçu, hors du fil principal.
    @concurrent
    nonisolated private static func compute(
        _ format: ExportFormat,
        version: ExportVersion,
        options: ExportOptions,
        source: ExportSource
    ) async -> Result<Computed, any Error> {
        do {
            let file = try TranscriptExporter.export(format, version: version, options: options, source: source)
            let preview = TranscriptExport.preview(of: file.text, maxLines: previewLineCount, maxCharacters: previewCharacterLimit)
            return .success(Computed(file: file, preview: preview))
        } catch {
            return .failure(error)
        }
    }
}

extension ExportFormat {
    /// Nom dans le menu de la feuille d'export.
    var menuTitle: String {
        switch self {
        case .plainText: String(localized: "Texte")
        case .markdown: String(localized: "Markdown")
        case .srt: String(localized: "Sous-titres SRT")
        case .vtt: String(localized: "Sous-titres VTT")
        case .json: String(localized: "JSON")
        }
    }

    var systemImage: String {
        switch self {
        case .plainText: "doc.plaintext"
        case .markdown: "text.badge.star"
        case .srt, .vtt: "captions.bubble"
        case .json: "curlybraces"
        }
    }
}
