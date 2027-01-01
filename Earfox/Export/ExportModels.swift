import Foundation
import UniformTypeIdentifiers

// Export (étape 4) : copie, TXT, Markdown, SRT, VTT et JSON, en version brute, relue ou propre. Sans interface.
//
// API PUBLIQUE (dossier Earfox/Export)
//
// - `TranscriptExporter.export(_:version:options:source:)` : le fichier exporté (`ExportedFile` : texte, données,
//   nom de fichier proposé, type, version réellement exportée).
// - `TranscriptExporter.availableVersions(for:)` / `defaultVersion(for:)` : versions disponibles et version par
//   défaut (la plus avancée).
// - `TranscriptExporter.fileName(title:format:)` : nom de fichier propre, sans caractère interdit.
// - `ExportFormat`, `ExportVersion`, `ExportOptions`, `ExportSource` (ce fichier).
// - `EarfoxExportDocument` (`ExportJSON.swift`) : le format JSON, documenté et versionné.
// - `SubtitleBuilder` (`SubtitleBuilder.swift`) : découpe en sous-titres, règles de durée et de longueur.

/// Format d'export.
nonisolated enum ExportFormat: String, CaseIterable, Codable, Sendable {
    /// Texte simple : la copie dans le presse-papiers et le fichier TXT.
    case plainText
    case markdown
    case srt
    case vtt
    case json

    var fileExtension: String {
        switch self {
        case .plainText: "txt"
        case .markdown: "md"
        case .srt: "srt"
        case .vtt: "vtt"
        case .json: "json"
        }
    }

    /// Type du fichier, pour le panneau d'enregistrement.
    var contentType: UTType {
        switch self {
        case .plainText: .plainText
        case .json: .json
        case .markdown, .srt, .vtt: UTType(filenameExtension: fileExtension, conformingTo: .plainText) ?? .plainText
        }
    }

    /// Nom affiché.
    var title: String {
        switch self {
        case .plainText: String(localized: "Texte")
        case .markdown: String(localized: "Markdown")
        case .srt: String(localized: "Sous-titres SRT")
        case .vtt: String(localized: "Sous-titres WebVTT")
        case .json: String(localized: "JSON")
        }
    }

    /// Vrai pour les sous-titres (SRT, VTT).
    var isSubtitles: Bool { self == .srt || self == .vtt }
}

/// Version du texte exportée, de la moins à la plus avancée.
nonisolated enum ExportVersion: String, CaseIterable, Codable, Comparable, Sendable {
    /// La transcription telle que sortie du moteur.
    case raw
    /// Avec les propositions de la relecture en vigueur.
    case reviewed
    /// Mise en forme : sans « euh », avec ponctuation et paragraphes (posée sur le texte relu).
    case clean

    var title: String {
        switch self {
        case .raw: String(localized: "Brute")
        case .reviewed: String(localized: "Relue")
        case .clean: String(localized: "Propre")
        }
    }

    private var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }

    static func < (lhs: ExportVersion, rhs: ExportVersion) -> Bool { lhs.rank < rhs.rank }
}

/// Options d'export.
nonisolated struct ExportOptions: Hashable, Sendable {
    /// Texte et Markdown : heure de début de chaque tour (« Julie (0:05) : … »).
    var includeTimestamps: Bool
    /// SRT et VTT : nom du speaker (« Julie : » en SRT, `<v Julie>` en VTT).
    var speakerNamesInSubtitles: Bool
    /// Langue des dates, durées et noms de langue du Markdown.
    var locale: Locale
    /// Fuseau de la date du Markdown.
    var timeZone: TimeZone
    /// Règles fixes de la version propre quand il n'y a pas de mise en forme (`formatted.json`).
    var formattingOptions: FormattingOptions

    init(
        includeTimestamps: Bool = true,
        speakerNamesInSubtitles: Bool = true,
        locale: Locale = .autoupdatingCurrent,
        timeZone: TimeZone = .autoupdatingCurrent,
        formattingOptions: FormattingOptions = FormattingOptions()
    ) {
        self.includeTimestamps = includeTimestamps
        self.speakerNamesInSubtitles = speakerNamesInSubtitles
        self.locale = locale
        self.timeZone = timeZone
        self.formattingOptions = formattingOptions
    }
}

/// Les données à exporter.
nonisolated struct ExportSource: Sendable {
    var recording: Recording
    /// La transcription brute.
    var transcript: Transcript
    /// La relecture ; ignorée si elle porte sur une autre version de la transcription.
    var review: Review?
    /// La mise en forme (`formatted.json`), telle qu'enregistrée ou déjà réconciliée. Nil si elle n'a pas été faite :
    /// la version propre reste possible, avec les règles fixes seules.
    var formatted: FormattedTranscript?

    init(recording: Recording, transcript: Transcript, review: Review? = nil, formatted: FormattedTranscript? = nil) {
        self.recording = recording
        self.transcript = transcript
        self.review = review
        self.formatted = formatted
    }
}

/// Un fichier exporté.
nonisolated struct ExportedFile: Hashable, Sendable {
    var format: ExportFormat
    /// Version réellement exportée : « relue » demandée sans relecture valable donne la version brute.
    var version: ExportVersion
    /// Contenu, UTF-8. Pour la copie, `ExportFormat.plainText`.
    var text: String
    /// Nom de fichier proposé, par exemple « Point produit avec Julie.srt ».
    var fileName: String

    var data: Data { Data(text.utf8) }
    var contentType: UTType { format.contentType }
}
