import Foundation
import os

/// Transcription + diarisation en ligne avec ElevenLabs Scribe.
/// Doc : POST https://api.elevenlabs.io/v1/speech-to-text (multipart/form-data, en-tête xi-api-key).
actor ElevenLabsScribeEngine: TranscriptionEngine {
    nonisolated let id = EngineRegistry.scribeID
    nonisolated let displayName = "ElevenLabs Scribe v3"

    static let modelID = "scribe_v3"
    static let endpoint = URL(string: "https://api.elevenlabs.io/v1/speech-to-text")!

    private let apiKey: String
    private let session: URLSession

    init(apiKey: String, session: URLSession = .shared) {
        self.apiKey = apiKey
        self.session = session
    }

    func transcribe(
        audioURL: URL,
        options: TranscriptionOptions,
        progress: @escaping @Sendable (TranscriptionProgress) -> Void
    ) async throws -> Transcript {
        progress(TranscriptionProgress(.preparing))
        let fields = Self.formFields(options: options)
        let boundary = "earfox-\(UUID().uuidString)"
        let bodyURL = try MultipartBody.write(
            fields: fields,
            fileField: "file",
            fileURL: audioURL,
            boundary: boundary
        )
        defer { try? FileManager.default.removeItem(at: bodyURL) }
        try Task.checkCancellation()

        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // Le service ne renvoie rien tant qu'il transcrit : délai d'inactivité long pour les fichiers de plusieurs heures.
        request.timeoutInterval = 60 * 60

        progress(TranscriptionProgress(.uploading, fraction: 0))
        // Le délégué est appelé des milliers de fois pendant un gros envoi : on ne publie qu'au-delà
        // de 1 % de changement ou toutes les 150 ms, pour ne pas inonder le thread principal.
        let throttle = ProgressThrottle(minStep: 0.01, minInterval: 0.15)
        let delegate = UploadProgressDelegate { sent, expected in
            guard expected > 0 else { return }
            if sent >= expected {
                if throttle.finish() { progress(TranscriptionProgress(.transcribing)) }
            } else if let fraction = throttle.accept(Double(sent) / Double(expected)) {
                progress(TranscriptionProgress(.uploading, fraction: fraction))
            }
        }

        let (data, response) = try await session.upload(for: request, fromFile: bodyURL, delegate: delegate)
        guard let http = response as? HTTPURLResponse else {
            throw TranscriptionError.invalidResponse(String(localized: "pas de réponse HTTP"))
        }
        guard (200..<300).contains(http.statusCode) else {
            // Le service peut recopier la clé dans sa réponse : jamais dans un message affiché ou enregistré.
            throw Self.error(status: http.statusCode, body: data).redacting(apiKey: apiKey)
        }

        progress(TranscriptionProgress(.finishing))
        return try Self.parse(data, engineID: id, engineName: displayName)
    }

    // MARK: - Requête

    static func formFields(options: TranscriptionOptions) -> [(name: String, value: String)] {
        var fields: [(String, String)] = [
            ("model_id", modelID),
            ("diarize", "true"),
            ("tag_audio_events", "true"),
            ("timestamps_granularity", "word"),
        ]
        if let language = options.languageCode, !language.isEmpty {
            fields.append(("language_code", language))
        }
        if let speakers = options.expectedSpeakers, speakers > 0 {
            fields.append(("num_speakers", String(min(speakers, 32))))
        }
        // Liste en multipart : un champ répété par terme. Limites du service : 1000 termes, 50 caractères, 5 mots.
        let forbidden = CharacterSet(charactersIn: "<>{}[]\\")
        let keyterms = options.keyterms
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.count <= 50 && $0.split(separator: " ").count <= 5 }
            .filter { $0.rangeOfCharacter(from: forbidden) == nil }
        for term in keyterms.prefix(1000) {
            fields.append(("keyterms", term))
        }
        return fields
    }

    // MARK: - Réponse

    nonisolated struct Response: Decodable {
        var languageCode: String?
        var languageProbability: Double?
        var text: String?
        var words: [Word]

        enum CodingKeys: String, CodingKey {
            case languageCode = "language_code"
            case languageProbability = "language_probability"
            case text
            case words
        }
    }

    nonisolated struct Word: Decodable {
        var text: String
        var type: String
        var start: Double?
        var end: Double?
        var speakerID: String?
        var logprob: Double?

        enum CodingKeys: String, CodingKey {
            case text, type, start, end, logprob
            case speakerID = "speaker_id"
        }
    }

    static func parse(_ data: Data, engineID: String, engineName: String) throws -> Transcript {
        let response: Response
        do {
            response = try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw TranscriptionError.invalidResponse(error.localizedDescription)
        }

        var labeled: [TranscriptBuilder.LabeledWord] = []
        labeled.reserveCapacity(response.words.count)
        var lastEnd: Double = 0
        for word in response.words {
            let kind: TranscriptWord.Kind
            switch word.type {
            case "word": kind = .word
            case "audio_event": kind = .audioEvent
            default: continue // "spacing" et types inconnus
            }
            let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let start = word.start ?? lastEnd
            let end = max(word.end ?? start, start)
            lastEnd = end
            let confidence = word.logprob.map { min(1, max(0, exp($0))) }
            labeled.append(TranscriptBuilder.LabeledWord(
                word: TranscriptWord(text: text, start: start, end: end, confidence: confidence, kind: kind),
                speaker: word.speakerID
            ))
        }

        return Transcript(
            engineID: engineID,
            engineName: engineName,
            languageCode: response.languageCode.map(isoLanguageCode),
            segments: TranscriptBuilder.makeSegments(from: labeled)
        )
    }

    /// "fra" → "fr", "eng" → "en" ; laisse les codes inconnus tels quels.
    static func isoLanguageCode(_ code: String) -> String {
        let lower = code.lowercased()
        if lower.count == 2 { return lower }
        return Locale.LanguageCode(lower).identifier(.alpha2) ?? lower
    }

    static func error(status: Int, body: Data) -> TranscriptionError {
        let message = serviceMessage(from: body)
        switch status {
        case 401:
            return .http(status: status, message: String(localized: "clé ElevenLabs refusée. Vérifie-la dans Réglages › Clés API."))
        case 402:
            return .http(status: status, message: message ?? String(localized: "crédits ElevenLabs insuffisants."))
        case 429:
            return .http(status: status, message: message ?? String(localized: "trop de requêtes, réessaie dans un instant."))
        default:
            let fallback = String(decoding: body.prefix(300), as: UTF8.self)
            return .http(status: status, message: message ?? fallback)
        }
    }

    /// Extrait le message d'erreur des formats renvoyés par ElevenLabs :
    /// `{"detail": "…"}`, `{"detail": {"message": "…"}}` ou `{"detail": [{"msg": "…"}]}` (422).
    static func serviceMessage(from body: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        let detail = object["detail"]
        if let text = detail as? String { return text }
        if let dict = detail as? [String: Any] {
            return (dict["message"] as? String) ?? (dict["status"] as? String)
        }
        if let list = detail as? [[String: Any]] {
            let messages = list.compactMap { item -> String? in
                guard let msg = item["msg"] as? String else { return nil }
                let location = (item["loc"] as? [Any])?.map { "\($0)" }.last
                return location.map { "\($0) : \(msg)" } ?? msg
            }
            return messages.isEmpty ? nil : messages.joined(separator: " · ")
        }
        return object["message"] as? String
    }
}

/// Filtre de mises à jour de progression, utilisable depuis n'importe quel thread.
nonisolated final class ProgressThrottle: Sendable {
    private struct State {
        var lastFraction = -1.0
        var lastTime = Date.distantPast
        var finished = false
    }

    private let minStep: Double
    private let minInterval: TimeInterval
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(minStep: Double, minInterval: TimeInterval) {
        self.minStep = minStep
        self.minInterval = minInterval
    }

    /// Renvoie la fraction à publier, ou nil s'il faut l'ignorer (trop proche de la précédente, ou en recul).
    func accept(_ fraction: Double) -> Double? {
        let clamped = min(max(fraction, 0), 1)
        let now = Date()
        return state.withLock { state in
            guard !state.finished, clamped > state.lastFraction else { return nil }
            guard clamped - state.lastFraction >= minStep || now.timeIntervalSince(state.lastTime) >= minInterval else { return nil }
            state.lastFraction = clamped
            state.lastTime = now
            return clamped
        }
    }

    /// Vrai la première fois seulement : l'envoi est terminé.
    func finish() -> Bool {
        state.withLock { state in
            defer { state.finished = true }
            return !state.finished
        }
    }
}

/// Suit la progression d'envoi d'un upload.
private nonisolated final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private let onProgress: @Sendable (Int64, Int64) -> Void

    init(onProgress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        onProgress(totalBytesSent, totalBytesExpectedToSend)
    }
}

/// Écrit un corps multipart/form-data dans un fichier temporaire, en copiant l'audio par blocs
/// (pas de chargement complet en mémoire).
nonisolated enum MultipartBody {
    /// Âge minimal d'un reste : une compression ou l'écriture d'un corps en cours modifie son fichier sans cesse.
    static let leftoverAge: TimeInterval = 10 * 60

    /// Supprime les fichiers d'envoi (`earfox-upload-*` : corps multipart, copies compressées) laissés par une
    /// app quittée en plein envoi, s'ils n'ont pas bougé depuis `leftoverAge`. Appelé au lancement seulement
    /// quand Earfox est seule à tourner (`AppRuntime.mayCleanSharedFolders`) : un envoi d'une autre instance
    /// peut durer plus longtemps sans toucher à son fichier.
    static func purgeLeftovers(
        in folder: URL = FileManager.default.temporaryDirectory,
        olderThan age: TimeInterval = leftoverAge,
        now: Date = .now
    ) {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files where file.lastPathComponent.hasPrefix("earfox-upload-") {
            guard let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(modified) >= age
            else { continue }
            try? fm.removeItem(at: file)
        }
    }

    static func write(
        fields: [(name: String, value: String)],
        fileField: String,
        fileURL: URL,
        boundary: String
    ) throws -> URL {
        let bodyURL = FileManager.default.temporaryDirectory
            .appending(path: "earfox-upload-\(UUID().uuidString).multipart")
        do {
            try writeBody(to: bodyURL, fields: fields, fileField: fileField, fileURL: fileURL, boundary: boundary)
            return bodyURL
        } catch {
            // Pas de fichier partiel (parfois très gros) laissé dans le dossier temporaire.
            try? FileManager.default.removeItem(at: bodyURL)
            throw error
        }
    }

    private static func writeBody(
        to bodyURL: URL,
        fields: [(name: String, value: String)],
        fileField: String,
        fileURL: URL,
        boundary: String
    ) throws {
        FileManager.default.createFile(atPath: bodyURL.path, contents: nil)
        let output = try FileHandle(forWritingTo: bodyURL)
        defer { try? output.close() }

        func append(_ string: String) throws {
            try output.write(contentsOf: Data(string.utf8))
        }

        for field in fields {
            try append("--\(boundary)\r\n")
            try append("Content-Disposition: form-data; name=\"\(field.name)\"\r\n\r\n")
            try append("\(field.value)\r\n")
        }

        let filename = fileURL.lastPathComponent.replacingOccurrences(of: "\"", with: "")
        try append("--\(boundary)\r\n")
        try append("Content-Disposition: form-data; name=\"\(fileField)\"; filename=\"\(filename)\"\r\n")
        try append("Content-Type: \(mimeType(for: fileURL))\r\n\r\n")

        let input: FileHandle
        do {
            input = try FileHandle(forReadingFrom: fileURL)
        } catch {
            throw TranscriptionError.audioUnreadable(error.localizedDescription)
        }
        defer { try? input.close() }
        while let chunk = try input.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            try output.write(contentsOf: chunk)
        }

        try append("\r\n--\(boundary)--\r\n")
    }

    static func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "m4a", "mp4", "aac": "audio/mp4"
        case "mp3": "audio/mpeg"
        case "wav": "audio/wav"
        case "aif", "aiff": "audio/aiff"
        case "caf": "audio/x-caf"
        case "flac": "audio/flac"
        case "ogg", "opus": "audio/ogg"
        case "webm": "audio/webm"
        case "mov": "video/quicktime"
        default: "application/octet-stream"
        }
    }
}
