@preconcurrency import CoreML
@preconcurrency import FluidAudio
import Foundation
import Testing
@testable import Earfox

// MARK: - Règle « voix bien distinctes » (sans modèle)

@Suite("Nombre de voix : règle de décision")
struct VoiceCheckTests {
    typealias Check = SpeakerCounting.VoiceCheck
    typealias Sample = SpeakerCounting.VoiceSample

    /// Empreinte de 256 valeurs dans le plan des deux premiers axes, à l'angle `angle`, avec un léger bruit propre
    /// à chaque empreinte sur les autres axes (comme de vraies empreintes d'une même voix).
    private static func embedding(angle: Double, index: Int) -> [Float] {
        var vector = [Float](repeating: 0, count: 256)
        vector[0] = Float(cos(angle))
        vector[1] = Float(sin(angle))
        vector[2 + index % 200] = 0.05
        return vector
    }

    /// Angle qui place une voix à la distance cosinus `distance` de la voix d'angle 0.
    private static func angle(forDistance distance: Double) -> Double { acos(1 - distance) }

    private static func voice(_ name: String, distance: Double, windows: [Int]) -> [Sample] {
        windows.enumerated().map { index, window in
            Sample(voice: name, window: window, embedding: embedding(angle: angle(forDistance: distance), index: index))
        }
    }

    @Test("Distance cosinus et centroïde normalisé")
    func distances() {
        let a = Check.centroid(of: [[1, 0, 0], [2, 0, 0]])
        let b = Check.centroid(of: [[0, 3, 0]])
        #expect(abs(a[0] - 1) < 1e-9)
        #expect(abs(Check.cosineDistance(a, a)) < 1e-9)
        #expect(abs(Check.cosineDistance(a, b) - 1) < 1e-9)
        let c = Check.centroid(of: Self.voice("C", distance: 0.25, windows: Array(0..<10)).map(\.embedding))
        #expect(abs(Check.cosineDistance(a + [Double](repeating: 0, count: 253), c) - 0.25) < 0.01)
    }

    @Test("Deux voix bien différentes : acceptées, même sans fenêtre commune")
    func farVoices() {
        let samples = Self.voice("A", distance: 0, windows: Array(0..<10)) + Self.voice("B", distance: 0.6, windows: Array(10..<20))
        #expect(Check.accepts(samples, voicesInTurns: ["A", "B"], expected: 2))
    }

    @Test("Une voix coupée en deux : refusée, même si les deux moitiés se croisent")
    func splitVoice() {
        let apart = Self.voice("A", distance: 0, windows: Array(0..<10)) + Self.voice("A2", distance: 0.12, windows: Array(10..<20))
        #expect(!Check.accepts(apart, voicesInTurns: ["A", "A2"], expected: 2))
        let together = Self.voice("A", distance: 0, windows: Array(0..<10)) + Self.voice("A2", distance: 0.12, windows: Array(0..<10))
        #expect(!Check.accepts(together, voicesInTurns: ["A", "A2"], expected: 2))
    }

    @Test("Voix proches et brèves : acceptées si elles se répondent dans au moins 2 fenêtres")
    func closeVoices() {
        let a = Self.voice("A", distance: 0, windows: Array(0..<10))
        let neverTogether = a + Self.voice("B", distance: 0.25, windows: Array(10..<20))
        let onceTogether = a + Self.voice("B", distance: 0.25, windows: Array(9..<19))
        let twiceTogether = a + Self.voice("B", distance: 0.25, windows: Array(8..<18))
        #expect(!Check.accepts(neverTogether, voicesInTurns: ["A", "B"], expected: 2))
        #expect(!Check.accepts(onceTogether, voicesInTurns: ["A", "B"], expected: 2))
        #expect(Check.accepts(twiceTogether, voicesInTurns: ["A", "B"], expected: 2))
    }

    @Test("Moments partagés : fenêtres communes consécutives regroupées")
    func sharedEvents() {
        #expect(Check.sharedEvents(Set(0..<10), Set(10..<20)) == 0)
        #expect(Check.sharedEvents(Set(0..<10), Set(7..<20)) == 1)
        #expect(Check.sharedEvents(Set(0..<30), [2, 3, 4, 20, 21, 40]) == 2)
        #expect(Check.sharedEvents([1, 3, 5], [1, 3, 5]) == 3)
    }

    @Test("Deux grosses voix proches qui ne se croisent qu'une fois : une seule personne")
    func bigVoicesTogetherOnce() {
        let a = Self.voice("A", distance: 0, windows: Array(0..<100))
        // Un seul moment commun (2 fenêtres) sur 100 : un rire ou une voix qui change, pas un échange.
        let once = a + Self.voice("B", distance: 0.25, windows: Array(98..<198))
        #expect(!Check.accepts(once, voicesInTurns: ["A", "B"], expected: 2))
        // Deux moments distincts : deux personnes qui se répondent.
        let twice = a + Self.voice("B", distance: 0.25, windows: [50, 51] + Array(98..<196))
        #expect(Check.accepts(twice, voicesInTurns: ["A", "B"], expected: 2))
        // Un seul long moment (conversation serrée) qui couvre au moins 10 % de la voix la plus rare.
        let dense = a + Self.voice("B", distance: 0.25, windows: Array(90..<190))
        #expect(Check.heardTogether(Set(0..<100), Set(90..<190)))
        #expect(Check.accepts(dense, voicesInTurns: ["A", "B"], expected: 2))
        #expect(!Check.heardTogether(Set(0..<100), Set(91..<191)))
    }

    @Test("Long fichier : au moins 5 empreintes par voix ; fichier court : 2 suffisent")
    func longFileMinimum() {
        let a = Self.voice("A", distance: 0, windows: Array(0..<100))
        let four = a + Self.voice("B", distance: 0.7, windows: Array(200..<204))
        let five = a + Self.voice("B", distance: 0.7, windows: Array(200..<205))
        #expect(!Check.accepts(four, voicesInTurns: ["A", "B"], expected: 2, audioDuration: 600))
        #expect(Check.accepts(five, voicesInTurns: ["A", "B"], expected: 2, audioDuration: 600))
        // Vrai échange de 18 s : la seconde voix n'a que 2 empreintes.
        let short = Self.voice("A", distance: 0, windows: Array(0..<7)) + Self.voice("B", distance: 0.7, windows: [3, 4])
        #expect(Check.accepts(short, voicesInTurns: ["A", "B"], expected: 2, audioDuration: 18))
    }

    @Test("Empreinte moyenne nulle : la voix n'est pas « nettement différente »")
    func zeroCentroid() {
        let a = Self.voice("A", distance: 0, windows: Array(0..<10))
        // B : des empreintes opposées deux à deux, dont la moyenne est nulle (distance 1 en apparence).
        var opposite: [Sample] = []
        for index in 0..<10 {
            var vector = [Float](repeating: 0, count: 256)
            vector[1] = index.isMultiple(of: 2) ? 1 : -1
            opposite.append(Sample(voice: "B", window: 20 + index, embedding: vector))
        }
        let zero = Check.centroid(of: opposite.map(\.embedding))
        #expect(zero.allSatisfy { $0 == 0 })
        #expect(!Check.accepts(a + opposite, voicesInTurns: ["A", "B"], expected: 2))
        // Empreintes toutes nulles : idem.
        let empty = (0..<10).map { Sample(voice: "B", window: 20 + $0, embedding: [Float](repeating: 0, count: 256)) }
        #expect(!Check.accepts(a + empty, voicesInTurns: ["A", "B"], expected: 2))
    }

    @Test("La paire la plus faible décide : 3 voix dont 2 trop proches, refusé")
    func weakestPairDecides() {
        // B à 90° de A ; C presque sur A (refusé), puis à 154° de A et 64° de B (accepté).
        let samples = Self.voice("A", distance: 0, windows: Array(0..<10))
            + Self.voice("B", distance: 1.0, windows: Array(5..<15))
            + Self.voice("C", distance: 0.1, windows: Array(20..<30))
        #expect(!Check.accepts(samples, voicesInTurns: ["A", "B", "C"], expected: 3))
        let distinct = Self.voice("A", distance: 0, windows: Array(0..<10))
            + Self.voice("B", distance: 1.0, windows: Array(5..<15))
            + Self.voice("C", distance: 1.9, windows: Array(20..<30))
        #expect(Check.accepts(distinct, voicesInTurns: ["A", "B", "C"], expected: 3))
    }

    @Test("Une voix trop peu présente n'est pas une personne")
    func minimumSupport() {
        let a = Self.voice("A", distance: 0, windows: Array(0..<10))
        #expect(!Check.accepts(a + Self.voice("B", distance: 0.7, windows: [20]), voicesInTurns: ["A", "B"], expected: 2))
        #expect(Check.accepts(a + Self.voice("B", distance: 0.7, windows: [20, 21]), voicesInTurns: ["A", "B"], expected: 2))
        // Long fichier : 2 empreintes sur 1 000 (moins de 1 %) ne suffisent plus.
        let long = Self.voice("A", distance: 0, windows: Array(0..<998))
        #expect(!Check.accepts(long + Self.voice("B", distance: 0.7, windows: [2000, 2001]), voicesInTurns: ["A", "B"], expected: 2))
        #expect(Check.accepts(long + Self.voice("B", distance: 0.7, windows: Array(2000..<2012)), voicesInTurns: ["A", "B"], expected: 2))
    }

    @Test("Nombre de voix incohérent : refusé")
    func countMismatch() {
        let samples = Self.voice("A", distance: 0, windows: Array(0..<10)) + Self.voice("B", distance: 0.6, windows: Array(10..<20))
        // K-Means a laissé une voix sans tour de parole.
        #expect(!Check.accepts(samples, voicesInTurns: ["A", "B"], expected: 3))
        // Une voix des tours de parole sans aucune empreinte.
        #expect(!Check.accepts(samples, voicesInTurns: ["A", "B", "C"], expected: 3))
        // Les empreintes d'une voix absente des tours (non attribuées) sont ignorées.
        let orphan = samples + Self.voice("S-1", distance: 0.05, windows: [3, 4, 5])
        #expect(Check.accepts(orphan, voicesInTurns: ["A", "B"], expected: 2))
        #expect(!Check.accepts([], voicesInTurns: [], expected: 0))
    }

    @Test("Une seule voix, et empreintes non finies ignorées")
    func singleVoiceAndNaN() {
        var samples = Self.voice("A", distance: 0, windows: Array(0..<5))
        #expect(Check.accepts(samples, voicesInTurns: ["A"], expected: 1))
        samples += Self.voice("B", distance: 0.6, windows: Array(5..<10))
        samples.append(Sample(voice: "B", window: 11, embedding: [Float](repeating: .nan, count: 256)))
        #expect(Check.accepts(samples, voicesInTurns: ["A", "B"], expected: 2))
    }
}

// MARK: - Boucle « une voix de plus » (sans modèle)

/// Regroupements préparés à l'avance, rendus à la demande ; garde la trace des essais.
private nonisolated final class FakeClustering {
    var results: [Int?: DiarizationResult]
    var failures: [Int?: any Error] = [:]
    private(set) var calls: [Int?] = []

    init(_ results: [Int?: DiarizationResult]) { self.results = results }

    func cluster(_ speakers: Int?) throws -> DiarizationResult {
        calls.append(speakers)
        if let failure = failures[speakers] { throw failure }
        guard let result = results[speakers] else {
            throw OfflineDiarizationError.processingFailed("regroupement non prévu par le test")
        }
        return result
    }
}

@Suite("Nombre de voix : boucle du mode Auto")
struct AutoCountTests {
    /// Une voix : un axe propre (deux voix d'axes différents sont à distance 1), éventuellement penchée de
    /// `split` (distance cosinus) vers l'axe suivant : une même voix coupée en deux.
    struct FakeVoice {
        var name: String
        var axis: Int
        var split: Double = 0
        var windows: [Int] = Array(0..<10)
    }

    static func result(_ voices: [FakeVoice]) -> DiarizationResult {
        var segments: [TimedSpeakerSegment] = []
        var chunks: [ChunkEmbedding] = []
        for (order, voice) in voices.enumerated() {
            segments.append(TimedSpeakerSegment(
                speakerId: voice.name, embedding: [],
                startTimeSeconds: Float(order * 5), endTimeSeconds: Float(order * 5 + 4), qualityScore: 1
            ))
            let angle = acos(1 - voice.split)
            for (index, window) in voice.windows.enumerated() {
                var vector = [Float](repeating: 0, count: 256)
                vector[2 * voice.axis] = Float(cos(angle))
                vector[2 * voice.axis + 1] = Float(sin(angle))
                vector[100 + index % 100] = 0.05
                chunks.append(ChunkEmbedding(
                    speakerId: voice.name, chunkIndex: window, speakerIndex: 0,
                    startTimeSeconds: Double(window) * 2, endTimeSeconds: Double(window) * 2 + 10,
                    embedding256: vector
                ))
            }
        }
        return DiarizationResult(segments: segments, chunkEmbeddings: chunks)
    }

    static let a = FakeVoice(name: "A", axis: 0)
    static let b = FakeVoice(name: "B", axis: 1)
    static let c = FakeVoice(name: "C", axis: 2)
    /// A coupée en deux : à 0,1 de A.
    static let aSplit = FakeVoice(name: "A2", axis: 0, split: 0.1)

    private func speakers(_ turns: [TranscriptBuilder.SpeakerTurn]) -> Set<String> { Set(turns.map(\.speaker)) }

    @Test("Une voix de plus tant que toutes sont nettement différentes, arrêt au premier refus")
    func acceptsThenStops() throws {
        let fake = FakeClustering([
            nil: Self.result([Self.a]),
            2: Self.result([Self.a, Self.b]),
            3: Self.result([Self.a, Self.b, Self.aSplit]),
            4: Self.result([Self.a, Self.b, Self.c, FakeVoice(name: "D", axis: 3)]),
        ])
        let turns = try SpeakerCounting.autoTurns(audioDuration: 60) { try fake.cluster($0) }
        #expect(speakers(turns) == ["A", "B"])
        // 4 voix distinctes ne sont jamais essayées : le refus en 3 arrête tout.
        #expect(fake.calls == [nil, 2, 3])
    }

    @Test("Jamais sous le résultat de VBx")
    func vbxFloor() throws {
        // VBx trouve 3 voix, dont deux que la règle refuserait : on les garde ; 4 est refusé.
        let fake = FakeClustering([
            nil: Self.result([Self.a, Self.b, Self.aSplit]),
            4: Self.result([Self.a, Self.b, Self.aSplit, Self.c]),
        ])
        let turns = try SpeakerCounting.autoTurns(audioDuration: 60) { try fake.cluster($0) }
        #expect(speakers(turns) == ["A", "B", "A2"])
        #expect(fake.calls == [nil, 4])
    }

    @Test("Plafond de 10 voix")
    func cap() throws {
        let voices = (0..<12).map { FakeVoice(name: "V\($0)", axis: $0) }
        var results: [Int?: DiarizationResult] = [nil: Self.result([voices[0]])]
        for count in 2...12 { results[count] = Self.result(Array(voices.prefix(count))) }
        let fake = FakeClustering(results)
        let turns = try SpeakerCounting.autoTurns(audioDuration: 60) { try fake.cluster($0) }
        #expect(speakers(turns).count == SpeakerCounting.maxAutoSpeakers)
        #expect(fake.calls == [nil] + (2...10).map(Optional.some))
    }

    @Test("K + 1 sans voix de plus : un essai en K + 2, une fois, jamais au-delà du plafond")
    func skipsDegenerateCandidate() throws {
        // K-Means en 2 ne sépare rien (toujours A seule) : 3 est essayé et accepté, puis 4 est refusé.
        let fake = FakeClustering([
            nil: Self.result([Self.a]),
            2: Self.result([Self.a]),
            3: Self.result([Self.a, Self.b, Self.c]),
            4: Self.result([Self.a, Self.b, Self.c, Self.aSplit]),
        ])
        #expect(speakers(try SpeakerCounting.autoTurns(audioDuration: 60) { try fake.cluster($0) }) == ["A", "B", "C"])
        #expect(fake.calls == [nil, 2, 3, 4])

        // K + 2 refusé lui aussi : on garde VBx, sans autre essai.
        let refused = FakeClustering([
            nil: Self.result([Self.a]),
            2: Self.result([Self.a]),
            3: Self.result([Self.a, Self.b, Self.aSplit]),
        ])
        #expect(speakers(try SpeakerCounting.autoTurns(audioDuration: 60) { try refused.cluster($0) }) == ["A"])
        #expect(refused.calls == [nil, 2, 3])

        // À 9 voix, un essai en 10 sans voix de plus ne mène pas à 11.
        let nine = (0..<9).map { FakeVoice(name: "V\($0)", axis: $0) }
        let capped = FakeClustering([nil: Self.result(nine), 10: Self.result(nine)])
        #expect(speakers(try SpeakerCounting.autoTurns(audioDuration: 60) { try capped.cluster($0) }).count == 9)
        #expect(capped.calls == [nil, 10])
    }

    @Test("Aucune empreinte vocale (silence, « oui » d'une seconde) : aucun tour, sans erreur")
    func noSpeech() throws {
        let fake = FakeClustering([:])
        fake.failures[nil] = OfflineDiarizationError.noSpeechDetected
        #expect(try SpeakerCounting.autoTurns(audioDuration: 2) { try fake.cluster($0) }.isEmpty)
        #expect(fake.calls == [nil])

        // Une autre erreur du regroupement par défaut remonte.
        let broken = FakeClustering([:])
        broken.failures[nil] = OfflineDiarizationError.processingFailed("test")
        #expect(throws: OfflineDiarizationError.self) {
            _ = try SpeakerCounting.autoTurns(audioDuration: 60) { try broken.cluster($0) }
        }
    }

    @Test("Un essai en K + 1 qui échoue garde le résultat déjà retenu")
    func candidateFailure() throws {
        let fake = FakeClustering([nil: Self.result([Self.a, Self.b])])
        fake.failures[3] = OfflineDiarizationError.processingFailed("test")
        #expect(speakers(try SpeakerCounting.autoTurns(audioDuration: 60) { try fake.cluster($0) }) == ["A", "B"])
        #expect(fake.calls == [nil, 3])
    }
}

// MARK: - Bout en bout, avec le modèle de diarisation installé

/// Enregistrements de test du bundle (voir `Fixtures/README.md`) et leur vérité terrain.
nonisolated enum FixtureFiles {
    private final class BundleToken {}

    static func url(_ name: String, _ ext: String) -> URL {
        let bundle = Bundle(for: BundleToken.self)
        return bundle.url(forResource: name, withExtension: ext)
            ?? bundle.url(forResource: name, withExtension: ext, subdirectory: "Fixtures")
            ?? bundle.bundleURL.appending(path: "Contents/Resources/\(name).\(ext)")
    }

    struct Truth: Decodable {
        struct Line: Decodable {
            var speaker: String
            var start: Double
            var end: Double
        }
        var speakers: [String]
        var lines: [Line]
    }

    static func truth(_ name: String) throws -> Truth {
        try JSONDecoder().decode(Truth.self, from: Data(contentsOf: url("\(name).truth", "json")))
    }
}

/// Répliques bien attribuées : chaque réplique prend la voix qui la recouvre le plus, puis chaque voix est associée
/// à une personne (les paires les plus fréquentes d'abord, une voix et une personne au plus une fois).
nonisolated enum LineScore {
    static func correctLines(turns: [TranscriptBuilder.SpeakerTurn], truth: FixtureFiles.Truth) -> Int {
        let labels: [String?] = truth.lines.map { line in
            var overlap: [String: Double] = [:]
            for turn in turns {
                let shared = min(line.end, turn.end) - max(line.start, turn.start)
                if shared > 0 { overlap[turn.speaker, default: 0] += shared }
            }
            return overlap.max { $0.value < $1.value }?.key
        }
        var counts: [String: Int] = [:]
        var order: [String] = []
        for (label, line) in zip(labels, truth.lines) {
            guard let label else { continue }
            let key = label + "\u{1}" + line.speaker
            if counts[key] == nil { order.append(key) }
            counts[key, default: 0] += 1
        }
        let ranked = order.enumerated()
            .sorted { counts[$0.element]! != counts[$1.element]! ? counts[$0.element]! > counts[$1.element]! : $0.offset < $1.offset }
            .map(\.element)
        var mapping: [String: String] = [:]
        var usedPeople = Set<String>()
        for key in ranked {
            let parts = key.split(separator: "\u{1}").map(String.init)
            guard mapping[parts[0]] == nil, !usedPeople.contains(parts[1]) else { continue }
            mapping[parts[0]] = parts[1]
            usedPeople.insert(parts[1])
        }
        return zip(labels, truth.lines).filter { label, line in label.flatMap { mapping[$0] } == line.speaker }.count
    }
}

/// Charge la diarisation installée, sans réseau ni écriture (même lecture que `LocalWhisperEngine`).
enum InstalledDiarization {
    static func models() throws -> OfflineDiarizerModels {
        let folder = LocalModelManager.diarizationFolder
        try #require(
            FileManager.default.fileExists(atPath: folder.appending(path: LocalModelManager.readyMarker).path),
            "Séparation des voix non installée : l'installer dans Réglages › Modèles."
        )
        let names = ModelNames.OfflineDiarizer.self
        func model(_ file: String, units: MLComputeUnits) throws -> MLModel {
            let configuration = MLModelConfiguration()
            configuration.computeUnits = units
            return try MLModel(contentsOf: folder.appending(path: file), configuration: configuration)
        }
        let data = try Data(contentsOf: folder.appending(path: names.pldaParameters))
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let tensors = try #require(root["tensors"] as? [String: Any])
        let psi = try #require(tensors["psi"] as? [String: Any])
        let base64 = try #require(psi["data_base64"] as? String)
        let decoded = try #require(Data(base64Encoded: base64, options: [.ignoreUnknownCharacters]))
        var floats = [Float](repeating: 0, count: decoded.count / MemoryLayout<Float>.size)
        _ = floats.withUnsafeMutableBytes { decoded.copyBytes(to: $0) }
        return OfflineDiarizerModels(
            segmentationModel: try model(names.segmentationPath, units: .all),
            fbankModel: try model(names.fbankPath, units: .cpuOnly),
            embeddingModel: try model(names.embeddingPath, units: .all),
            pldaRhoModel: try model(names.pldaRhoPath, units: .all),
            pldaPsi: floats.map(Double.init),
            compilationDuration: 0
        )
    }

    /// Tours de parole d'un fichier, avec le temps de diarisation.
    static func turns(of url: URL, expectedSpeakers: Int?) async throws -> (turns: [TranscriptBuilder.SpeakerTurn], seconds: Double) {
        let samples = try await AudioDecoder.decodeMono16k(url: url)
        let models = try models()
        let start = Date()
        let turns = try await SpeakerCounting.turns(samples: samples, models: models, expectedSpeakers: expectedSpeakers) { _ in }
        return (turns, Date().timeIntervalSince(start))
    }
}

/// Un enregistrement de test et ce qu'on en attend.
nonisolated struct SpeakerCountingCase: Sendable, CustomTestStringConvertible {
    var file: String
    /// Nombre imposé, ou nil pour le mode Auto.
    var forced: Int?
    var expectedCount: ClosedRange<Int>
    /// Répliques bien attribuées au minimum (nil : pas de vérité terrain).
    var minimumCorrectLines: Int?

    var testDescription: String { "\(file) \(forced.map { "imposé à \($0)" } ?? "auto")" }

    /// Mesures du 10 décembre 2026 (Auto, avant → après) : solo 1 → 1 (6/6), duo-court 2 → 2 (2/3),
    /// réunion à 3 : 1 (3/9) → 3 (7/9), à 4 : 2 (7/13) → 4 (11/13), à 6 : 2 (6/17) → 5 (13/17).
    /// Les planchers des réunions gardent une réplique de marge.
    static let auto: [SpeakerCountingCase] = [
        .init(file: "solo-fr", expectedCount: 1...1, minimumCorrectLines: 6),
        .init(file: "duo-court-fr", expectedCount: 2...2, minimumCorrectLines: 2),
        .init(file: "dialogue-fr", expectedCount: 2...2),
        .init(file: "reunion3-fr", expectedCount: 3...3, minimumCorrectLines: 6),
        .init(file: "reunion4-fr", expectedCount: 4...4, minimumCorrectLines: 10),
        .init(file: "reunion6-fr", expectedCount: 4...6, minimumCorrectLines: 12),
    ]

    /// Nombre imposé : doit rester aussi fiable qu'avant (3 → 7/9, 4 → 11/13, 6 → 12/17).
    static let forcedCases: [SpeakerCountingCase] = [
        .init(file: "solo-fr", forced: 1, expectedCount: 1...1, minimumCorrectLines: 6),
        .init(file: "duo-court-fr", forced: 2, expectedCount: 2...2, minimumCorrectLines: 2),
        .init(file: "reunion3-fr", forced: 3, expectedCount: 3...3, minimumCorrectLines: 6),
        .init(file: "reunion4-fr", forced: 4, expectedCount: 4...4, minimumCorrectLines: 10),
        .init(file: "reunion6-fr", forced: 6, expectedCount: 6...6, minimumCorrectLines: 11),
    ]
}

/// Lancer avec : TEST_RUNNER_EARFOX_LOCAL_E2E=1 xcodebuild test … -only-testing:EarfoxTests/SpeakerCountingEndToEndTests
@Suite(
    "Nombre de voix : bout en bout",
    .enabled(if: ProcessInfo.processInfo.environment["EARFOX_LOCAL_E2E"] == "1"),
    .serialized,
    .timeLimit(.minutes(10))
)
struct SpeakerCountingEndToEndTests {
    @Test("Mode Auto", arguments: SpeakerCountingCase.auto)
    func auto(_ testCase: SpeakerCountingCase) async throws {
        try await check(testCase)
    }

    @Test("Nombre imposé", arguments: SpeakerCountingCase.forcedCases)
    func forced(_ testCase: SpeakerCountingCase) async throws {
        try await check(testCase)
    }

    @Test("Silence : aucun tour, sans erreur (Auto et nombre imposé)", arguments: [nil, 2] as [Int?])
    func silence(forced: Int?) async throws {
        let models = try InstalledDiarization.models()
        let samples = [Float](repeating: 0, count: Int(AudioDecoder.sampleRate) * 5)
        let turns = try await SpeakerCounting.turns(samples: samples, models: models, expectedSpeakers: forced) { _ in }
        #expect(turns.isEmpty)
    }

    private func check(_ testCase: SpeakerCountingCase) async throws {
        let (turns, seconds) = try await InstalledDiarization.turns(
            of: FixtureFiles.url(testCase.file, "m4a"),
            expectedSpeakers: testCase.forced
        )
        let count = Set(turns.map(\.speaker)).count
        var lines = "-"
        if let minimum = testCase.minimumCorrectLines {
            let truth = try FixtureFiles.truth(testCase.file)
            let correct = LineScore.correctLines(turns: turns, truth: truth)
            lines = "\(correct)/\(truth.lines.count)"
            #expect(correct >= minimum, "\(correct) répliques bien attribuées")
        }
        print("SPK| \(testCase.testDescription) : \(count) voix, répliques \(lines), \(String(format: "%.2f", seconds)) s")
        #expect(testCase.expectedCount.contains(count), "\(count) voix")
    }
}

/// Vrai enregistrement de 18 s à 2 voix, jamais copié dans le dépôt. Lancer avec :
/// TEST_RUNNER_EARFOX_PRIVATE_AUDIO="<chemin>/audio.m4a" xcodebuild test … -only-testing:EarfoxTests/PrivateRecordingTests
@Suite(
    "Nombre de voix : enregistrement privé",
    .enabled(if: ProcessInfo.processInfo.environment["EARFOX_PRIVATE_AUDIO"].map { !$0.isEmpty } ?? false)
)
struct PrivateRecordingTests {
    @Test("Deux personnes en mode Auto")
    func twoPeople() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["EARFOX_PRIVATE_AUDIO"])
        let (turns, seconds) = try await InstalledDiarization.turns(of: URL(fileURLWithPath: path), expectedSpeakers: nil)
        let count = Set(turns.map(\.speaker)).count
        print("SPK| enregistrement privé auto : \(count) voix, \(String(format: "%.2f", seconds)) s")
        #expect(count == 2)
    }
}
