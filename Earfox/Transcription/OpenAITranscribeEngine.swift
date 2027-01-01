import AVFoundation
import Foundation
import NaturalLanguage

/// Transcription + diarisation en ligne avec OpenAI (`gpt-4o-transcribe-diarize`).
/// Doc : POST https://api.openai.com/v1/audio/transcriptions (multipart/form-data, en-tête `Authorization: Bearer`).
///
/// Ce que dit la doc OpenAI (consultée en décembre 2026) :
/// - fichiers de 25 Mo au plus, formats flac, mp3, mp4, mpeg, mpga, m4a, ogg, wav, webm ;
/// - `chunking_strategy` obligatoire au-delà de 30 s ; `response_format=diarized_json` pour les speakers ;
/// - pas de `prompt` (donc pas de glossaire) ni d'horodatage au mot avec ce modèle ;
/// - modèle déprécié : arrêt annoncé le 26 février 2027.
/// Le service renvoie des segments par speaker ("A", "B"…) : les mots de chaque segment sont répartis
/// sur sa durée au prorata de leur longueur.
actor OpenAITranscribeEngine: TranscriptionEngine {
    nonisolated let id = EngineRegistry.openAIID
    nonisolated let displayName = "OpenAI gpt-4o-transcribe-diarize"

    static let modelID = "gpt-4o-transcribe-diarize"
    static let endpoint = URL(string: "https://api.openai.com/v1/audio/transcriptions")!

    /// « Files can be up to 25 MB » (doc). Compté en Mo décimaux, le plus prudent des deux sens.
    nonisolated static let maxUploadBytes: Int64 = 25_000_000
    /// Durée maximale par requête : limite constatée pour ce modèle (1400 s), absente de la doc officielle.
    nonisolated static let maxDuration: TimeInterval = 1400
    /// Formats acceptés tels quels par le service.
    nonisolated static let acceptedExtensions: Set<String> = ["flac", "mp3", "mp4", "mpeg", "mpga", "m4a", "ogg", "wav", "webm"]
    /// Débit de la copie compressée (AAC mono 16 kHz) : ~5 Mo pour 23 min, largement sous les 25 Mo.
    nonisolated static let compressedBitRate = 32_000

    private let apiKey: String
    private let session: URLSession
    private let endpoint: URL

    /// - Parameter endpoint: l'API d'OpenAI ; un serveur local dans les tests.
    init(apiKey: String, session: URLSession = .shared, endpoint: URL = OpenAITranscribeEngine.endpoint) {
        self.apiKey = apiKey
        self.session = session
        self.endpoint = endpoint
    }

    func transcribe(
        audioURL: URL,
        options: TranscriptionOptions,
        progress: @escaping @Sendable (TranscriptionProgress) -> Void
    ) async throws -> Transcript {
        progress(TranscriptionProgress(.preparing))
        let upload = try await Self.prepareUpload(audioURL)
        defer { if upload.isTemporary { try? FileManager.default.removeItem(at: upload.url) } }
        try Task.checkCancellation()

        let boundary = "earfox-\(UUID().uuidString)"
        let bodyURL = try MultipartBody.write(
            fields: Self.formFields(options: options),
            fileField: "file",
            fileURL: upload.url,
            boundary: boundary
        )
        defer { try? FileManager.default.removeItem(at: bodyURL) }
        try Task.checkCancellation()

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // Le service ne renvoie rien tant qu'il transcrit : délai d'inactivité long.
        request.timeoutInterval = 60 * 60

        progress(TranscriptionProgress(.uploading, fraction: 0))
        // Le délégué est appelé des milliers de fois pendant un gros envoi : on ne publie qu'au-delà
        // de 1 % de changement ou toutes les 150 ms, pour ne pas inonder le thread principal.
        let throttle = ProgressThrottle(minStep: 0.01, minInterval: 0.15)
        let delegate = OpenAIUploadDelegate { sent, expected in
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
        return try Self.parse(data, engineID: id, engineName: displayName, languageCode: options.languageCode)
    }

    // MARK: - Requête

    /// `options.expectedSpeakers` et `options.keyterms` n'ont pas d'équivalent pour ce modèle
    /// (pas de nombre de speakers, pas de `prompt`) : ils sont ignorés.
    static func formFields(options: TranscriptionOptions) -> [(name: String, value: String)] {
        var fields: [(String, String)] = [
            ("model", modelID),
            ("response_format", "diarized_json"),
            ("chunking_strategy", "auto"),
        ]
        if let language = options.languageCode, !language.isEmpty {
            fields.append(("language", language))
        }
        return fields
    }

    // MARK: - Fichier envoyé

    /// Fichier à envoyer : l'original, ou une copie compressée à supprimer après l'envoi.
    nonisolated struct Upload: Sendable {
        var url: URL
        var isTemporary: Bool
    }

    /// Erreurs détectées avant tout envoi.
    nonisolated enum LimitError: LocalizedError, Equatable {
        /// Durée de l'audio, en secondes.
        case tooLong(TimeInterval)
        /// Taille de la copie compressée, en octets.
        case tooLarge(Int64)

        var errorDescription: String? {
            let alternatives = String(localized: "Transcris-le avec ElevenLabs Scribe ou Whisper sur ton Mac.")
            switch self {
            case .tooLong(let duration):
                let minutes = Int((duration / 60).rounded(.up))
                let limit = Int(OpenAITranscribeEngine.maxDuration / 60)
                return String(localized: "Cet audio dure \(minutes) min : OpenAI en accepte \(limit) au plus par fichier. \(alternatives)")
            case .tooLarge(let bytes):
                let size = bytes.formatted(.byteCount(style: .file))
                return String(localized: "Même compressé, cet audio pèse \(size) : OpenAI accepte 25 Mo au plus. \(alternatives)")
            }
        }
    }

    /// Vérifie la durée, puis garde l'original s'il est accepté tel quel et assez léger ;
    /// sinon (format refusé, fichier trop lourd) envoie une copie AAC mono 16 kHz.
    /// Un audio plus long que la limite n'est pas découpé : les étiquettes de speakers ("A", "B"…)
    /// sont propres à chaque requête et ne se raccorderaient pas d'une partie à l'autre.
    @concurrent
    nonisolated static func prepareUpload(_ audioURL: URL) async throws -> Upload {
        if let duration = await audioDuration(audioURL) {
            try checkDuration(duration)
        }
        if !needsCompression(audioURL, size: fileSize(audioURL)) {
            return Upload(url: audioURL, isTemporary: false)
        }
        let compressed = try await compress(audioURL)
        do {
            try checkCompressedCopy(compressed)
        } catch {
            try? FileManager.default.removeItem(at: compressed)
            throw error
        }
        return Upload(url: compressed, isTemporary: true)
    }

    /// La copie compressée doit exister et peser 25 Mo au plus. Une taille illisible n'est jamais
    /// comptée pour zéro : l'erreur arrive ici, claire, et non plus tard pendant l'envoi.
    nonisolated static func checkCompressedCopy(_ url: URL) throws {
        guard let size = fileSize(url) else {
            throw TranscriptionError.audioUnreadable(String(localized: "la copie compressée de l'audio est introuvable. Réessaie."))
        }
        guard size <= maxUploadBytes else { throw LimitError.tooLarge(size) }
    }

    nonisolated static func checkDuration(_ duration: TimeInterval) throws {
        if duration > maxDuration { throw LimitError.tooLong(duration) }
    }

    /// Vrai si le fichier doit être recompressé : format non accepté, taille inconnue ou au-delà de 25 Mo.
    nonisolated static func needsCompression(_ url: URL, size: Int64?) -> Bool {
        guard acceptedExtensions.contains(url.pathExtension.lowercased()), let size else { return true }
        return size > maxUploadBytes
    }

    nonisolated static func fileSize(_ url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
    }

    /// Durée lue par AVFoundation ; nil si inconnue (le service tranchera).
    nonisolated static func audioDuration(_ url: URL) async -> TimeInterval? {
        let asset = AVURLAsset(url: url)
        guard let seconds = try? await asset.load(.duration).seconds, seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }

    /// Mixe toutes les pistes audio en AAC mono 16 kHz (`compressedBitRate`), dans un fichier temporaire
    /// `earfox-upload-*.m4a` (supprimé à un lancement suivant s'il traîne après un plantage, voir
    /// `MultipartBody.purgeLeftovers`).
    @concurrent
    nonisolated static func compress(_ sourceURL: URL) async throws -> URL {
        let asset = AVURLAsset(url: sourceURL)
        let tracks: [AVAssetTrack]
        do {
            tracks = try await asset.loadTracks(withMediaType: .audio)
        } catch {
            throw TranscriptionError.audioUnreadable(error.localizedDescription)
        }
        guard !tracks.isEmpty else {
            throw TranscriptionError.audioUnreadable(String(localized: "le fichier ne contient pas de piste audio."))
        }

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw TranscriptionError.audioUnreadable(error.localizedDescription)
        }
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw TranscriptionError.audioUnreadable(String(localized: "format audio non pris en charge."))
        }
        reader.add(output)

        let destination = FileManager.default.temporaryDirectory
            .appending(path: "earfox-upload-\(UUID().uuidString).m4a")
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: destination, fileType: .m4a)
        } catch {
            throw TranscriptionError.audioUnreadable(error.localizedDescription)
        }
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: compressedBitRate,
        ])
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else {
            throw TranscriptionError.audioUnreadable(String(localized: "compression AAC impossible."))
        }
        writer.add(input)

        do {
            guard reader.startReading() else {
                throw TranscriptionError.audioUnreadable(reader.error?.localizedDescription ?? "AVAssetReader")
            }
            guard writer.startWriting() else {
                throw TranscriptionError.audioUnreadable(writer.error?.localizedDescription ?? "AVAssetWriter")
            }
            writer.startSession(atSourceTime: .zero)
            while let buffer = output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                while !input.isReadyForMoreMediaData {
                    // Un encodeur en échec ne redevient jamais prêt : on s'arrête au lieu d'attendre sans fin.
                    guard writer.status == .writing else {
                        throw TranscriptionError.audioUnreadable(writer.error?.localizedDescription ?? "AVAssetWriter")
                    }
                    try await Task.sleep(for: .milliseconds(5))
                }
                guard input.append(buffer) else {
                    throw TranscriptionError.audioUnreadable(writer.error?.localizedDescription ?? "AVAssetWriter")
                }
            }
            if reader.status == .failed {
                throw TranscriptionError.audioUnreadable(reader.error?.localizedDescription ?? "AVAssetReader")
            }
            input.markAsFinished()
            await writer.finishWriting()
            guard writer.status == .completed else {
                throw TranscriptionError.audioUnreadable(writer.error?.localizedDescription ?? "AVAssetWriter")
            }
            return destination
        } catch {
            reader.cancelReading()
            if writer.status == .writing { writer.cancelWriting() }
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    // MARK: - Réponse

    /// Réponse `diarized_json` : `{"text", "task", "duration", "segments": [{"speaker", "start", "end", "text", …}], "usage"}`.
    nonisolated struct Response: Decodable {
        var text: String?
        var duration: Double?
        var segments: [Segment]?
    }

    nonisolated struct Segment: Decodable {
        var speaker: String?
        var start: Double?
        var end: Double?
        var text: String?
    }

    static func parse(_ data: Data, engineID: String, engineName: String, languageCode: String?) throws -> Transcript {
        let response: Response
        do {
            response = try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw TranscriptionError.invalidResponse(error.localizedDescription)
        }

        var segments = response.segments ?? []
        // Pas de segments mais du texte : un seul bloc sur toute la durée, plutôt que rien.
        if segments.isEmpty, let text = response.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            segments = [Segment(speaker: nil, start: 0, end: response.duration ?? 0, text: text)]
        }

        var labeled: [TranscriptBuilder.LabeledWord] = []
        var lastEnd: Double = 0
        for segment in segments {
            guard let text = segment.text else { continue }
            let start = max(segment.start ?? lastEnd, 0)
            let end = max(segment.end ?? start, start)
            lastEnd = end
            for word in spreadWords(text, start: start, end: end) {
                labeled.append(TranscriptBuilder.LabeledWord(word: word, speaker: segment.speaker))
            }
        }

        let fullText = response.text ?? segments.compactMap(\.text).joined(separator: " ")
        return Transcript(
            engineID: engineID,
            engineName: engineName,
            languageCode: languageCode ?? detectLanguage(fullText),
            segments: TranscriptBuilder.makeSegments(from: labeled)
        )
    }

    /// Découpe le texte d'un segment en mots et répartit sa durée entre eux au prorata de leur nombre
    /// de caractères (pas d'horodatage au mot avec ce modèle). Confiance inconnue.
    static func spreadWords(_ text: String, start: TimeInterval, end: TimeInterval) -> [TranscriptWord] {
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return [] }
        let total = Double(tokens.reduce(0) { $0 + $1.count })
        let duration = max(end - start, 0)
        var cursor = start
        var characters = 0
        return tokens.enumerated().map { index, token in
            characters += token.count
            // Bornes calculées depuis le début du segment : pas d'erreur d'arrondi cumulée, fin exacte.
            let wordEnd = index == tokens.count - 1 ? end : start + duration * Double(characters) / total
            defer { cursor = wordEnd }
            return TranscriptWord(text: token, start: cursor, end: wordEnd, confidence: nil, kind: .word)
        }
    }

    /// Le service ne renvoie pas la langue : on la déduit du texte (ISO 639-1), si le texte est assez long.
    static func detectLanguage(_ text: String) -> String? {
        guard text.count >= 20, let language = NLLanguageRecognizer.dominantLanguage(for: text) else { return nil }
        guard language != .undetermined else { return nil }
        return String(language.rawValue.prefix { $0 != "-" })
    }

    // MARK: - Erreurs

    /// Corps d'erreur OpenAI : `{"error": {"message": "…", "type": "…", "param": "…", "code": "…"}}`.
    nonisolated struct ServiceError: Equatable {
        var message: String?
        var type: String?
        var param: String?
        var code: String?
    }

    static func serviceError(from body: Data) -> ServiceError? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let error = object["error"] as? [String: Any]
        else { return nil }
        return ServiceError(
            message: error["message"] as? String,
            type: error["type"] as? String,
            param: error["param"] as? String,
            code: error["code"] as? String
        )
    }

    static func error(status: Int, body: Data) -> TranscriptionError {
        let service = serviceError(from: body)
        let message = service?.message
        let fallback = String(decoding: body.prefix(300), as: UTF8.self)
        let alternatives = String(localized: "Essaie ElevenLabs Scribe ou Whisper sur ton Mac.")
        switch status {
        case 401:
            // Le message du service recopie une partie de la clé : on ne l'affiche pas.
            return .http(status: status, message: String(localized: "clé OpenAI refusée. Vérifie-la dans Réglages › Clés API."))
        case 429 where service?.code == "insufficient_quota" || service?.type == "insufficient_quota":
            return .http(status: status, message: String(localized: "plus de crédit sur ton compte OpenAI. Ajoute du crédit sur platform.openai.com (Billing)."))
        case 429:
            return .http(status: status, message: String(localized: "trop de requêtes, réessaie dans un instant."))
        case 413:
            return .http(status: status, message: String(localized: "fichier trop lourd pour OpenAI (25 Mo au plus). \(alternatives)"))
        case 400 where isDurationProblem(message):
            return .http(status: status, message: String(localized: "audio trop long pour OpenAI. \(alternatives)"))
        case 400 where message?.lowercased().contains("too short") == true:
            return .http(status: status, message: String(localized: "audio trop court pour OpenAI (au moins 0,1 s de son)."))
        case 400 where isFormatProblem(message):
            let detail = message.map { " (\($0))" } ?? ""
            return .http(status: status, message: String(localized: "format audio refusé par OpenAI\(detail). Formats acceptés : mp3, m4a, wav, flac, ogg, webm, mp4."))
        case 400:
            return .http(status: status, message: String(localized: "requête refusée par OpenAI : \(message ?? fallback)"))
        case 500...599:
            return .http(status: status, message: String(localized: "OpenAI rencontre un problème, réessaie dans un moment."))
        default:
            return .http(status: status, message: message ?? fallback)
        }
    }

    private static func isDurationProblem(_ message: String?) -> Bool {
        guard let message = message?.lowercased() else { return false }
        return message.contains("audio duration") || message.contains("too long") || message.contains("longer than")
    }

    /// Fichier illisible ou dans un format refusé (pas `response_format` ni un autre paramètre).
    private static func isFormatProblem(_ message: String?) -> Bool {
        guard let message = message?.lowercased() else { return false }
        return ["file format", "invalid file", "corrupt", "unsupported file", "unsupported audio", "could not be decoded", "failed to decode"]
            .contains { message.contains($0) }
    }
}

/// Suit la progression d'envoi d'un upload.
private nonisolated final class OpenAIUploadDelegate: NSObject, URLSessionTaskDelegate, Sendable {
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
