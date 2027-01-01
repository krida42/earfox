import AVFoundation
import Foundation
import Testing
@testable import Earfox

/// Fixture : dialogue français de 46 s, 2 voix (« Thomas » puis « Amélie », 9 répliques alternées).
/// Copiée dans le bundle de tests : le dossier du projet (~/Documents) est protégé par macOS,
/// l'app hôte des tests ne peut pas le lire directement.
enum Fixtures {
    private final class BundleToken {}

    static var dialogue: URL { url("dialogue-fr", "m4a") }

    /// Un fichier du dossier Fixtures, par exemple `url("duo-court-fr", "truth.json")`.
    static func url(_ name: String, _ ext: String) -> URL {
        let bundle = Bundle(for: BundleToken.self)
        return bundle.url(forResource: name, withExtension: ext)
            ?? bundle.url(forResource: name, withExtension: ext, subdirectory: "Fixtures")
            ?? bundle.bundleURL.appending(path: "Contents/Resources/\(name).\(ext)")
    }
}

@Suite("Pipeline local")
struct LocalPipelineTests {
    @Test("Décodage audio en mono 16 kHz")
    func decodesFixture() async throws {
        let samples = try await AudioDecoder.decodeMono16k(url: Fixtures.dialogue)
        let seconds = Double(samples.count) / AudioDecoder.sampleRate
        #expect(abs(seconds - 46.2) < 0.5)
        let peak = samples.reduce(0) { max($0, abs($1)) }
        #expect(peak > 0.05)
        #expect(peak <= 1.5)
    }

    @Test("Fichier sans piste audio : erreur claire")
    func rejectsNonAudio() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "earfox-\(UUID().uuidString).m4a")
        try Data("pas de l'audio".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        await #expect(throws: TranscriptionError.self) {
            _ = try await AudioDecoder.decodeMono16k(url: url)
        }
    }

    @Test("Catalogue : 3 modèles Whisper dont un recommandé, et la séparation des voix")
    func catalog() {
        let catalog = LocalModelManager.defaultCatalog
        #expect(catalog.filter { $0.kind == .speechToText }.count == 3)
        #expect(catalog.filter { $0.kind == .speechToText && $0.isRecommended }.count == 1)
        #expect(catalog.contains { $0.kind == .diarization })
    }

    /// Bout en bout, avec téléchargement réel des modèles (Whisper Base + diarisation, ~170 Mo).
    /// Lancer avec : TEST_RUNNER_EARFOX_LOCAL_E2E=1 xcodebuild test … -only-testing:EarfoxTests/LocalPipelineTests
    @Test(
        "Transcription locale de bout en bout",
        .enabled(if: ProcessInfo.processInfo.environment["EARFOX_LOCAL_E2E"] == "1"),
        .timeLimit(.minutes(20))
    )
    func endToEnd() async throws {
        let manager = LocalModelManager()
        let whisperID = "openai_whisper-base"
        let diarizationID = LocalModelManager.diarizationModelID

        let installStart = Date()
        if !manager.isInstalled(whisperID) { try await manager.install(whisperID) }
        if !manager.isInstalled(diarizationID) { try await manager.install(diarizationID) }
        let installSeconds = Date().timeIntervalSince(installStart)
        #expect(manager.isInstalled(whisperID))
        #expect(manager.isInstalled(diarizationID))

        let folder = try #require(manager.installedFolder(for: whisperID))
        let engine = LocalWhisperEngine(
            modelName: "Whisper Base (test)",
            speechModelFolder: folder,
            tokenizerFolder: LocalModelManager.whisperBase,
            diarizationFolder: LocalModelManager.diarizationBase
        )

        let phases = PhaseRecorder()
        let start = Date()
        let transcript = try await engine.transcribe(audioURL: Fixtures.dialogue, options: .init()) { update in
            phases.record(update)
        }
        let seconds = Date().timeIntervalSince(start)

        print("E2E| install: \(String(format: "%.1f", installSeconds)) s, transcription: \(String(format: "%.1f", seconds)) s")
        print("E2E| langue: \(transcript.languageCode ?? "?"), mots: \(transcript.wordCount), speakers: \(transcript.speakerIDs)")
        print("E2E| phases: \(phases.summary)")
        for segment in transcript.segments {
            print("E2E| [\(String(format: "%5.1f", segment.start))–\(String(format: "%5.1f", segment.end))] \(segment.speakerID): \(segment.text)")
        }
        for id in [whisperID, diarizationID] {
            print("E2E| taille \(id): \(manager.state(for: id))")
        }

        #expect(transcript.languageCode == "fr")
        #expect(transcript.wordCount > 60)
        #expect(transcript.speakerIDs.count == 2)
        #expect(transcript.segments.count >= 6)
        // Les répliques alternent : deux segments consécutifs n'ont presque jamais le même speaker.
        let alternations = zip(transcript.segments, transcript.segments.dropFirst()).filter { $0.speakerID != $1.speakerID }.count
        #expect(alternations >= 6)
    }

    /// La séparation des voix ne trouve personne (FluidAudio lève `noSpeechDetected`) et l'énergie non plus :
    /// l'erreur claire « aucune parole », pas l'erreur brute de FluidAudio. Modèles installés seulement.
    @Test(
        "Fichier silencieux : « aucune parole détectée »",
        .enabled(if: ProcessInfo.processInfo.environment["EARFOX_LOCAL_E2E"] == "1"),
        .timeLimit(.minutes(5))
    )
    func silentFile() async throws {
        let folder = LocalModelManager.whisperFolder("openai_whisper-base")
        try #require(FileManager.default.fileExists(atPath: folder.appending(path: LocalModelManager.readyMarker).path), "Whisper Base n'est pas installé")
        let url = FileManager.default.temporaryDirectory.appending(path: "earfox-silence-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try Self.writeSilence(to: url, seconds: 4)

        let engine = LocalWhisperEngine(
            modelName: "Whisper Base (test)",
            speechModelFolder: folder,
            tokenizerFolder: LocalModelManager.whisperBase,
            diarizationFolder: LocalModelManager.diarizationBase
        )
        do {
            _ = try await engine.transcribe(audioURL: url, options: .init()) { _ in }
            Issue.record("Une transcription d'un fichier silencieux aurait dû échouer")
        } catch TranscriptionError.emptyTranscript {
            // Attendu.
        }
    }

    /// WAV mono 16 kHz de `seconds` secondes de silence numérique.
    private static func writeSilence(to url: URL, seconds: Int) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let frames = AVAudioFrameCount(16_000 * seconds)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let channel = try #require(buffer.floatChannelData?[0])
        channel.update(repeating: 0, count: Int(frames))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }
}

private nonisolated final class PhaseRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var phases: [TranscriptionProgress.Phase] = []

    func record(_ progress: TranscriptionProgress) {
        lock.lock()
        defer { lock.unlock() }
        if phases.last != progress.phase { phases.append(progress.phase) }
    }

    var summary: String {
        lock.lock()
        defer { lock.unlock() }
        return phases.map { "\($0)" }.joined(separator: " → ")
    }
}

@Suite("Recollage des mots Whisper")
struct WordPieceTests {
    private func piece(_ raw: String, _ start: Double) -> LocalWhisperEngine.WordPiece {
        .init(raw: raw, start: start, end: start + 0.2, confidence: 0.9)
    }

    @Test("Élisions, traits d'union et ponctuation recollés")
    func mergesFrenchPieces() {
        let words = LocalWhisperEngine.mergeWordPieces([
            piece(" merci", 0), piece(" d", 0.3), piece("'avoir", 0.4),
            piece(" les", 1), piece(" non", 1.2), piece("-propres", 1.4), piece(".", 1.6),
            piece(" c", 2), piece("’est", 2.1), piece(" ça", 2.3), piece("?", 2.5),
        ])
        #expect(words.map(\.text) == ["merci", "d'avoir", "les", "non-propres.", "c’est", "ça?"])
        #expect(words[1].start == 0.3)
        #expect(abs(words[1].end - 0.6) < 0.0001)
    }

    @Test("Langues sans espaces : pas de fusion")
    func keepsUnspacedPieces() {
        let words = LocalWhisperEngine.mergeWordPieces([piece("今日", 0), piece("は", 0.2), piece("晴れ", 0.4)])
        #expect(words.count == 3)
    }

    @Test("Jetons spéciaux ignorés")
    func dropsSpecialTokens() {
        let words = LocalWhisperEngine.mergeWordPieces([piece("<|fr|>", 0), piece(" Bonjour", 0.1)])
        #expect(words.map(\.text) == ["Bonjour"])
    }
}
