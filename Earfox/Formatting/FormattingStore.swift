import Foundation

/// `formatted.json`, dans le dossier de chaque enregistrement (`LibraryStore.folderURL(for:)`).
///
/// API :
/// - `load(for:transcript:)` : lit le fichier hors du thread principal. S'il porte sur une autre version de la
///   transcription brute (retranscrite depuis) ou s'il est illisible, il est archivé et nil est renvoyé.
/// - `save(_:for:)` : écriture atomique, hors du thread principal (le fichier peut peser quelques Mo).
/// - `archive(for:)` : met le fichier de côté (`formatted-<date>.json`) ; à appeler quand la transcription brute
///   change. Rien n'est jamais supprimé.
final class FormattingStore {
    static let fileName = "formatted.json"

    private let library: LibraryStore

    init(library: LibraryStore) {
        self.library = library
    }

    func fileURL(for id: UUID) -> URL {
        library.folderURL(for: id).appending(path: Self.fileName)
    }

    func hasFile(for id: UUID) -> Bool {
        FileManager.default.fileExists(atPath: fileURL(for: id).path)
    }

    /// La mise en forme enregistrée pour cette version de la transcription, ou nil. Une mise en forme d'une autre
    /// version, ou illisible, est archivée.
    func load(for id: UUID, transcript: Transcript) async -> FormattedTranscript? {
        let url = fileURL(for: id)
        let outcome = await Self.read(url)
        switch outcome {
        case .missing:
            return nil
        case .unreadable:
            archive(for: id)
            return nil
        case .loaded(let formatted):
            guard formatted.matches(transcript) else {
                archive(for: id)
                return nil
            }
            return formatted
        }
    }

    /// Enregistre la mise en forme (écriture atomique). Sans effet si l'enregistrement n'existe plus.
    func save(_ formatted: FormattedTranscript, for id: UUID) async throws {
        guard library.recording(id) != nil else { return }
        try await Self.write(formatted, to: fileURL(for: id))
    }

    /// Met `formatted.json` de côté (`formatted-<date>.json`), s'il existe.
    func archive(for id: UUID) {
        let url = fileURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let folder = library.folderURL(for: id)
        let stamp = ISO8601DateFormatter().string(from: .now).replacingOccurrences(of: ":", with: "-")
        var archive = folder.appending(path: "formatted-\(stamp).json")
        // Deux archivages dans la même seconde : un suffixe évite d'écraser le précédent.
        if FileManager.default.fileExists(atPath: archive.path) {
            archive = folder.appending(path: "formatted-\(stamp)-\(UUID().uuidString.prefix(8)).json")
        }
        try? FileManager.default.moveItem(at: url, to: archive)
    }

    /// Fichiers `formatted-<date>.json` archivés pour cet enregistrement.
    func archivedFiles(for id: UUID) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: library.folderURL(for: id), includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.lastPathComponent.hasPrefix("formatted-") }
    }

    // MARK: - Disque

    nonisolated private enum ReadOutcome: Sendable {
        case missing
        case unreadable
        case loaded(FormattedTranscript)
    }

    @concurrent
    nonisolated private static func read(_ url: URL) async -> ReadOutcome {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard let data = try? Data(contentsOf: url) else { return .unreadable }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let formatted = try? decoder.decode(FormattedTranscript.self, from: data) else { return .unreadable }
        return .loaded(formatted)
    }

    @concurrent
    nonisolated private static func write(_ formatted: FormattedTranscript, to url: URL) async throws {
        let encoder = JSONEncoder()
        // Dates à la seconde, comme `transcript.raw.json` : `transcriptCreatedAt` se compare à la seconde près.
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(formatted)
        try data.write(to: url, options: .atomic)
    }
}
