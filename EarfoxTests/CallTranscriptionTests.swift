import Foundation
import Testing
@testable import Earfox

// Transcription d'un appel : deux pistes transcrites à part, fusionnées (voix jamais mélangées), écho résiduel
// retiré, « Toi », avancement d'ensemble. Faux moteur, bibliothèque temporaire : aucun vrai moteur, aucune capture.

// MARK: - Outils

nonisolated enum CallTestData {
    /// Mots espacés de `step` secondes à partir de `start`, chacun durant `step − 0,05` s.
    static func words(_ text: String, from start: TimeInterval, step: TimeInterval = 0.4) -> [TranscriptWord] {
        text.split(separator: " ").enumerated().map { index, piece in
            let begin = start + Double(index) * step
            return TranscriptWord(text: String(piece), start: begin, end: begin + step - 0.05)
        }
    }

    static func segment(_ speaker: String, _ text: String, from start: TimeInterval, step: TimeInterval = 0.4) -> TranscriptSegment {
        TranscriptSegment(speakerID: speaker, words: words(text, from: start, step: step))
    }

    /// Segment aux horodatages donnés mot par mot.
    static func timed(_ speaker: String, _ items: [(String, TimeInterval)]) -> TranscriptSegment {
        TranscriptSegment(speakerID: speaker, words: items.map { TranscriptWord(text: $0.0, start: $0.1, end: $0.1 + 0.3) })
    }

    static func transcript(_ segments: [TranscriptSegment], language: String? = "fr") -> Transcript {
        Transcript(engineID: "test.tracks", engineName: "Faux moteur", languageCode: language, segments: segments)
    }

    static func texts(_ segments: [TranscriptSegment]) -> [String] { segments.map(\.text) }
}

/// Faux moteur pour les pistes : répond selon le nom du fichier reçu (`mic.m4a`, `system.m4a`, `audio.m4a`),
/// peut attendre une barrière, envoyer des avancements, échouer. Garde les fichiers et options reçus.
nonisolated final class TrackFakeEngine: TranscriptionEngine, @unchecked Sendable {
    enum Reply: Sendable {
        case transcript(Transcript)
        case failure(TranscriptionError)
    }

    let id = "test.tracks"
    let displayName = "Faux moteur"
    private let replies: [String: Reply]
    private let gates: [String: TestGate]
    private let steps: [String: [TranscriptionProgress]]
    private let lock = NSLock()
    private var calls: [(file: String, options: TranscriptionOptions)] = []
    private var running = 0
    private var maxRunning = 0

    init(replies: [String: Reply], gates: [String: TestGate] = [:], steps: [String: [TranscriptionProgress]] = [:]) {
        self.replies = replies
        self.gates = gates
        self.steps = steps
    }

    var receivedFiles: [String] { lock.withLock { calls.map(\.file) } }
    func options(for file: String) -> TranscriptionOptions? { lock.withLock { calls.first { $0.file == file }?.options } }
    var maxConcurrent: Int { lock.withLock { maxRunning } }

    func transcribe(
        audioURL: URL,
        options: TranscriptionOptions,
        progress: @escaping @Sendable (TranscriptionProgress) -> Void
    ) async throws -> Transcript {
        let file = audioURL.lastPathComponent
        lock.withLock {
            calls.append((file, options))
            running += 1
            maxRunning = max(maxRunning, running)
        }
        defer { lock.withLock { running -= 1 } }
        for step in steps[file] ?? [] { progress(step) }
        if let gate = gates[file] { try await gate.wait() }
        try Task.checkCancellation()
        switch replies[file] {
        case .transcript(let transcript): return transcript
        case .failure(let error): throw error
        case nil: throw TranscriptionError.audioUnreadable("fichier inattendu : \(file)")
        }
    }
}

// MARK: - Fusion (pure)

@Suite("Appel : fusion des deux pistes")
struct CallMergeTests {
    typealias Make = CallTestData

    @Test("Numérotation par piste, voix jamais mélangées, ordre et horodatages")
    func mergesTwoTracks() {
        let micA = Make.segment("S1", "Bonjour à tous je vous présente le projet", from: 0)
        let micB = Make.segment("S1", "Merci pour ta question", from: 10)
        let callC = Make.segment("S1", "Super merci", from: 1.4)
        let callD = Make.segment("S2", "J'ai une question", from: 5)

        let merged = CallTranscriptMerger.merge(microphone: [micB, micA], system: [callD, callC])
        #expect(merged.microphoneSpeakerIDs == ["S1"])
        // La voix « S1 » de l'appel devient S2 : jamais confondue avec celle du micro.
        #expect(merged.systemSpeakerIDs == ["S2", "S3"])
        #expect(merged.segments.map(\.speakerID) == ["S1", "S2", "S1", "S3", "S1"])
        // Le segment du micro est coupé là où l'appel répond, au premier mot qui commence après.
        #expect(Make.texts(merged.segments) == [
            "Bonjour à tous je",
            "Super merci",
            "vous présente le projet",
            "J'ai une question",
            "Merci pour ta question",
        ])
        #expect(merged.segments.map(\.start) == [0, 1.4, 1.6, 5, 10])
        // Aucun mot perdu ni déplacé dans le temps.
        let allWords = merged.segments.flatMap(\.words).sorted { $0.start < $1.start }
        let original = [micA, micB, callC, callD].flatMap(\.words).sorted { $0.start < $1.start }
        #expect(allWords == original)
        // Le premier morceau garde l'identifiant du segment d'origine.
        #expect(merged.segments[0].id == micA.id)

        let speakers = CallTranscriptMerger.makeSpeakers(merged)
        #expect(speakers.map(\.id) == ["S1", "S2", "S3"])
        #expect(speakers.map(\.colorIndex) == [0, 1, 2])
    }

    @Test("L'appel parle d'abord : la numérotation suit quand même les pistes (micro d'abord)")
    func callSpeaksFirst() {
        let merged = CallTranscriptMerger.merge(
            microphone: [Make.segment("speaker_1", "Oui c'est moi", from: 3), Make.segment("speaker_0", "Et moi aussi", from: 8)],
            system: [Make.segment("A", "Allô tu m'entends", from: 0)]
        )
        #expect(merged.microphoneSpeakerIDs == ["S1", "S2"])
        #expect(merged.systemSpeakerIDs == ["S3"])
        #expect(merged.segments.map(\.speakerID) == ["S3", "S1", "S2"])
    }

    @Test("Une piste vide : l'autre seule, numérotée depuis S1")
    func oneEmptyTrack() {
        let merged = CallTranscriptMerger.merge(microphone: [], system: [Make.segment("S1", "Bonjour", from: 0), Make.segment("S2", "Salut", from: 1)])
        #expect(merged.microphoneSpeakerIDs.isEmpty)
        #expect(merged.systemSpeakerIDs == ["S1", "S2"])
        #expect(merged.segments.count == 2)
    }

    @Test("Fusion d'un appel : langue de la piste la plus bavarde, échec si les deux pistes sont vides")
    func mergeCall() throws {
        let mic = Make.transcript([Make.segment("S1", "Hello", from: 0)], language: "en")
        let call = Make.transcript([Make.segment("S1", "Bonjour à toi aussi", from: 1)], language: "fr")
        let result = try TranscriptionCoordinator.mergeCall(microphone: mic, system: call)
        #expect(result.transcript.languageCode == "fr")
        #expect(result.transcript.engineID == "test.tracks")
        #expect(result.transcript.speakerIDs == ["S1", "S2"])
        #expect(throws: TranscriptionError.self) { try TranscriptionCoordinator.mergeCall(microphone: nil, system: nil) }
    }

    @Test("Options par piste : voix Auto au micro, N − k (au moins 1) à l'appel, langue de la première piste")
    func trackOptions() {
        let base = TranscriptionOptions(languageCode: nil, expectedSpeakers: 4, keyterms: ["Earfox"])
        let mic = Make.transcript([Make.segment("S1", "Hello there", from: 0), Make.segment("S2", "Hi", from: 2)], language: "en")
        let micOptions = TranscriptionCoordinator.trackOptions(for: .microphone, base: base, done: [])
        #expect(micOptions.expectedSpeakers == nil && micOptions.languageCode == nil && micOptions.keyterms == ["Earfox"])
        let callOptions = TranscriptionCoordinator.trackOptions(for: .system, base: base, done: [(.microphone, mic)])
        #expect(callOptions.expectedSpeakers == 2)
        #expect(callOptions.languageCode == "en")
        // Micro non transcrit : k = 0 ; jamais moins d'une voix.
        #expect(TranscriptionCoordinator.trackOptions(for: .system, base: base, done: []).expectedSpeakers == 4)
        let two = TranscriptionOptions(expectedSpeakers: 2)
        #expect(TranscriptionCoordinator.trackOptions(for: .system, base: two, done: [(.microphone, mic)]).expectedSpeakers == 1)
        // Langue imposée : jamais remplacée ; piste sans parole : sa langue n'est pas reprise.
        let forced = TranscriptionCoordinator.trackOptions(for: .system, base: TranscriptionOptions(languageCode: "fr"), done: [(.microphone, mic)])
        #expect(forced.languageCode == "fr")
        let silent = TranscriptionCoordinator.trackOptions(for: .microphone, base: TranscriptionOptions(), done: [(.system, Make.transcript([], language: "de"))])
        #expect(silent.languageCode == nil)
    }

    @Test("Ordre des pistes : micro d'abord si N est imposé, sinon la plus bavarde si la langue est en Auto")
    func trackPlan() {
        let mic = TranscriptionCoordinator.CallTrack(track: .microphone, url: URL(filePath: "/tmp/mic.m4a"))
        let call = TranscriptionCoordinator.CallTrack(track: .system, url: URL(filePath: "/tmp/system.m4a"))
        let plan = TranscriptionCoordinator.plan
        #expect(plan([call, mic], TranscriptionOptions(expectedSpeakers: 3), false, [.system: 90, .microphone: 10]) == ([mic, call], true))
        #expect(plan([mic, call], TranscriptionOptions(), false, [.system: 90, .microphone: 10]).order == [call, mic])
        #expect(plan([mic, call], TranscriptionOptions(), false, [.system: 5, .microphone: 60]) == ([mic, call], true))
        // Sans estimation : l'appel d'abord.
        #expect(plan([mic, call], TranscriptionOptions(), true, [:]).order == [call, mic])
        // Langue imposée, voix en Auto : en même temps en ligne, l'une après l'autre en local.
        #expect(plan([mic, call], TranscriptionOptions(languageCode: "fr"), false, [:]) == ([mic, call], false))
        #expect(plan([mic, call], TranscriptionOptions(languageCode: "fr"), true, [:]).oneAtATime)
    }
}

// MARK: - Écho résiduel

@Suite("Appel : écho résiduel")
struct EchoFilterTests {
    typealias Make = CallTestData

    /// Ce que dit l'appel pendant une session où le micro le répète (écho avéré).
    static let callSentences = [
        Make.segment("S1", "on se retrouve demain à dix heures", from: 10),
        Make.segment("S1", "je t'envoie le lien par mail tout de suite", from: 20),
        Make.segment("S1", "et tu me dis si ça te convient", from: 30),
    ]

    /// Les mêmes phrases au micro, décalées de `lag` secondes, sous la voix "S2".
    static func echo(lag: TimeInterval) -> [TranscriptSegment] {
        callSentences.map { sentence in
            TranscriptSegment(speakerID: "S2", words: sentence.words.map {
                TranscriptWord(text: $0.text, start: $0.start + lag, end: $0.end + lag)
            })
        }
    }

    static func texts(_ microphone: [TranscriptSegment], _ call: [TranscriptSegment]) -> [String] {
        Make.texts(EchoFilter.removeEcho(from: microphone, heardIn: call))
    }

    @Test("Normalisation : casse, accents, ponctuation")
    func normalization() {
        #expect(EchoFilter.normalized("D'accord,") == "daccord")
        #expect(EchoFilter.normalized("À") == "a")
        #expect(EchoFilter.normalized("…") == "")
        #expect(EchoFilter.isClose("pense", "penses"))
        #expect(!EchoFilter.isClose("oui", "out"))
    }

    @Test("Écho avéré retiré ; la vraie parole autour reste, « d'accord » dit en même temps aussi")
    func removesEcho() {
        let mic = [Make.segment("S1", "Bonjour", from: 0)] + Self.echo(lag: 0.1) + [
            Make.segment("S1", "parfait à demain", from: 13.5),
            Make.segment("S1", "D'accord", from: 40.1),
        ]
        let call = Self.callSentences + [Make.segment("S1", "d'accord", from: 40)]
        #expect(Self.texts(mic, call) == ["Bonjour", "parfait à demain", "D'accord"])

        // La voix « fantôme » du micro (l'écho) disparaît : le micro n'a plus qu'une voix.
        let merged = CallTranscriptMerger.merge(microphone: mic, system: call)
        #expect(merged.microphoneSpeakerIDs == ["S1"])
        #expect(merged.systemSpeakerIDs == ["S2"])
    }

    @Test("Écho mal transcrit (similarité forte, 5 mots alignés) : retiré, mots déformés compris")
    func removesSimilarEcho() {
        let call = [Make.segment("S1", "je pense qu'on peut y aller maintenant", from: 50)] + Self.callSentences
        let mic = Self.echo(lag: 0.1) + [
            Make.timed("S1", [("je", 50.1), ("pense", 50.5), ("que", 50.9), ("on", 51.1), ("peut", 51.3), ("aller", 52.05), ("maintenant", 52.5)]),
            Make.segment("S1", "très bien", from: 54),
        ]
        #expect(Self.texts(mic, call) == ["très bien"])
    }

    @Test("Fenêtre causale : un micro en avance, ou en retard de plus de 0,4 s, n'est pas de l'écho")
    func causalWindow() {
        #expect(Self.texts(Self.echo(lag: 0.3), Self.callSentences).isEmpty)
        #expect(Self.texts(Self.echo(lag: -0.2), Self.callSentences).count == 3)
        #expect(Self.texts(Self.echo(lag: 0.6), Self.callSentences).count == 3)
    }

    // Les quatre cas du relecteur : la parole de l'utilisateur est gardée.

    @Test("Relecteur 1 : « Non mais c'est pas ça » pendant que l'appel dit « mais c'est ça »")
    func crosstalk() {
        let mic = [Make.timed("A", [("Non", 0.0), ("mais", 0.3), ("c'est", 0.6), ("pas", 0.9), ("ça.", 1.2)])]
        let call = [Make.timed("B", [("Mais", 0.2), ("c'est", 0.5), ("ça", 0.8)])]
        #expect(Self.texts(mic, call) == ["Non mais c'est pas ça."])
    }

    @Test("Relecteur 2 : « Merci, bonne journée, au revoir » dit en même temps que l'appel")
    func goodbyeInUnison() {
        let mic = [Make.timed("A", [("Merci,", 100.2), ("bonne", 100.6), ("journée,", 100.9), ("au", 101.3), ("revoir !", 101.5)])]
        let call = [Make.timed("B", [("Merci", 100.0), ("bonne", 100.4), ("journée", 100.7), ("au", 101.1), ("revoir", 101.3)])]
        #expect(Self.texts(mic, call) == ["Merci, bonne journée, au revoir !"])
    }

    @Test("Relecteur 3 : le micro en avance sur l'appel (impossible pour un écho)")
    func microphoneAhead() {
        let mic = [Make.timed("A", [("je", 0.0), ("pense", 0.3), ("que", 0.6), ("oui", 0.9)])]
        let call = [Make.timed("B", [("je", 0.45), ("pense", 0.75), ("que", 1.05)])]
        #expect(Self.texts(mic, call) == ["je pense que oui"])
    }

    @Test("Relecteur 4 : l'utilisateur finit la phrase de l'autre en même temps")
    func finishesSentence() {
        let mic = [Make.timed("A", [("oui", 2.0), ("c'est", 2.3), ("une", 2.5), ("bonne", 2.7), ("idée", 3.0)])]
        let call = [Make.timed("B", [("je", 1.0), ("pense", 1.3), ("que", 1.6), ("c'est", 1.9), ("une", 2.2), ("bonne", 2.5), ("idée", 2.8)])]
        #expect(Self.texts(mic, call) == ["oui c'est une bonne idée"])
    }

    @Test("Gardés : répétition décalée, « oui » isolés, « oui oui oui », intervention au milieu de l'écho")
    func keepsRealSpeech() {
        let call = Self.callSentences + [
            Make.segment("S1", "le code est quatre deux sept", from: 40),
            Make.segment("S1", "oui oui oui", from: 50),
            Make.segment("S1", "oui", from: 55),
            Make.segment("S1", "on se retrouve demain à dix heures", from: 60),
        ]
        let mic = Self.echo(lag: 0.1) + [
            // L'utilisateur répète le code 2,6 s plus tard : ce n'est pas de l'écho.
            Make.segment("S1", "le code est quatre deux sept", from: 42.6),
            Make.segment("S1", "oui oui oui", from: 50.05),
            Make.segment("S1", "oui", from: 55.1),
            // Écho, avec un « ouais » de l'utilisateur au milieu, que l'appel ne dit pas.
            Make.timed("S1", [("on", 60.1), ("se", 60.5), ("retrouve", 60.9), ("ouais", 61.1), ("demain", 61.3), ("à", 61.7), ("dix", 62.1), ("heures", 62.5)]),
        ]
        #expect(Self.texts(mic, call) == ["le code est quatre deux sept", "oui oui oui", "oui", "ouais"])
    }

    @Test("Sons et passages non transcrits du micro jamais retirés")
    func keepsEventsAndUntranscribed() {
        var mic = Self.echo(lag: 0.1)
        mic[0].words.insert(TranscriptWord(text: "(rires)", start: 10.2, end: 10.3, kind: .audioEvent), at: 1)
        mic[0].words.append(.untranscribed(start: 13, end: 14))
        let cleaned = EchoFilter.removeEcho(from: mic, heardIn: Self.callSentences)
        #expect(cleaned.count == 1)
        #expect(cleaned[0].words.map(\.kind) == [.audioEvent, .untranscribed])
    }

    @Test("Sans appel, rien n'est retiré")
    func nothingToCompare() {
        let mic = Self.echo(lag: 0.1)
        #expect(EchoFilter.removeEcho(from: mic, heardIn: []) == mic)
    }
}

// MARK: - « Toi »

@Suite("Appel : « Toi »")
struct UserNameSuggestionTests {
    static let speakers = [Speaker(id: "S1", colorIndex: 0), Speaker(id: "S2", colorIndex: 1)]

    @Test("Une seule voix au micro et un prénom : elle le reçoit")
    func namesSingleVoice() {
        let result = CallTranscriptMerger.suggestingUserName("  Alex ", microphoneSpeakerIDs: ["S1"], in: Self.speakers)
        #expect(result.map(\.name) == ["Alex", nil])
    }

    @Test("Jamais : plusieurs voix au micro, prénom vide, aucune voix au micro")
    func skips() {
        #expect(CallTranscriptMerger.suggestingUserName("Alex", microphoneSpeakerIDs: ["S1", "S2"], in: Self.speakers) == Self.speakers)
        #expect(CallTranscriptMerger.suggestingUserName(" ", microphoneSpeakerIDs: ["S1"], in: Self.speakers) == Self.speakers)
        #expect(CallTranscriptMerger.suggestingUserName(nil, microphoneSpeakerIDs: ["S1"], in: Self.speakers) == Self.speakers)
        #expect(CallTranscriptMerger.suggestingUserName("Alex", microphoneSpeakerIDs: [], in: Self.speakers) == Self.speakers)
    }

    @Test("Jamais à la place d'un nom déjà là, ni en double")
    func keepsExistingNames() {
        var named = Self.speakers
        named[0].name = "Moi"
        #expect(CallTranscriptMerger.suggestingUserName("Alex", microphoneSpeakerIDs: ["S1"], in: named) == named)
        var taken = Self.speakers
        taken[1].name = "àlex"
        #expect(CallTranscriptMerger.suggestingUserName("Alex", microphoneSpeakerIDs: ["S1"], in: taken) == taken)
    }

    @Test("Réglage : clé user.firstName, vide = absent")
    func setting() throws {
        let defaults = try #require(UserDefaults(suiteName: "earfox-call-tests-\(UUID().uuidString)"))
        #expect(UserSettings.firstNameKey == "user.firstName")
        #expect(UserSettings.firstName(in: defaults) == nil)
        defaults.set("   ", forKey: UserSettings.firstNameKey)
        #expect(UserSettings.firstName(in: defaults) == nil)
        defaults.set(" Alex ", forKey: UserSettings.firstNameKey)
        #expect(UserSettings.firstName(in: defaults) == "Alex")
    }
}

// MARK: - Avancement et mots clés (purs)

@Suite("Appel : avancement d'ensemble, mots clés de Whisper")
struct CallProgressTests {
    @Test("L'une après l'autre : la piste 1 sur 2 occupe la première moitié")
    func sequential() {
        var progress = MultiTrackProgress(trackCount: 2, oneAtATime: true)
        #expect(progress.combined == TranscriptionProgress(.preparing))
        progress.update(0, TranscriptionProgress(.identifyingSpeakers, fraction: 0.4))
        #expect(progress.combined == TranscriptionProgress(.identifyingSpeakers, fraction: 0.2))
        progress.update(0, TranscriptionProgress(.transcribing, fraction: 1))
        #expect(progress.combined == TranscriptionProgress(.transcribing, fraction: 0.5))
        progress.finish(0)
        // Mise à jour en retard de la piste terminée : ignorée.
        let lateAccepted = progress.update(0, TranscriptionProgress(.finishing))
        #expect(!lateAccepted)
        #expect(progress.combined == TranscriptionProgress(.preparing))
        progress.update(1, TranscriptionProgress(.transcribing, fraction: 0.5))
        #expect(progress.combined == TranscriptionProgress(.transcribing, fraction: 0.75))
        // Une piste ne recule jamais.
        let backwardsAccepted = progress.update(1, TranscriptionProgress(.transcribing, fraction: 0.2))
        #expect(!backwardsAccepted)
        progress.finish(1)
        #expect(progress.combined == TranscriptionProgress(.finishing))
    }

    @Test("En même temps : phase de la piste la moins avancée, moyenne des pistes")
    func parallel() {
        var progress = MultiTrackProgress(trackCount: 2, oneAtATime: false)
        progress.update(0, TranscriptionProgress(.uploading, fraction: 0.8))
        // L'autre piste n'a encore rien dit : préparation, sans fraction.
        #expect(progress.combined == TranscriptionProgress(.preparing))
        progress.update(1, TranscriptionProgress(.uploading, fraction: 0.2))
        #expect(progress.combined == TranscriptionProgress(.uploading, fraction: 0.5))
        progress.update(0, TranscriptionProgress(.transcribing))
        #expect(progress.combined == TranscriptionProgress(.uploading, fraction: 0.6))
        progress.finish(0)
        progress.update(1, TranscriptionProgress(.uploading, fraction: 0.6))
        #expect(progress.combined == TranscriptionProgress(.uploading, fraction: 0.8))
        progress.update(1, TranscriptionProgress(.transcribing))
        #expect(progress.combined == TranscriptionProgress(.transcribing))
    }

    @Test("Whisper : 25 termes au plus, les plus prioritaires à la fin, sous ~100 jetons")
    func whisperKeyterms() {
        let chosen = ["Chloé", "Earfox"]
        let glossary = (1...40).map { "Terme\($0)" }
        let terms = TranscriptionCoordinator.engineKeyterms(chosen, glossary: glossary, engineID: EngineRegistry.localWhisperID)
        #expect(terms.count <= 25)
        // Les termes choisis pour cette transcription ferment l'invite : WhisperKit en coupe le début.
        #expect(Array(terms.suffix(2)) == ["Earfox", "Chloé"])
        #expect(terms.last == "Chloé")
        let tokens = terms.reduce(0) { $0 + TranscriptionCoordinator.estimatedWhisperTokens($1) }
        #expect(tokens <= TranscriptionCoordinator.whisperPromptTokenBudget)
        // Ce qui est gardé est le début de la liste par priorité (les plus anciens du glossaire sont coupés).
        #expect(terms.reversed().map { $0 } == Array((chosen + glossary).prefix(terms.count)))

        // Un terme trop long est sauté, pas les suivants.
        let long = String(repeating: "abcdefghij", count: 40)
        let withLong = TranscriptionCoordinator.whisperPromptTerms(["Court", long, "Autre"])
        #expect(withLong == ["Autre", "Court"])

        // Les autres moteurs gardent leur ordre et leurs limites.
        let scribe = TranscriptionCoordinator.engineKeyterms(chosen, glossary: glossary, engineID: EngineRegistry.scribeID)
        #expect(scribe == chosen + glossary)
        let openAI = TranscriptionCoordinator.engineKeyterms(chosen, glossary: glossary, engineID: EngineRegistry.openAIID)
        #expect(openAI == chosen + glossary)
    }
}

// MARK: - Coordinateur (faux moteur, bibliothèque temporaire)

@Suite("Appel : transcription par le coordinateur")
@MainActor
struct CallTranscriptionCoordinatorTests {
    typealias Make = CallTestData

    static let micTranscript = Make.transcript([
        Make.segment("S1", "Salut c'est moi", from: 0),
        Make.segment("S1", "Parfait à demain alors", from: 6),
    ])
    static let callTranscript = Make.transcript([
        Make.segment("S1", "Bonjour comment ça va", from: 2),
        Make.segment("S2", "Moi aussi je suis là", from: 4),
    ])
    static let replies: [String: TrackFakeEngine.Reply] = [
        "mic.m4a": .transcript(micTranscript), "system.m4a": .transcript(callTranscript),
    ]

    /// Enregistrement d'appel avec ses pistes (fichiers factices : le faux moteur ne les lit pas).
    func addCall(
        _ library: TestLibrary, origin: Recording.Origin = .call,
        tracks: [RecordingTrack] = [.microphone, .system], silent: [RecordingTrack]? = nil
    ) throws -> UUID {
        var recording = Recording(title: "Appel", origin: origin, audioFileName: RecordingFiles.mix)
        recording.silentTracks = silent
        let folder = library.store.folderURL(for: recording.id)
        try FileManager.default.createDirectory(at: folder.appending(path: RecordingFiles.tracksFolder), withIntermediateDirectories: true)
        try Foundation.Data("m4a".utf8).write(to: folder.appending(path: RecordingFiles.mix))
        for track in tracks {
            try Foundation.Data("m4a".utf8).write(to: library.store.trackURL(track, for: recording.id))
        }
        library.store.update(recording)
        library.store.reload()
        return recording.id
    }

    func makeCoordinator(
        _ library: TestLibrary, engine: TrackFakeEngine, firstName: String? = "Alex", speech: [String: TimeInterval] = [:]
    ) -> TranscriptionCoordinator {
        let models = LocalModelManager(
            root: library.root.appending(path: "Models", directoryHint: .isDirectory),
            defaults: UserDefaults(suiteName: "earfox-call-tests-\(UUID().uuidString)")!
        )
        return TranscriptionCoordinator(
            store: library.store, engines: EngineRegistry(models: models),
            engineFactory: { _ in engine },
            userFirstName: { firstName },
            speechEstimate: { url in speech[url.lastPathComponent] }
        )
    }

    func run(_ coordinator: TranscriptionCoordinator, _ id: UUID, engineID: String = EngineRegistry.scribeID, options: TranscriptionOptions = .init()) async throws {
        coordinator.start(id, engineID: engineID, options: options)
        try await waitUntil { !coordinator.isRunning(id) }
    }

    func storedTrack(_ library: TestLibrary, _ track: RecordingTrack, _ id: UUID) throws -> Transcript {
        let data = try Foundation.Data(contentsOf: library.store.trackURL(track, for: id).deletingLastPathComponent().appending(path: "\(track.rawValue).transcript.json"))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Transcript.self, from: data)
    }

    @Test("En ligne, langue imposée : pistes en même temps, fusionnées, « Toi », pistes gardées telles quelles")
    func transcribesCallOnline() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try addCall(library)
        let gates = ["mic.m4a": TestGate(), "system.m4a": TestGate()]
        let engine = TrackFakeEngine(
            replies: Self.replies, gates: gates,
            steps: ["mic.m4a": [TranscriptionProgress(.uploading, fraction: 0.5)], "system.m4a": [TranscriptionProgress(.uploading, fraction: 0.5)]]
        )
        let coordinator = makeCoordinator(library, engine: engine)
        coordinator.start(id, engineID: EngineRegistry.scribeID, options: TranscriptionOptions(languageCode: "fr"))

        try await waitUntil { engine.receivedFiles.count == 2 }
        try await waitUntil { coordinator.progress[id] == TranscriptionProgress(.uploading, fraction: 0.5) }
        #expect(engine.maxConcurrent == 2)
        gates.values.forEach { $0.open() }
        try await waitUntil { !coordinator.isRunning(id) }

        let recording = try #require(library.store.recording(id))
        #expect(recording.status == .transcribed)
        let transcript = try #require(await library.store.loadRawTranscript(for: id))
        #expect(transcript.segments.map(\.speakerID) == ["S1", "S2", "S3", "S1"])
        #expect(transcript.segments.map(\.text) == ["Salut c'est moi", "Bonjour comment ça va", "Moi aussi je suis là", "Parfait à demain alors"])
        #expect(recording.speakers.map(\.name) == ["Alex", nil, nil])
        // Chaque piste gardée telle que sortie du moteur : l'écho retiré reste réversible.
        #expect(try storedTrack(library, .microphone, id).segments == Self.micTranscript.segments)
        #expect(try storedTrack(library, .system, id).segments == Self.callTranscript.segments)
        #expect(coordinator.progress[id] == nil)
    }

    @Test("Langue en Auto : la piste la plus bavarde d'abord, sa langue imposée à l'autre, l'une après l'autre en ligne")
    func languageFromLongestTrack() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try addCall(library)
        let english = Make.transcript(Self.callTranscript.segments, language: "en")
        let engine = TrackFakeEngine(replies: ["mic.m4a": .transcript(Self.micTranscript), "system.m4a": .transcript(english)])
        let coordinator = makeCoordinator(library, engine: engine, speech: ["mic.m4a": 12, "system.m4a": 95])
        try await run(coordinator, id)

        #expect(engine.receivedFiles == ["system.m4a", "mic.m4a"])
        #expect(engine.maxConcurrent == 1)
        #expect(engine.options(for: "system.m4a")?.languageCode == nil)
        #expect(engine.options(for: "mic.m4a")?.languageCode == "en")

        // Le micro parle plus : il passe d'abord.
        let other = try addCall(library)
        let second = TrackFakeEngine(replies: Self.replies)
        try await run(makeCoordinator(library, engine: second, speech: ["mic.m4a": 300, "system.m4a": 20]), other)
        #expect(second.receivedFiles == ["mic.m4a", "system.m4a"])
        #expect(second.options(for: "system.m4a")?.languageCode == "fr")
    }

    @Test("En local : l'une après l'autre, la première vaut la première moitié")
    func transcribesCallLocally() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try addCall(library)
        let gates = ["mic.m4a": TestGate(), "system.m4a": TestGate()]
        let engine = TrackFakeEngine(
            replies: Self.replies, gates: gates,
            steps: ["mic.m4a": [TranscriptionProgress(.transcribing, fraction: 0.5)], "system.m4a": [TranscriptionProgress(.transcribing, fraction: 0.5)]]
        )
        let coordinator = makeCoordinator(library, engine: engine)
        coordinator.start(id, engineID: EngineRegistry.localWhisperID, options: TranscriptionOptions(languageCode: "fr"))

        try await waitUntil { coordinator.progress[id] == TranscriptionProgress(.transcribing, fraction: 0.25) }
        #expect(engine.receivedFiles == ["mic.m4a"])
        gates["mic.m4a"]?.open()
        try await waitUntil { coordinator.progress[id] == TranscriptionProgress(.transcribing, fraction: 0.75) }
        #expect(engine.receivedFiles == ["mic.m4a", "system.m4a"])
        gates["system.m4a"]?.open()
        try await waitUntil { !coordinator.isRunning(id) }

        #expect(engine.maxConcurrent == 1)
        #expect(library.store.recording(id)?.status == .transcribed)
    }

    @Test("Nombre de voix imposé : micro d'abord, l'appel reçoit N − k voix (k voix trouvées au micro)")
    func forcedSpeakerCount() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let twoVoices = Make.transcript([Make.segment("S1", "Salut", from: 0), Make.segment("S2", "Coucou", from: 1)])
        for (engineID, forced, expected) in [(EngineRegistry.localWhisperID, 4, 2), (EngineRegistry.scribeID, 2, 1)] {
            let id = try addCall(library)
            let engine = TrackFakeEngine(replies: ["mic.m4a": .transcript(twoVoices), "system.m4a": .transcript(Self.callTranscript)])
            try await run(makeCoordinator(library, engine: engine, speech: ["system.m4a": 500]), id, engineID: engineID,
                          options: TranscriptionOptions(languageCode: "fr", expectedSpeakers: forced))
            #expect(engine.receivedFiles == ["mic.m4a", "system.m4a"])
            #expect(engine.maxConcurrent == 1)
            #expect(engine.options(for: "mic.m4a")?.expectedSpeakers == nil)
            #expect(engine.options(for: "system.m4a")?.expectedSpeakers == expected)
            // Deux voix au micro : pas de « Toi ».
            #expect(library.store.recording(id)?.speakers.map(\.name) == [nil, nil, nil, nil])
        }
    }

    @Test("Une piste en erreur : échec qui dit laquelle, l'autre va au bout et reste ; réessayer ne refait que la piste manquante")
    func trackFailureKeepsTheOther() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try addCall(library)
        let gate = TestGate()
        let failing = TrackFakeEngine(
            replies: ["mic.m4a": .transcript(Self.micTranscript), "system.m4a": .failure(.http(status: 500, message: "panne"))],
            gates: ["mic.m4a": gate]
        )
        let coordinator = makeCoordinator(library, engine: failing)
        coordinator.start(id, engineID: EngineRegistry.scribeID, options: TranscriptionOptions(languageCode: "fr"))
        try await waitUntil { failing.receivedFiles.count == 2 }
        // La piste de l'appel a déjà échoué ; celle du micro n'est pas arrêtée pour autant.
        gate.open()
        try await waitUntil { !coordinator.isRunning(id) }

        let recording = try #require(library.store.recording(id))
        #expect(recording.status == .failed)
        let message = try #require(recording.lastError)
        #expect(message.contains("son de l'appel") && message.contains("panne"))
        #expect(!library.store.hasRawTranscript(id))
        #expect(try storedTrack(library, .microphone, id).segments == Self.micTranscript.segments)

        // Nouvel essai : seule la piste qui manque part au moteur.
        let retry = TrackFakeEngine(replies: [
            "mic.m4a": .failure(.http(status: 402, message: "ne doit pas être appelé")),
            "system.m4a": .transcript(Self.callTranscript),
        ])
        try await run(makeCoordinator(library, engine: retry), id, options: TranscriptionOptions(languageCode: "fr"))
        #expect(retry.receivedFiles == ["system.m4a"])
        #expect(library.store.recording(id)?.status == .transcribed)
        #expect(library.store.cachedRawTranscript(for: id)?.segments.count == 4)

        // En local, la première piste en échec : la seconde ne part pas.
        let other = try addCall(library)
        let local = TrackFakeEngine(replies: ["mic.m4a": .failure(.localEngineFailed("mémoire")), "system.m4a": .transcript(Self.callTranscript)])
        try await run(makeCoordinator(library, engine: local), other, engineID: EngineRegistry.localWhisperID,
                      options: TranscriptionOptions(languageCode: "fr"))
        #expect(library.store.recording(other)?.lastError?.contains("ton micro") == true)
        #expect(local.receivedFiles == ["mic.m4a"])
    }

    @Test("Retranscription après un succès : les deux pistes repartent, les anciennes sont archivées")
    func retranscriptionArchivesTracks() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try addCall(library)
        try await run(makeCoordinator(library, engine: TrackFakeEngine(replies: Self.replies)), id, options: TranscriptionOptions(languageCode: "fr"))
        let again = TrackFakeEngine(replies: Self.replies)
        try await run(makeCoordinator(library, engine: again), id, options: TranscriptionOptions(languageCode: "fr"))
        #expect(Set(again.receivedFiles) == ["mic.m4a", "system.m4a"])
        let files = try FileManager.default.contentsOfDirectory(atPath: library.store.folderURL(for: id).appending(path: "tracks").path)
        #expect(files.filter { $0.hasPrefix("mic.transcript-") }.count == 1)
        #expect(files.filter { $0.hasPrefix("system.transcript-") }.count == 1)
    }

    @Test("Piste muette à l'enregistrement : jamais envoyée ; micro seul, « Toi » quand même")
    func silentTracksAreSkipped() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let micOnly = try addCall(library, silent: [.system])
        let engine = TrackFakeEngine(replies: Self.replies)
        try await run(makeCoordinator(library, engine: engine), micOnly)
        #expect(engine.receivedFiles == ["mic.m4a"])
        #expect(library.store.recording(micOnly)?.speakers.map(\.name) == ["Alex"])

        let callOnly = try addCall(library, silent: [.microphone])
        let second = TrackFakeEngine(replies: Self.replies)
        try await run(makeCoordinator(library, engine: second), callOnly)
        #expect(second.receivedFiles == ["system.m4a"])
        #expect(library.store.recording(callOnly)?.speakers.map(\.name) == [nil, nil])
    }

    @Test("Une piste sans parole ne fait pas échouer l'autre ; pas de « Toi » sans voix au micro")
    func silentTrack() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try addCall(library)
        let engine = TrackFakeEngine(replies: ["mic.m4a": .failure(.emptyTranscript), "system.m4a": .transcript(Self.callTranscript)])
        try await run(makeCoordinator(library, engine: engine), id, engineID: EngineRegistry.localWhisperID)
        let recording = try #require(library.store.recording(id))
        #expect(recording.status == .transcribed)
        #expect(recording.speakers.map(\.id) == ["S1", "S2"])
        #expect(recording.speakers.allSatisfy { $0.name == nil })
        // Piste vide gardée comme telle (pas retranscrite à un nouvel essai).
        #expect(try storedTrack(library, .microphone, id).segments.isEmpty)

        // Les deux pistes sans parole : « aucune parole ».
        let both = try addCall(library)
        let silent = TrackFakeEngine(replies: ["mic.m4a": .failure(.emptyTranscript), "system.m4a": .failure(.emptyTranscript)])
        try await run(makeCoordinator(library, engine: silent), both)
        #expect(library.store.recording(both)?.lastError == TranscriptionError.emptyTranscript.localizedDescription)
    }

    @Test("Annulation pendant la première piste : rien n'est écrit, la seconde ne part pas")
    func cancellation() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try addCall(library)
        let engine = TrackFakeEngine(replies: Self.replies, gates: ["mic.m4a": TestGate()])
        let coordinator = makeCoordinator(library, engine: engine)
        coordinator.start(id, engineID: EngineRegistry.localWhisperID, options: TranscriptionOptions(languageCode: "fr"))
        try await waitUntil { engine.receivedFiles == ["mic.m4a"] }
        coordinator.cancel(id)
        try await waitUntil { !coordinator.isRunning(id) }

        #expect(library.store.recording(id)?.status == .ready)
        #expect(library.store.recording(id)?.lastError == nil)
        #expect(!library.store.hasRawTranscript(id))
        #expect(engine.receivedFiles == ["mic.m4a"])
    }

    @Test("Retranscription : un nom repris de la version précédente n'est pas remplacé par le prénom")
    func keepsCarriedOverName() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try addCall(library)
        let engine = TrackFakeEngine(replies: Self.replies)
        try await run(makeCoordinator(library, engine: engine, firstName: nil), id)
        #expect(library.store.recording(id)?.speakers.first?.name == nil)
        library.store.renameSpeaker("S1", in: id, to: "Moi")
        try await run(makeCoordinator(library, engine: engine, firstName: "Alex"), id)
        #expect(library.store.recording(id)?.speakers.map(\.name) == ["Moi", nil, nil])
    }

    @Test("Présentiel et import : sur audio.m4a comme avant ; appel sans piste de l'appel : le micro seul, avec « Toi »")
    func singleFileRecordings() async throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let inPerson = try addCall(library, origin: .inPerson, tracks: [.microphone])
        let imported = try addCall(library, origin: .imported, tracks: [])
        for id in [inPerson, imported] {
            let engine = TrackFakeEngine(replies: ["audio.m4a": .transcript(Self.micTranscript)])
            try await run(makeCoordinator(library, engine: engine), id, options: TranscriptionOptions(expectedSpeakers: 2))
            #expect(engine.receivedFiles == ["audio.m4a"])
            #expect(engine.options(for: "audio.m4a")?.expectedSpeakers == 2)
            #expect(library.store.recording(id)?.speakers.map(\.name) == [nil])
        }
        let callWithoutSystem = try addCall(library, origin: .call, tracks: [.microphone])
        let engine = TrackFakeEngine(replies: Self.replies)
        try await run(makeCoordinator(library, engine: engine), callWithoutSystem)
        #expect(engine.receivedFiles == ["mic.m4a"])
        #expect(library.store.recording(callWithoutSystem)?.speakers.map(\.name) == ["Alex"])
    }
}
