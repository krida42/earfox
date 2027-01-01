import AVFoundation
import Foundation
import Network
import Testing
@testable import Earfox

@Suite("OpenAI gpt-4o-transcribe-diarize")
struct OpenAITranscribeTests {
    /// Réponse réaliste de POST /v1/audio/transcriptions avec response_format=diarized_json.
    static let sampleResponse = """
    {
      "text": "Julie, tu as pu relire la maquette ? Oui, hier soir. Super, merci !",
      "task": "transcribe",
      "duration": 7.2,
      "segments": [
        {"type": "transcript.text.segment", "id": "seg_0", "speaker": "A", "start": 0.4, "end": 3.4, "text": " Julie, tu as pu relire la maquette ?"},
        {"type": "transcript.text.segment", "id": "seg_1", "speaker": "B", "start": 3.9, "end": 5.1, "text": " Oui, hier soir."},
        {"type": "transcript.text.segment", "id": "seg_2", "speaker": "A", "start": 5.6, "end": 7.0, "text": " Super, merci !"}
      ],
      "usage": {"type": "tokens", "input_tokens": 120, "output_tokens": 30, "total_tokens": 150}
    }
    """

    // MARK: - Réponse

    @Test("Segments, speakers A/B → S1/S2, langue")
    func parsesResponse() throws {
        let transcript = try OpenAITranscribeEngine.parse(
            Data(Self.sampleResponse.utf8), engineID: "openai.transcribe", engineName: "OpenAI", languageCode: nil
        )
        #expect(transcript.engineID == "openai.transcribe")
        #expect(transcript.speakerIDs == ["S1", "S2"])
        #expect(transcript.segments.count == 3)
        #expect(transcript.segments.map(\.speakerID) == ["S1", "S2", "S1"])
        #expect(transcript.segments[0].text == "Julie, tu as pu relire la maquette ?")
        #expect(transcript.segments[1].text == "Oui, hier soir.")
        #expect(transcript.segments[0].start == 0.4)
        #expect(abs(transcript.segments[0].end - 3.4) < 1e-9)
        #expect(transcript.languageCode == "fr")
        #expect(transcript.segments.flatMap(\.words).allSatisfy { $0.confidence == nil && $0.kind == .word })
    }

    @Test("Langue choisie par l'utilisateur prioritaire sur la détection")
    func keepsRequestedLanguage() throws {
        let transcript = try OpenAITranscribeEngine.parse(
            Data(Self.sampleResponse.utf8), engineID: "e", engineName: "E", languageCode: "en"
        )
        #expect(transcript.languageCode == "en")
    }

    @Test("Mots répartis au prorata de leur longueur, sans trou ni chevauchement")
    func spreadsWordTimes() {
        let words = OpenAITranscribeEngine.spreadWords(" Bonjour à  tous", start: 1.0, end: 2.2)
        #expect(words.map(\.text) == ["Bonjour", "à", "tous"])
        // 7 + 1 + 4 = 12 caractères sur 1,2 s → 0,7 s, 0,1 s, 0,4 s.
        #expect(abs(words[0].start - 1.0) < 1e-9)
        #expect(abs(words[0].end - 1.7) < 1e-9)
        #expect(abs(words[1].end - 1.8) < 1e-9)
        #expect(words[2].end == 2.2)
        for (previous, next) in zip(words, words.dropFirst()) {
            #expect(previous.end == next.start)
        }
    }

    @Test("Segment vide ou sans durée : pas de mot fantôme ni de temps négatif")
    func handlesDegenerateSegments() {
        #expect(OpenAITranscribeEngine.spreadWords("   ", start: 0, end: 1).isEmpty)
        let instant = OpenAITranscribeEngine.spreadWords("oui oui", start: 3, end: 3)
        #expect(instant.count == 2)
        #expect(instant.allSatisfy { $0.start == 3 && $0.end == 3 })
    }

    @Test("Segment sans speaker : garde le speaker précédent")
    func segmentWithoutSpeaker() throws {
        let json = """
        {"text": "a b", "segments": [
          {"speaker": "A", "start": 0, "end": 1, "text": "Bonjour tout le monde"},
          {"start": 1.2, "end": 2, "text": "et bienvenue"},
          {"speaker": "B", "start": 2.5, "end": 3, "text": "Merci"}
        ]}
        """
        let transcript = try OpenAITranscribeEngine.parse(Data(json.utf8), engineID: "e", engineName: "E", languageCode: "fr")
        #expect(transcript.segments.map(\.speakerID) == ["S1", "S2"])
        #expect(transcript.segments[0].text == "Bonjour tout le monde et bienvenue")
    }

    @Test("Pas de segments mais du texte : un seul bloc")
    func textWithoutSegments() throws {
        let json = #"{"text": "Salut tout le monde.", "duration": 2.0, "segments": []}"#
        let transcript = try OpenAITranscribeEngine.parse(Data(json.utf8), engineID: "e", engineName: "E", languageCode: "fr")
        #expect(transcript.wordCount == 4)
        #expect(transcript.segments.last?.end == 2.0)
    }

    @Test("Réponse vide : transcription vide, pas d'erreur")
    func parsesEmpty() throws {
        let json = #"{"text": "", "task": "transcribe", "duration": 3.0, "segments": []}"#
        let transcript = try OpenAITranscribeEngine.parse(Data(json.utf8), engineID: "e", engineName: "E", languageCode: nil)
        #expect(transcript.wordCount == 0)
        #expect(transcript.languageCode == nil)
    }

    @Test("JSON invalide : erreur claire")
    func rejectsInvalidJSON() {
        #expect(throws: TranscriptionError.self) {
            try OpenAITranscribeEngine.parse(Data("oups".utf8), engineID: "e", engineName: "E", languageCode: nil)
        }
    }

    // MARK: - Requête

    @Test("Champs : modèle, diarized_json, chunking auto, langue ; ni prompt ni nombre de speakers")
    func buildsFormFields() {
        let options = TranscriptionOptions(languageCode: "fr", expectedSpeakers: 3, keyterms: ["Earfox"])
        let fields = OpenAITranscribeEngine.formFields(options: options)
        let dict = Dictionary(fields.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
        #expect(dict["model"] == "gpt-4o-transcribe-diarize")
        #expect(dict["response_format"] == "diarized_json")
        #expect(dict["chunking_strategy"] == "auto")
        #expect(dict["language"] == "fr")
        #expect(dict.count == 4)
        #expect(!OpenAITranscribeEngine.formFields(options: .init()).map(\.name).contains("language"))
    }

    /// Un URLProtocol factice ne déclenche jamais la progression d'envoi d'URLSession : ici, seules les
    /// étapes de début et de fin sont vérifiées. La vraie progression : `reportsUploadProgress`.
    @Test("Requête envoyée : URL, clé, multipart, fichier ; réponse lue, étapes de début et de fin")
    func sendsRequest() async throws {
        let mock = MockOpenAI(status: 200, body: Data(Self.sampleResponse.utf8))
        let engine = OpenAITranscribeEngine(apiKey: "sk-test-123", session: mock.session)
        let phases = PhaseLog()
        let transcript = try await engine.transcribe(
            audioURL: OpenAIFixtures.url("duo-court-fr"),
            options: TranscriptionOptions(languageCode: "fr")
        ) { phases.add($0) }

        let request = try #require(mock.lastRequest)
        #expect(request.url == URL(string: "https://api.openai.com/v1/audio/transcriptions"))
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test-123")
        let contentType = try #require(request.value(forHTTPHeaderField: "Content-Type"))
        #expect(contentType.hasPrefix("multipart/form-data; boundary="))

        let body = try #require(mock.lastBody)
        let text = String(decoding: body, as: UTF8.self)
        #expect(text.contains("name=\"model\"\r\n\r\ngpt-4o-transcribe-diarize\r\n"))
        #expect(text.contains("name=\"response_format\"\r\n\r\ndiarized_json\r\n"))
        #expect(text.contains("name=\"chunking_strategy\"\r\n\r\nauto\r\n"))
        #expect(text.contains("name=\"language\"\r\n\r\nfr\r\n"))
        #expect(text.contains("name=\"file\"; filename=\"duo-court-fr.m4a\"\r\nContent-Type: audio/mp4"))
        #expect(!text.contains("name=\"prompt\""))
        // Fichier léger et accepté : envoyé tel quel, sans recompression.
        let original = try Data(contentsOf: OpenAIFixtures.url("duo-court-fr"))
        #expect(body.range(of: original) != nil)

        #expect(transcript.speakerIDs == ["S1", "S2"])
        #expect(transcript.engineID == EngineRegistry.openAIID)
        #expect(phases.phases.first == .preparing)
        #expect(phases.phases.last == .finishing)
    }

    @Test("Progression de l'envoi mesurée par URLSession (serveur local) : 0 → … → 100 %, puis transcription")
    func reportsUploadProgress() async throws {
        // ~16 Mo de WAV (accepté tel quel, pas de compression), plus que les tampons du système, lus
        // lentement par le serveur : l'envoi dure assez pour qu'URLSession publie des étapes intermédiaires.
        let audio = try makeWAV(seconds: 500, sampleRate: 16_000, bitsPerSample: 16)
        defer { try? FileManager.default.removeItem(at: audio) }
        let server = try LoopbackServer(body: Data(Self.sampleResponse.utf8), readPause: .milliseconds(15))
        let endpoint = try await server.start()
        defer { server.stop() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let engine = OpenAITranscribeEngine(apiKey: "sk-test-123", session: session, endpoint: endpoint)
        let log = PhaseLog()
        let transcript = try await engine.transcribe(audioURL: audio, options: TranscriptionOptions(languageCode: "fr")) {
            log.add($0)
        }

        #expect(transcript.speakerIDs == ["S1", "S2"])
        let audioSize = try #require(OpenAITranscribeEngine.fileSize(audio))
        #expect(server.receivedBodyBytes > Int(audioSize))

        let uploads = log.updates.filter { $0.phase == .uploading }.compactMap(\.fraction)
        // Au moins une étape intermédiaire réelle, rapportée par le délégué d'envoi (pas seulement le 0 de départ).
        #expect(uploads.contains { $0 > 0 && $0 < 1 }, "fractions publiées : \(uploads)")
        #expect(uploads == uploads.sorted())
        // Fin d'envoi rapportée par le délégué (« transcription » n'est publiée que par lui), puis la réponse.
        #expect(log.phases == [.preparing, .uploading, .transcribing, .finishing])
    }

    @Test("Audio de plus de 1400 s : refusé avant tout envoi")
    func rejectsLongAudioBeforeUpload() async throws {
        // 1401 s de WAV 8 kHz 8 bits (~11 Mo).
        let audio = try makeWAV(seconds: 1401, sampleRate: 8_000, bitsPerSample: 8)
        defer { try? FileManager.default.removeItem(at: audio) }
        let mock = MockOpenAI(status: 200, body: Data(Self.sampleResponse.utf8))
        let engine = OpenAITranscribeEngine(apiKey: "sk-test-123", session: mock.session)
        let log = PhaseLog()

        do {
            _ = try await engine.transcribe(audioURL: audio, options: .init()) { log.add($0) }
            Issue.record("une erreur était attendue")
        } catch let error as OpenAITranscribeEngine.LimitError {
            guard case .tooLong(let duration) = error else {
                Issue.record("audio trop long attendu, obtenu \(error)")
                return
            }
            #expect(abs(duration - 1401) < 1)
            #expect(error.errorDescription?.contains("24 min") == true)
        }
        #expect(mock.lastRequest == nil)
        #expect(!log.phases.contains(.uploading))
    }

    // MARK: - Erreurs

    @Test("Clé refusée (401) : message clair, sans recopier la clé")
    func mapsUnauthorized() async throws {
        let body = #"{"error": {"message": "Incorrect API key provided: sk-test-****-123.", "type": "invalid_request_error", "param": null, "code": "invalid_api_key"}}"#
        let mock = MockOpenAI(status: 401, body: Data(body.utf8))
        let engine = OpenAITranscribeEngine(apiKey: "sk-test-123", session: mock.session)
        do {
            _ = try await engine.transcribe(audioURL: OpenAIFixtures.url("duo-court-fr"), options: .init()) { _ in }
            Issue.record("une erreur était attendue")
        } catch let error as TranscriptionError {
            guard case .http(let status, let message) = error else {
                Issue.record("erreur HTTP attendue, obtenu \(error)")
                return
            }
            #expect(status == 401)
            #expect(message.contains("Réglages"))
            #expect(!message.contains("sk-"))
        }
    }

    @Test("Erreur du service qui recopie la clé : masquée avant d'être affichée ou enregistrée (OpenAI et Scribe)")
    func redactsKeyInServiceErrors() async throws {
        let key = "sk-proj-secretvalue123"
        let body = #"{"error": {"message": "bad request for key sk-proj-secretvalue123", "type": "invalid_request_error"}}"#
        let mock = MockOpenAI(status: 400, body: Data(body.utf8))
        let engine = OpenAITranscribeEngine(apiKey: key, session: mock.session)
        do {
            _ = try await engine.transcribe(audioURL: OpenAIFixtures.url("duo-court-fr"), options: .init()) { _ in }
            Issue.record("une erreur était attendue")
        } catch {
            #expect(!error.localizedDescription.contains("secretvalue123"))
            #expect(error.localizedDescription.contains("bad request"))
        }

        let scribeKey = "0123456789abcdef0123456789abcdef"
        let scribeMock = MockOpenAI(status: 400, body: Data(#"{"detail": "invalid api key 0123456789abcdef0123456789abcdef"}"#.utf8))
        let scribe = ElevenLabsScribeEngine(apiKey: scribeKey, session: scribeMock.session)
        do {
            _ = try await scribe.transcribe(audioURL: OpenAIFixtures.url("duo-court-fr"), options: .init()) { _ in }
            Issue.record("une erreur était attendue")
        } catch {
            #expect(!error.localizedDescription.contains(scribeKey))
            #expect(error.localizedDescription.contains("invalid api key"))
        }
    }

    @Test("Quota épuisé, trop de requêtes, fichier trop lourd, format refusé, audio trop long")
    func mapsServiceErrors() {
        func message(_ status: Int, _ json: String) -> String {
            let error = OpenAITranscribeEngine.error(status: status, body: Data(json.utf8))
            guard case .http(let code, let message) = error else { return "" }
            #expect(code == status)
            return message
        }
        let quota = message(429, #"{"error": {"message": "You exceeded your current quota.", "type": "insufficient_quota", "param": null, "code": "insufficient_quota"}}"#)
        #expect(quota.contains("crédit"))

        let rate = message(429, #"{"error": {"message": "Rate limit reached.", "type": "requests", "code": "rate_limit_exceeded"}}"#)
        #expect(rate.contains("trop de requêtes"))

        let large = message(413, #"{"error": {"message": "Maximum content size limit (26214400) exceeded.", "type": "server_error"}}"#)
        #expect(large.contains("25 Mo"))
        #expect(large.contains("Scribe"))

        let format = message(400, #"{"error": {"message": "Invalid file format. Supported formats: ['flac', 'm4a', 'mp3']", "type": "invalid_request_error", "param": "file", "code": "invalid_value"}}"#)
        #expect(format.contains("format audio refusé"))

        let long = message(400, #"{"error": {"message": "audio duration 1600.5 seconds is longer than 1400 seconds which is the maximum for this model", "type": "invalid_request_error", "param": null, "code": "invalid_value"}}"#)
        #expect(long.contains("trop long"))

        let other = message(400, #"{"error": {"message": "chunking_strategy is required", "type": "invalid_request_error"}}"#)
        #expect(other.contains("chunking_strategy is required"))

        // Un autre paramètre « format » n'est pas un problème de fichier audio.
        let responseFormat = message(400, #"{"error": {"message": "response_format 'srt' is not compatible with model", "type": "invalid_request_error", "param": "response_format"}}"#)
        #expect(!responseFormat.contains("format audio refusé"))
        #expect(responseFormat.contains("response_format"))

        let short = message(400, #"{"error": {"message": "Audio file is too short. Minimum audio length is 0.1 seconds.", "type": "invalid_request_error", "param": "file", "code": "audio_too_short"}}"#)
        #expect(short.contains("trop court"))

        let corrupt = message(400, #"{"error": {"message": "Audio file might be corrupted or unsupported", "type": "invalid_request_error", "param": "file"}}"#)
        #expect(corrupt.contains("format audio refusé"))

        let server = message(503, "<html>Service Unavailable</html>")
        #expect(server.contains("réessaie"))
    }

    // MARK: - Fichier envoyé

    @Test("Limite de durée : 1400 s au plus, message en français")
    func rejectsLongAudio() throws {
        #expect(throws: Never.self) { try OpenAITranscribeEngine.checkDuration(1399) }
        #expect(throws: OpenAITranscribeEngine.LimitError.tooLong(2700)) { try OpenAITranscribeEngine.checkDuration(2700) }
        let message = OpenAITranscribeEngine.LimitError.tooLong(2700).errorDescription ?? ""
        #expect(message.contains("45 min"))
        #expect(message.contains("Scribe"))
    }

    @Test("Compression seulement si le format est refusé ou le fichier trop lourd")
    func decidesCompression() {
        let m4a = URL(fileURLWithPath: "/tmp/audio.m4a")
        #expect(!OpenAITranscribeEngine.needsCompression(m4a, size: 5_000_000))
        #expect(OpenAITranscribeEngine.needsCompression(m4a, size: 30_000_000))
        #expect(OpenAITranscribeEngine.needsCompression(m4a, size: nil))
        #expect(OpenAITranscribeEngine.needsCompression(URL(fileURLWithPath: "/tmp/audio.aiff"), size: 1_000))
        #expect(OpenAITranscribeEngine.needsCompression(URL(fileURLWithPath: "/tmp/audio.mov"), size: 1_000))
        #expect(!OpenAITranscribeEngine.needsCompression(URL(fileURLWithPath: "/tmp/audio.WAV"), size: 1_000))
    }

    @Test("Compression AAC mono 16 kHz : même durée, fichier léger")
    func compressesAudio() async throws {
        let source = OpenAIFixtures.url("reunion4-fr")
        let compressed = try await OpenAITranscribeEngine.compress(source)
        defer { try? FileManager.default.removeItem(at: compressed) }

        #expect(compressed.lastPathComponent.hasPrefix("earfox-upload-"))
        #expect(compressed.pathExtension == "m4a")
        let asset = AVURLAsset(url: compressed)
        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let descriptions = try await track.load(.formatDescriptions)
        let format = try #require(descriptions.first.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee })
        #expect(format.mFormatID == kAudioFormatMPEG4AAC)
        #expect(format.mChannelsPerFrame == 1)
        #expect(format.mSampleRate == 16_000)

        let sourceDuration = try #require(await OpenAITranscribeEngine.audioDuration(source))
        let duration = try #require(await OpenAITranscribeEngine.audioDuration(compressed))
        #expect(abs(duration - sourceDuration) < 0.2)
        // 32 kbit/s ≈ 4 ko par seconde (+ en-têtes).
        let size = try #require(OpenAITranscribeEngine.fileSize(compressed))
        #expect(Double(size) < duration * 4_000 * 1.3 + 10_000)
    }

    @Test("Copie compressée introuvable : erreur claire, jamais comptée pour 0 octet ; trop lourde : refusée")
    func checksCompressedCopy() throws {
        let fm = FileManager.default
        let missing = fm.temporaryDirectory.appending(path: "earfox-upload-absent-\(UUID().uuidString).m4a")
        #expect(throws: TranscriptionError.self) { try OpenAITranscribeEngine.checkCompressedCopy(missing) }

        let small = fm.temporaryDirectory.appending(path: "earfox-test-\(UUID().uuidString).m4a")
        try Data(repeating: 0, count: 1_000).write(to: small)
        defer { try? fm.removeItem(at: small) }
        #expect(throws: Never.self) { try OpenAITranscribeEngine.checkCompressedCopy(small) }

        // Fichier creux de 26 Mo : rien n'est écrit sur le disque.
        let large = fm.temporaryDirectory.appending(path: "earfox-test-\(UUID().uuidString).m4a")
        fm.createFile(atPath: large.path, contents: nil)
        defer { try? fm.removeItem(at: large) }
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: 26_000_000)
        try handle.close()
        #expect(throws: OpenAITranscribeEngine.LimitError.tooLarge(26_000_000)) {
            try OpenAITranscribeEngine.checkCompressedCopy(large)
        }
    }

    @Test("Fichier déjà accepté et léger : envoyé tel quel")
    func keepsSmallAcceptedFile() async throws {
        let source = OpenAIFixtures.url("duo-court-fr")
        let upload = try await OpenAITranscribeEngine.prepareUpload(source)
        #expect(upload.url == source)
        #expect(!upload.isTemporary)
    }

    @Test("Fichier qui n'est pas de l'audio : erreur claire")
    func rejectsNonAudio() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "earfox-\(UUID().uuidString).caf")
        try Data("pas de l'audio".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        await #expect(throws: TranscriptionError.self) {
            _ = try await OpenAITranscribeEngine.prepareUpload(url)
        }
    }

    // MARK: - En vrai

    /// Appels réels à l'API (2 appels payants, < 0,01 $ chacun) : détection automatique de la langue
    /// sur le duo, français forcé sur la réunion à 4 voix. Lancer avec :
    /// TEST_RUNNER_EARFOX_OPENAI_LIVE=1 TEST_RUNNER_OPENAI_API_KEY=… xcodebuild test-without-building …
    ///   -only-testing:EarfoxTests/OpenAITranscribeTests
    @Test(
        "Transcription réelle : 2 et 4 voix en français",
        .enabled(if: ProcessInfo.processInfo.environment["EARFOX_OPENAI_LIVE"] == "1"),
        .timeLimit(.minutes(5)),
        arguments: [("duo-court-fr", nil), ("reunion4-fr", "fr")] as [(String, String?)]
    )
    func live(fixture: String, language: String?) async throws {
        let key = try #require(ProcessInfo.processInfo.environment["OPENAI_API_KEY"].flatMap { $0.isEmpty ? nil : $0 })
        let engine = OpenAITranscribeEngine(apiKey: key)
        let phases = PhaseLog()
        let start = Date()
        let transcript = try await engine.transcribe(
            audioURL: OpenAIFixtures.url(fixture),
            options: TranscriptionOptions(languageCode: language)
        ) { phases.add($0) }
        let seconds = Date().timeIntervalSince(start)

        print("OPENAI| \(fixture) (langue demandée : \(language ?? "auto")) : \(String(format: "%.1f", seconds)) s, langue \(transcript.languageCode ?? "?"), \(transcript.wordCount) mots, speakers \(transcript.speakerIDs)")
        for segment in transcript.segments {
            print("OPENAI| [\(String(format: "%5.1f", segment.start))–\(String(format: "%5.1f", segment.end))] \(segment.speakerID): \(segment.text)")
        }

        #expect(transcript.wordCount > 10)
        #expect(transcript.languageCode == "fr")
        #expect(transcript.speakerIDs.count >= 2)
        #expect(phases.phases.contains(.uploading))
    }
}

// MARK: - Doublures

enum OpenAIFixtures {
    private final class BundleToken {}

    /// Enregistrement de test copié dans le bundle (voir `Fixtures/README.md`).
    static func url(_ name: String) -> URL {
        let bundle = Bundle(for: BundleToken.self)
        return bundle.url(forResource: name, withExtension: "m4a")
            ?? bundle.url(forResource: name, withExtension: "m4a", subdirectory: "Fixtures")
            ?? bundle.bundleURL.appending(path: "Contents/Resources/\(name).m4a")
    }
}

/// Mises à jour publiées par le moteur, depuis n'importe quel thread.
private nonisolated final class PhaseLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _updates: [TranscriptionProgress] = []

    func add(_ update: TranscriptionProgress) {
        lock.lock(); defer { lock.unlock() }
        _updates.append(update)
    }

    /// Toutes les mises à jour, dans l'ordre d'arrivée.
    var updates: [TranscriptionProgress] {
        lock.lock(); defer { lock.unlock() }
        return _updates
    }

    /// Les étapes successives, sans répétition.
    var phases: [TranscriptionProgress.Phase] {
        updates.map(\.phase).reduce(into: []) { phases, phase in
            if phases.last != phase { phases.append(phase) }
        }
    }
}

/// Écrit un WAV PCM mono silencieux de la durée demandée dans le dossier temporaire.
private nonisolated func makeWAV(seconds: Int, sampleRate: Int, bitsPerSample: Int) throws -> URL {
    let bytesPerSample = bitsPerSample / 8
    let dataSize = seconds * sampleRate * bytesPerSample
    var header = Data()
    func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) } }
    header.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + dataSize))
    header.append(contentsOf: Array("WAVE".utf8))
    header.append(contentsOf: Array("fmt ".utf8)); append(UInt32(16))
    append(UInt16(1)) // PCM
    append(UInt16(1)) // mono
    append(UInt32(sampleRate))
    append(UInt32(sampleRate * bytesPerSample))
    append(UInt16(bytesPerSample))
    append(UInt16(bitsPerSample))
    header.append(contentsOf: Array("data".utf8)); append(UInt32(dataSize))

    let url = FileManager.default.temporaryDirectory.appending(path: "earfox-test-\(UUID().uuidString).wav")
    // Silence : 128 en 8 bits (non signé), 0 en 16 bits.
    try (header + Data(repeating: bitsPerSample == 8 ? 128 : 0, count: dataSize)).write(to: url)
    return url
}

/// Petit serveur HTTP sur 127.0.0.1 : lit une requête entière (en-têtes puis `Content-Length` octets)
/// et répond `body`. Contrairement à un URLProtocol factice, les octets passent vraiment par le réseau :
/// URLSession publie alors la progression d'envoi.
private nonisolated final class LoopbackServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "app.earfox.tests.loopback")
    private let response: Data
    /// Pause entre deux lectures du corps : un envoi lent, comme sur un vrai réseau.
    private let readPause: DispatchTimeInterval?
    private let received = OSAllocatedUnfairLockBox(0)

    init(body: Data, readPause: DispatchTimeInterval? = nil) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        self.readPause = readPause
        let head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        response = Data(head.utf8) + body
    }

    /// Octets de corps reçus, toutes requêtes confondues.
    var receivedBodyBytes: Int { received.withLock { $0 } }

    /// Démarre le serveur et renvoie l'URL à appeler.
    func start() async throws -> URL {
        listener.newConnectionHandler = { [self] connection in
            connection.start(queue: queue)
            receive(on: connection, buffer: Data(), headerLength: nil, bodyLength: 0)
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLockBox(false)
            @Sendable func resume(_ result: Result<UInt16, Error>) {
                guard resumed.withLock({ done in defer { done = true }; return !done }) else { return }
                continuation.resume(with: result)
            }
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: resume(.success(listener.port?.rawValue ?? 0))
                case .failed(let error): resume(.failure(error))
                case .cancelled: resume(.failure(CancellationError()))
                default: break
                }
            }
            listener.start(queue: queue)
        }
        return URL(string: "http://127.0.0.1:\(port)/v1/audio/transcriptions")!
    }

    func stop() { listener.cancel() }

    /// Lit jusqu'à la fin des en-têtes, puis compte les octets du corps sans les garder.
    private func receive(on connection: NWConnection, buffer: Data, headerLength: Int?, bodyLength: Int) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [self] data, _, isComplete, error in
            var buffer = buffer
            var headerLength = headerLength
            var bodyLength = bodyLength
            var bodyRead = 0
            if let data {
                if headerLength == nil {
                    buffer.append(data)
                    if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                        let header = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self).lowercased()
                        let length = header.components(separatedBy: "\r\n")
                            .first { $0.hasPrefix("content-length:") }
                            .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) }
                        headerLength = end.upperBound - buffer.startIndex
                        bodyLength = length ?? 0
                        if header.contains("expect: 100-continue") {
                            connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
                        }
                        bodyRead = buffer.count - (headerLength ?? 0)
                        buffer = Data()
                    }
                } else {
                    bodyRead = data.count
                }
            }
            if bodyRead > 0 { received.withLock { $0 += bodyRead } }
            let remaining = bodyLength - bodyRead
            if headerLength != nil, remaining <= 0 {
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            if error != nil || isComplete {
                connection.cancel()
                return
            }
            let next = (buffer: buffer, headerLength: headerLength)
            if let readPause, next.headerLength != nil {
                queue.asyncAfter(deadline: .now() + readPause) { [self] in
                    receive(on: connection, buffer: next.buffer, headerLength: next.headerLength, bodyLength: remaining)
                }
            } else {
                receive(on: connection, buffer: next.buffer, headerLength: next.headerLength, bodyLength: remaining)
            }
        }
    }
}

/// Une session dont les requêtes sont servies par `MockOpenAIProtocol`. Chaque instance a sa réponse
/// (repérée par un en-tête), pour que les tests en parallèle ne se mélangent pas.
private nonisolated final class MockOpenAI: Sendable {
    let token = UUID().uuidString
    let session: URLSession

    init(status: Int, body: Data) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockOpenAIProtocol.self]
        configuration.httpAdditionalHeaders = [MockOpenAIProtocol.tokenHeader: token]
        session = URLSession(configuration: configuration)
        MockOpenAIProtocol.register(token, response: .init(status: status, body: body))
    }

    var lastRequest: URLRequest? { MockOpenAIProtocol.exchange(token)?.request }
    var lastBody: Data? { MockOpenAIProtocol.exchange(token)?.body }
}

private nonisolated final class MockOpenAIProtocol: URLProtocol, @unchecked Sendable {
    static let tokenHeader = "X-Earfox-Mock"

    struct Response: Sendable {
        var status: Int
        var body: Data
    }

    struct Exchange: Sendable {
        var response: Response
        var request: URLRequest?
        var body: Data?
    }

    private static let store = OSAllocatedUnfairLockBox<[String: Exchange]>([:])

    static func register(_ token: String, response: Response) {
        store.withLock { $0[token] = Exchange(response: response) }
    }

    static func exchange(_ token: String) -> Exchange? {
        store.withLock { $0[token] }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: tokenHeader) != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let token = request.value(forHTTPHeaderField: Self.tokenHeader),
              let exchange = Self.exchange(token),
              let url = request.url
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read)
        Self.store.withLock {
            $0[token]?.request = request
            $0[token]?.body = body
        }
        let response = HTTPURLResponse(
            url: url, statusCode: exchange.response.status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: exchange.response.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

/// Petit verrou générique pour l'état partagé des doublures.
private nonisolated final class OSAllocatedUnfairLockBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<T>(_ body: (inout Value) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body(&value)
    }
}
