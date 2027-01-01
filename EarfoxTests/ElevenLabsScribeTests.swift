import Foundation
import Testing
@testable import Earfox

@Suite("ElevenLabs Scribe")
struct ElevenLabsScribeTests {
    /// Réponse réaliste de POST /v1/speech-to-text (diarize, tag_audio_events, granularité au mot).
    static let sampleResponse = """
    {
      "language_code": "fra",
      "language_probability": 0.98,
      "text": "Salut Julie, on avance sur Earfox ? (rires) Oui, vendredi.",
      "words": [
        {"text": "Salut", "start": 0.12, "end": 0.48, "type": "word", "speaker_id": "speaker_0", "logprob": -0.05},
        {"text": " ", "start": 0.48, "end": 0.52, "type": "spacing", "speaker_id": "speaker_0", "logprob": 0.0},
        {"text": "Julie,", "start": 0.52, "end": 0.9, "type": "word", "speaker_id": "speaker_0", "logprob": -0.2},
        {"text": " ", "start": 0.9, "end": 0.95, "type": "spacing", "speaker_id": "speaker_0", "logprob": 0.0},
        {"text": "on", "start": 0.95, "end": 1.1, "type": "word", "speaker_id": "speaker_0", "logprob": -0.01},
        {"text": " ", "start": 1.1, "end": 1.12, "type": "spacing", "speaker_id": "speaker_0", "logprob": 0.0},
        {"text": "avance", "start": 1.12, "end": 1.5, "type": "word", "speaker_id": "speaker_0", "logprob": -0.02},
        {"text": " ", "start": 1.5, "end": 1.52, "type": "spacing", "speaker_id": "speaker_0", "logprob": 0.0},
        {"text": "sur", "start": 1.52, "end": 1.7, "type": "word", "speaker_id": "speaker_0", "logprob": -0.01},
        {"text": " ", "start": 1.7, "end": 1.72, "type": "spacing", "speaker_id": "speaker_0", "logprob": 0.0},
        {"text": "Earfox", "start": 1.72, "end": 2.2, "type": "word", "speaker_id": "speaker_0", "logprob": -1.2},
        {"text": " ", "start": 2.2, "end": 2.22, "type": "spacing", "speaker_id": "speaker_0", "logprob": 0.0},
        {"text": "?", "start": 2.22, "end": 2.3, "type": "word", "speaker_id": "speaker_0", "logprob": -0.1},
        {"text": " ", "start": 2.3, "end": 2.4, "type": "spacing", "speaker_id": "speaker_1", "logprob": 0.0},
        {"text": "(rires)", "start": 2.4, "end": 3.0, "type": "audio_event", "speaker_id": "speaker_1", "logprob": 0.0},
        {"text": " ", "start": 3.0, "end": 3.1, "type": "spacing", "speaker_id": "speaker_1", "logprob": 0.0},
        {"text": "Oui,", "start": 3.1, "end": 3.4, "type": "word", "speaker_id": "speaker_1", "logprob": -0.03},
        {"text": " ", "start": 3.4, "end": 3.42, "type": "spacing", "speaker_id": "speaker_1", "logprob": 0.0},
        {"text": "vendredi.", "start": 3.42, "end": 4.0, "type": "word", "speaker_id": "speaker_1", "logprob": -0.04}
      ]
    }
    """

    @Test("Mots, sons non verbaux, speakers et langue")
    func parsesResponse() throws {
        let transcript = try ElevenLabsScribeEngine.parse(
            Data(Self.sampleResponse.utf8), engineID: "elevenlabs.scribe", engineName: "ElevenLabs Scribe v3"
        )
        #expect(transcript.languageCode == "fr")
        #expect(transcript.engineID == "elevenlabs.scribe")
        #expect(transcript.segments.count == 2)
        #expect(transcript.speakerIDs == ["S1", "S2"])
        #expect(transcript.segments[0].text == "Salut Julie, on avance sur Earfox ?")
        #expect(transcript.segments[1].text == "(rires) Oui, vendredi.")

        let event = transcript.segments[1].words[0]
        #expect(event.kind == .audioEvent)
        #expect(event.start == 2.4)

        let earfox = transcript.segments[0].words.first { $0.text == "Earfox" }
        let confidence = try #require(earfox?.confidence)
        #expect(abs(confidence - exp(-1.2)) < 0.0001)
        #expect(transcript.wordCount == 10) // "?" et "(rires)" comptent comme des mots
    }

    @Test("Réponse sans mots : transcription vide, pas d'erreur")
    func parsesEmpty() throws {
        let json = #"{"language_code": "en", "language_probability": 0.5, "text": "", "words": []}"#
        let transcript = try ElevenLabsScribeEngine.parse(Data(json.utf8), engineID: "e", engineName: "E")
        #expect(transcript.wordCount == 0)
        #expect(transcript.languageCode == "en")
    }

    @Test("JSON invalide : erreur claire")
    func rejectsInvalidJSON() {
        #expect(throws: TranscriptionError.self) {
            try ElevenLabsScribeEngine.parse(Data("oups".utf8), engineID: "e", engineName: "E")
        }
    }

    @Test("Codes langue ISO 639-3 convertis en 639-1")
    func convertsLanguageCodes() {
        #expect(ElevenLabsScribeEngine.isoLanguageCode("fra") == "fr")
        #expect(ElevenLabsScribeEngine.isoLanguageCode("eng") == "en")
        #expect(ElevenLabsScribeEngine.isoLanguageCode("FR") == "fr")
        #expect(ElevenLabsScribeEngine.isoLanguageCode("xyz") == "xyz")
    }

    @Test("Champs du formulaire : verbatim, diarisation, options et glossaire filtré")
    func buildsFormFields() {
        let options = TranscriptionOptions(
            languageCode: "fr",
            expectedSpeakers: 40,
            keyterms: ["Earfox", "  ", "un terme beaucoup trop long avec plus de cinq mots", "[interdit]", "Claude"]
        )
        let fields = ElevenLabsScribeEngine.formFields(options: options)
        let dict = Dictionary(fields.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
        #expect(dict["model_id"] == "scribe_v3")
        #expect(dict["diarize"] == "true")
        #expect(dict["tag_audio_events"] == "true")
        #expect(dict["timestamps_granularity"] == "word")
        #expect(dict["language_code"] == "fr")
        #expect(dict["num_speakers"] == "32")
        #expect(dict["no_verbatim"] == nil)
        #expect(fields.filter { $0.name == "keyterms" }.map(\.value) == ["Earfox", "Claude"])
    }

    @Test("Sans options : détection automatique, pas de champs facultatifs")
    func buildsMinimalFields() {
        let names = ElevenLabsScribeEngine.formFields(options: .init()).map(\.name)
        #expect(!names.contains("language_code"))
        #expect(!names.contains("num_speakers"))
        #expect(!names.contains("keyterms"))
    }

    @Test("Messages d'erreur du service")
    func readsServiceErrors() {
        let validation = #"{"detail": [{"loc": ["body", "model_id"], "msg": "field required", "type": "missing"}]}"#
        #expect(ElevenLabsScribeEngine.serviceMessage(from: Data(validation.utf8)) == "model_id : field required")

        let quota = #"{"detail": {"status": "quota_exceeded", "message": "Quota dépassé"}}"#
        #expect(ElevenLabsScribeEngine.serviceMessage(from: Data(quota.utf8)) == "Quota dépassé")

        let unauthorized = ElevenLabsScribeEngine.error(status: 401, body: Data())
        #expect(unauthorized.errorDescription?.contains("Réglages") == true)
    }

    @Test("Corps multipart : champs, fichier copié tel quel, fermeture")
    func writesMultipartBody() throws {
        let audio = FileManager.default.temporaryDirectory.appending(path: "earfox-test-\(UUID().uuidString).m4a")
        let payload = Data((0..<10_000).map { UInt8($0 % 251) })
        try payload.write(to: audio)
        defer { try? FileManager.default.removeItem(at: audio) }

        let url = try MultipartBody.write(
            fields: [("model_id", "scribe_v3"), ("keyterms", "Earfox"), ("keyterms", "Claude")],
            fileField: "file", fileURL: audio, boundary: "B0UND"
        )
        defer { try? FileManager.default.removeItem(at: url) }
        let body = try Data(contentsOf: url)
        let text = String(decoding: body, as: UTF8.self)

        #expect(text.hasPrefix("--B0UND\r\nContent-Disposition: form-data; name=\"model_id\"\r\n\r\nscribe_v3\r\n"))
        #expect(text.components(separatedBy: "name=\"keyterms\"").count == 3)
        #expect(text.contains("name=\"file\"; filename=\"\(audio.lastPathComponent)\"\r\nContent-Type: audio/mp4\r\n\r\n"))
        #expect(text.hasSuffix("\r\n--B0UND--\r\n"))
        #expect(body.range(of: payload) != nil)
    }

    @Test("Restes d'envoi : seuls les vieux fichiers earfox-upload-* partent, un envoi en cours est épargné")
    func purgesOnlyOldLeftovers() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appending(path: "earfox-purge-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }

        let leftover = folder.appending(path: "earfox-upload-\(UUID().uuidString).multipart")
        // Une compression en cours dans une autre instance : le fichier vient d'être modifié.
        let compressing = folder.appending(path: "earfox-upload-\(UUID().uuidString).m4a")
        let unrelated = folder.appending(path: "autre-app-\(UUID().uuidString).tmp")
        for file in [leftover, compressing, unrelated] { try Data("x".utf8).write(to: file) }
        let anHourAgo = Date.now.addingTimeInterval(-3600)
        try fm.setAttributes([.modificationDate: anHourAgo], ofItemAtPath: leftover.path)
        try fm.setAttributes([.modificationDate: anHourAgo], ofItemAtPath: unrelated.path)

        MultipartBody.purgeLeftovers(in: folder)

        #expect(!fm.fileExists(atPath: leftover.path))
        #expect(fm.fileExists(atPath: compressing.path))
        #expect(fm.fileExists(atPath: unrelated.path))
        #expect(MultipartBody.leftoverAge >= 5 * 60)
    }
}
