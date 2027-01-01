import Foundation
import Testing
@testable import Earfox

/// Bout en bout sur les enregistrements de test (1 à 6 voix), avec Whisper Small et Large v3 Turbo.
/// N'utilise que les modèles déjà installés : rien n'est téléchargé, déplacé ni supprimé.
/// Lancer avec : TEST_RUNNER_EARFOX_LOCAL_E2E=1 xcodebuild test … -only-testing:EarfoxTests/LocalRobustnessTests
/// Enregistrement privé (jamais versionné) : TEST_RUNNER_EARFOX_PRIVATE_AUDIO=/chemin/audio.m4a, même commande.
@Suite("Transcription locale robuste", .serialized)
struct LocalRobustnessTests {
    nonisolated static let e2eEnabled = ProcessInfo.processInfo.environment["EARFOX_LOCAL_E2E"] == "1"
    nonisolated static let privateAudio = ProcessInfo.processInfo.environment["EARFOX_PRIVATE_AUDIO"].flatMap {
        $0.isEmpty ? nil : URL(fileURLWithPath: $0)
    }

    enum Model: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case base = "openai_whisper-base"
        case small = "openai_whisper-small"
        case large = "openai_whisper-large-v3-v20240930_626MB"

        var testDescription: String {
            switch self {
            case .base: "Whisper Base"
            case .small: "Whisper Small"
            case .large: "Whisper Large v3 Turbo"
            }
        }
    }

    struct Truth: Decodable {
        struct Line: Decodable {
            var speaker: String
            var start: Double
            var end: Double
            var text: String
        }
        var lines: [Line]
    }

    static func engine(_ model: Model) throws -> LocalWhisperEngine {
        let folder = LocalModelManager.whisperFolder(model.rawValue)
        let ready = folder.appending(path: LocalModelManager.readyMarker).path
        try #require(FileManager.default.fileExists(atPath: ready), "\(model.testDescription) n'est pas installé")
        return LocalWhisperEngine(
            modelName: "\(model.testDescription) (test)",
            speechModelFolder: folder,
            tokenizerFolder: LocalModelManager.whisperBase,
            diarizationFolder: LocalModelManager.diarizationBase
        )
    }

    @Test(
        "Enregistrements de test : chaque réplique a du texte, en français, sans générique inventé",
        .enabled(if: LocalRobustnessTests.e2eEnabled),
        .timeLimit(.minutes(30)),
        arguments: [Model.small, .large], ["solo-fr", "duo-court-fr", "reunion3-fr", "reunion4-fr", "reunion6-fr"]
    )
    func fixture(model: Model, name: String) async throws {
        let truth = try JSONDecoder().decode(Truth.self, from: Data(contentsOf: Fixtures.url(name, "truth.json")))
        let engine = try Self.engine(model)

        let start = Date()
        let transcript = try await engine.transcribe(audioURL: Fixtures.url(name, "m4a"), options: .init()) { _ in }
        let seconds = Date().timeIntervalSince(start)

        let all = transcript.segments.flatMap(\.words)
        let realWords = all.filter { !$0.isUntranscribed }
        let marks = transcript.untranscribedPassages
        print("E2E| \(model.testDescription) · \(name) : \(transcript.wordCount) mots, \(marks.count) passage(s) non transcrit(s), langue \(transcript.languageCode ?? "?"), \(transcript.speakerIDs.count) speaker(s), \(String(format: "%.1f", seconds)) s")
        for segment in transcript.segments {
            let text = segment.words.map { $0.isUntranscribed ? "[non transcrit \(TimeFormat.clock($0.start))–\(TimeFormat.clock($0.end))]" : $0.text }
                .joined(separator: " ")
            print("E2E|   [\(String(format: "%5.1f", segment.start))–\(String(format: "%5.1f", segment.end))] \(segment.speakerID): \(text)")
        }

        #expect(transcript.languageCode == "fr")
        // Chaque réplique de la vérité terrain a au moins un vrai mot : un repère « non transcrit » seul ne suffit
        // pas (c'est un filet de sécurité, pas un résultat attendu sur ces enregistrements nets).
        func overlaps(_ word: TranscriptWord, _ line: Truth.Line) -> Bool {
            word.start < line.end && max(word.end, word.start + 0.01) > line.start
        }
        for line in truth.lines where !realWords.contains(where: { overlaps($0, line) }) {
            let onlyMark = marks.contains { overlaps($0, line) }
            Issue.record("Réplique \(onlyMark ? "couverte seulement par un repère" : "sans texte") : [\(line.start)–\(line.end)] \(line.speaker) « \(line.text) »")
        }
        // Aucun générique de sous-titres inventé.
        let invented = realWords.filter {
            $0.text.localizedCaseInsensitiveContains("sous-titr") || $0.text.localizedCaseInsensitiveContains("amara")
        }
        #expect(invented.isEmpty, "Hallucination : \(invented.map(\.text))")
        // La plupart des mots attendus sont là.
        let expected = truth.lines.reduce(0) { $0 + $1.text.split(separator: " ").count }
        #expect(Double(transcript.wordCount) >= 0.7 * Double(expected), "\(transcript.wordCount) mots sur ~\(expected) attendus")
    }

    @Test(
        "Enregistrement privé : pas d'erreur, au moins 40 mots",
        .enabled(if: LocalRobustnessTests.privateAudio != nil),
        .timeLimit(.minutes(30)),
        arguments: Model.allCases
    )
    func privateRecording(model: Model) async throws {
        let url = try #require(Self.privateAudio)
        let engine = try Self.engine(model)
        let transcript = try await engine.transcribe(audioURL: url, options: .init()) { _ in }
        // Contenu privé : seulement des chiffres dans le journal.
        print("E2E| \(model.testDescription) · privé : \(transcript.wordCount) mots, \(transcript.untranscribedPassages.count) passage(s) non transcrit(s), langue \(transcript.languageCode ?? "?"), \(transcript.speakerIDs.count) speaker(s)")
        #expect(transcript.wordCount >= 40)
    }
}
