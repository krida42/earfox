import Foundation

/// Lit la bibliothèque d'Earfox sans jamais y écrire. Rien n'est gardé en mémoire : l'app peut modifier un
/// enregistrement entre deux appels.
nonisolated struct LibraryReader: Sendable {
    let rootURL: URL

    /// Version de `transcript.raw.json` et de `review.json` que ce programme sait lire.
    static let supportedFormatVersion = 1

    /// Les enregistrements, du plus récent au plus ancien. `unreadable` : dossiers dont le `recording.json` est
    /// illisible, pour qu'aucun ne disparaisse sans le dire. Un dossier sans `recording.json` est une capture en
    /// cours : comme l'app, on l'ignore.
    func recordings() throws -> (recordings: [Recording], unreadable: Int) {
        let folders: [URL]
        do {
            folders = try FileManager.default.contentsOfDirectory(
                at: rootURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            )
        } catch {
            throw ReadError.noLibrary
        }
        var recordings: [Recording] = []
        var unreadable = 0
        for folder in folders {
            guard let id = UUID(uuidString: folder.lastPathComponent), isRecorded(id) else { continue }
            // Le dossier fait foi : c'est par lui que les autres outils retrouvent l'enregistrement.
            if let recording = try? decode(Recording.self, from: "recording.json", of: id), recording.id == id {
                recordings.append(recording)
            } else {
                unreadable += 1
            }
        }
        return (recordings.sorted { ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString) }, unreadable)
    }

    func recording(_ id: UUID) throws -> Recording {
        guard isRecorded(id) else { throw ReadError.unknownRecording }
        guard let recording = try? decode(Recording.self, from: "recording.json", of: id) else {
            throw ReadError.unreadable("recording.json")
        }
        return recording
    }

    private func isRecorded(_ id: UUID) -> Bool {
        FileManager.default.fileExists(atPath: folderURL(id).appending(path: "recording.json").path)
    }

    func hasTranscript(_ id: UUID) -> Bool {
        FileManager.default.fileExists(atPath: folderURL(id).appending(path: "transcript.raw.json").path)
    }

    /// La transcription, avec sa relecture si elle porte bien sur cette version.
    func transcript(of recording: Recording) throws -> ReadableTranscript {
        guard hasTranscript(recording.id) else { throw ReadError.notTranscribed }
        let transcript = try decodeVersioned(Transcript.self, from: "transcript.raw.json", of: recording.id)

        var review: Review?
        var note: String?
        if FileManager.default.fileExists(atPath: folderURL(recording.id).appending(path: "review.json").path) {
            do {
                let candidate = try decodeVersioned(Review.self, from: "review.json", of: recording.id)
                if candidate.matches(transcript) {
                    review = candidate
                } else {
                    note = "its review is for an older version of the transcript and was ignored"
                }
            } catch {
                // La transcription brute reste lisible sans sa relecture.
                note = "its review could not be used (\(error.localizedDescription))"
            }
        }
        return ReadableTranscript(recording: recording, transcript: transcript, review: review, reviewNote: note)
    }

    // MARK: - Fichiers

    /// Toujours bâti à partir d'un UUID : aucun identifiant ne peut désigner un dossier hors de la bibliothèque.
    private func folderURL(_ id: UUID) -> URL {
        rootURL.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    private func decode<T: Decodable>(_ type: T.Type, from name: String, of id: UUID) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: Data(contentsOf: folderURL(id).appending(path: name)))
    }

    private struct Header: Decodable { var formatVersion: Int }

    /// Lit la version avant le reste : un format plus récent est refusé, jamais lu à moitié.
    private func decodeVersioned<T: Decodable>(_ type: T.Type, from name: String, of id: UUID) throws -> T {
        guard let header = try? decode(Header.self, from: name, of: id) else { throw ReadError.unreadable(name) }
        guard header.formatVersion == Self.supportedFormatVersion else { throw ReadError.newerFormat(name) }
        do { return try decode(type, from: name, of: id) } catch { throw ReadError.unreadable(name) }
    }
}

/// Erreurs rendues au modèle du client : en anglais, comme les outils.
nonisolated enum ReadError: LocalizedError {
    case noLibrary
    case unknownRecording
    case notTranscribed
    case unreadable(String)
    case newerFormat(String)
    case invalidArgument(String)

    var errorDescription: String? {
        switch self {
        case .noLibrary: "No Earfox library was found on this Mac. Open Earfox and record or import something first."
        case .unknownRecording: "No recording has this id. Use list_recordings to get valid ids."
        case .notTranscribed: "This recording has no transcript yet. It can be transcribed in Earfox."
        case .unreadable(let file): "\(file) could not be read."
        case .newerFormat(let file): "\(file) uses a format this version of earfox-mcp does not know. Update Earfox."
        case .invalidArgument(let message): message
        }
    }
}
