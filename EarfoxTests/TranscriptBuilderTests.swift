import Foundation
import Testing
@testable import Earfox

@Suite("TranscriptBuilder")
struct TranscriptBuilderTests {
    private func word(_ text: String, _ start: Double, _ end: Double) -> TranscriptWord {
        TranscriptWord(text: text, start: start, end: end)
    }

    @Test("Chaque mot reçoit le speaker du tour qui le recouvre le plus")
    func assignsByOverlap() {
        let turns = [
            TranscriptBuilder.SpeakerTurn(speaker: "A", start: 0, end: 2.0),
            TranscriptBuilder.SpeakerTurn(speaker: "B", start: 2.0, end: 4.0),
        ]
        let words = [
            word("Bonjour", 0.1, 0.5),
            word("tout", 1.6, 2.3),      // 0.4 s dans A, 0.3 s dans B
            word("le", 2.2, 2.6),        // entièrement dans B
            word("monde", 3.5, 3.9),
        ]
        let labeled = TranscriptBuilder.assignSpeakers(words: words, turns: turns)
        #expect(labeled.map(\.speaker) == ["A", "A", "B", "B"])
    }

    @Test("Hors des tours : le plus proche s'il est près, sinon le speaker précédent")
    func assignsOutsideTurns() {
        let turns = [
            TranscriptBuilder.SpeakerTurn(speaker: "A", start: 0, end: 1),
            TranscriptBuilder.SpeakerTurn(speaker: "B", start: 10, end: 11),
        ]
        let words = [
            word("un", 0.2, 0.4),
            word("deux", 1.3, 1.6),      // 0.3 s après A → A
            word("trois", 9.5, 9.8),     // 0.2 s avant B → B
            word("quatre", 20, 20.5),    // loin de tout → précédent (B)
        ]
        let labeled = TranscriptBuilder.assignSpeakers(words: words, turns: turns)
        #expect(labeled.map(\.speaker) == ["A", "A", "B", "B"])
    }

    @Test("Sans diarisation, aucun speaker n'est inventé")
    func noTurns() {
        let labeled = TranscriptBuilder.assignSpeakers(words: [word("seul", 0, 1)], turns: [])
        #expect(labeled.first?.speaker == nil)
        let segments = TranscriptBuilder.makeSegments(from: labeled)
        #expect(segments.map(\.speakerID) == ["S1"])
    }

    @Test("Les étiquettes deviennent S1, S2… par ordre d'apparition")
    func normalizesSpeakerIDs() {
        let labeled: [TranscriptBuilder.LabeledWord] = [
            .init(word: word("Salut", 0, 0.5), speaker: "speaker_3"),
            .init(word: word("Bonjour", 1, 1.5), speaker: "speaker_0"),
            .init(word: word("Ça", 2, 2.2), speaker: "speaker_3"),
            .init(word: word("va", 2.3, 2.5), speaker: "speaker_3"),
        ]
        let segments = TranscriptBuilder.makeSegments(from: labeled)
        #expect(segments.map(\.speakerID) == ["S1", "S2", "S1"])
        #expect(segments.map(\.text) == ["Salut", "Bonjour", "Ça va"])
    }

    @Test("Nouveau segment après une longue pause, même speaker")
    func splitsOnPause() {
        let labeled: [TranscriptBuilder.LabeledWord] = [
            .init(word: word("Avant", 0, 0.5), speaker: "A"),
            .init(word: word("la", 0.6, 0.8), speaker: "A"),
            .init(word: word("pause.", 0.9, 1.2), speaker: "A"),
            .init(word: word("Après", 5, 5.4), speaker: "A"),
        ]
        let segments = TranscriptBuilder.makeSegments(from: labeled, maxPause: 2.5)
        #expect(segments.count == 2)
        #expect(segments[0].text == "Avant la pause.")
        #expect(segments[1].speakerID == "S1")
        #expect(segments[1].start == 5)
    }

    @Test("Les mots vides sont ignorés et le texte est nettoyé")
    func trimsWords() {
        let labeled: [TranscriptBuilder.LabeledWord] = [
            .init(word: word(" Bonjour", 0, 0.5), speaker: "A"),
            .init(word: word("  ", 0.5, 0.6), speaker: "A"),
            .init(word: word("Julie ", 0.6, 1), speaker: "A"),
        ]
        let segments = TranscriptBuilder.makeSegments(from: labeled)
        #expect(segments.count == 1)
        #expect(segments[0].text == "Bonjour Julie")
        #expect(segments[0].words.count == 2)
    }

    @Test("Un speaker par identifiant, couleurs distinctes")
    func makesSpeakers() {
        let transcript = Transcript(
            engineID: "test", engineName: "Test", languageCode: "fr",
            segments: [
                TranscriptSegment(speakerID: "S1", words: [word("a", 0, 1)]),
                TranscriptSegment(speakerID: "S2", words: [word("b", 1, 2)]),
                TranscriptSegment(speakerID: "S1", words: [word("c", 2, 3)]),
            ]
        )
        let speakers = TranscriptBuilder.makeSpeakers(for: transcript)
        #expect(speakers.map(\.id) == ["S1", "S2"])
        #expect(speakers.map(\.colorIndex) == [0, 1])
        #expect(speakers.allSatisfy { $0.name == nil })
    }

    // MARK: - Pas de speaker fantôme

    @Test("Mots avant le premier tour : le tour le plus proche, pas un speaker en plus")
    func wordsBeforeFirstTurn() {
        let turns = [
            TranscriptBuilder.SpeakerTurn(speaker: "A", start: 3.5, end: 6),
            TranscriptBuilder.SpeakerTurn(speaker: "B", start: 6, end: 9),
        ]
        let words = [
            word("Bonjour", 0.2, 0.6),   // 2,9 s avant A : au-delà de maxGap, aucun speaker précédent
            word("à", 0.7, 0.8),
            word("tous", 0.9, 1.2),
            word("Merci", 4, 4.5),
            word("Oui", 6.5, 7),
        ]
        let labeled = TranscriptBuilder.assignSpeakers(words: words, turns: turns)
        #expect(labeled.map(\.speaker) == ["A", "A", "A", "A", "B"])
        let segments = TranscriptBuilder.makeSegments(from: labeled)
        #expect(Set(segments.map(\.speakerID)) == ["S1", "S2"])
    }

    @Test("Un mot sans étiquette garde le speaker précédent et ne coupe pas le segment")
    func unlabeledWordInheritsPrevious() {
        let labeled: [TranscriptBuilder.LabeledWord] = [
            .init(word: word("On", 0, 0.3), speaker: "speaker_0"),
            .init(word: TranscriptWord(text: "(rires)", start: 0.4, end: 1, kind: .audioEvent), speaker: nil),
            .init(word: word("reprend.", 1.1, 1.5), speaker: "speaker_0"),
            .init(word: word("D'accord", 2, 2.5), speaker: "speaker_1"),
        ]
        let segments = TranscriptBuilder.makeSegments(from: labeled)
        #expect(segments.map(\.speakerID) == ["S1", "S2"])
        #expect(segments[0].text == "On (rires) reprend.")
    }

    @Test("Des mots sans étiquette en tête prennent le speaker suivant")
    func leadingUnlabeledTakesNext() {
        let labeled: [TranscriptBuilder.LabeledWord] = [
            .init(word: word("Euh", 0, 0.3), speaker: nil),
            .init(word: word("bon", 0.4, 0.6), speaker: "speaker_2"),
            .init(word: word("Oui", 1, 1.2), speaker: "speaker_5"),
        ]
        let segments = TranscriptBuilder.makeSegments(from: labeled)
        #expect(segments.map(\.speakerID) == ["S1", "S2"])
        #expect(segments[0].text == "Euh bon")
    }

    // MARK: - Report des noms à la retranscription

    private func transcript(_ parts: [(String, Double, Double)]) -> Transcript {
        Transcript(
            engineID: "test", engineName: "Test", languageCode: "fr",
            segments: parts.map { TranscriptSegment(speakerID: $0.0, words: [word("x", $0.1, $0.2)]) }
        )
    }

    @Test("Retranscription : les noms suivent les voix même si les numéros changent")
    func carriesNamesOver() {
        let old = transcript([("S1", 0, 5), ("S2", 5, 10), ("S1", 10, 15)])
        let oldSpeakers = [Speaker(id: "S1", name: "Julie", colorIndex: 0), Speaker(id: "S2", name: "Marc", colorIndex: 1)]
        // Le nouveau moteur numérote dans l'autre sens et décale un peu les frontières.
        let new = transcript([("S1", 0, 4.6), ("S2", 4.6, 10.4), ("S1", 10.4, 15)])
        let swapped = transcript([("S1", 5, 10), ("S2", 0, 5), ("S2", 10, 15)])

        let same = TranscriptBuilder.carryOverNames(
            from: old, previousSpeakers: oldSpeakers, to: new, speakers: TranscriptBuilder.makeSpeakers(for: new)
        )
        #expect(same.map(\.name) == ["Julie", "Marc"])

        let reversed = TranscriptBuilder.carryOverNames(
            from: old, previousSpeakers: oldSpeakers, to: swapped, speakers: TranscriptBuilder.makeSpeakers(for: swapped)
        )
        #expect(reversed.first { $0.id == "S1" }?.name == "Marc")
        #expect(reversed.first { $0.id == "S2" }?.name == "Julie")
    }

    @Test("Retranscription : pas de nom repris si le recouvrement n'est pas net, chaque nom une seule fois")
    func carriesNamesOnlyWhenClear() {
        let old = transcript([("S1", 0, 10)])
        let oldSpeakers = [Speaker(id: "S1", name: "Julie", colorIndex: 0)]
        // Deux nouvelles voix se partagent la parole de Julie : seule S2 en recouvre plus de la moitié.
        let split = transcript([("S1", 0, 4), ("S2", 4, 10)])
        let result = TranscriptBuilder.carryOverNames(
            from: old, previousSpeakers: oldSpeakers, to: split, speakers: TranscriptBuilder.makeSpeakers(for: split)
        )
        #expect(result.first { $0.id == "S1" }?.name == nil)
        #expect(result.first { $0.id == "S2" }?.name == "Julie")
        #expect(result.filter { $0.name == "Julie" }.count == 1)

        // Un speaker sans nom n'est jamais reporté.
        let unnamed = TranscriptBuilder.carryOverNames(
            from: old, previousSpeakers: [Speaker(id: "S1", colorIndex: 0)], to: old,
            speakers: TranscriptBuilder.makeSpeakers(for: old)
        )
        #expect(unnamed.allSatisfy { $0.name == nil })
    }
}

@Suite("Progression")
struct ProgressTests {
    @Test("Jamais de recul : ni de phase, ni de fraction dans une phase")
    func monotonic() {
        let transcribing50 = TranscriptionProgress(.transcribing, fraction: 0.5)
        #expect(TranscriptionProgress(.transcribing, fraction: 0.6).canReplace(transcribing50))
        #expect(!TranscriptionProgress(.transcribing, fraction: 0.4).canReplace(transcribing50))
        #expect(!TranscriptionProgress(.loadingModels).canReplace(transcribing50))
        // En local, les speakers passent avant Whisper : identification → chargement → transcription → fin.
        #expect(!TranscriptionProgress(.identifyingSpeakers, fraction: 0.9).canReplace(transcribing50))
        #expect(TranscriptionProgress(.loadingModels).canReplace(TranscriptionProgress(.identifyingSpeakers, fraction: nil)))
        #expect(TranscriptionProgress(.finishing).canReplace(transcribing50))
        // Passage à l'indéterminé accepté, fraction en retard ensuite refusée.
        let indeterminate = TranscriptionProgress(.identifyingSpeakers, fraction: nil)
        #expect(indeterminate.canReplace(TranscriptionProgress(.identifyingSpeakers, fraction: 0.5)))
        #expect(!TranscriptionProgress(.identifyingSpeakers, fraction: 0.45).canReplace(indeterminate))
        #expect(TranscriptionProgress(.preparing).canReplace(nil))
    }

    @Test("Envoi Scribe : mises à jour limitées et jamais en recul")
    func throttle() {
        let throttle = ProgressThrottle(minStep: 0.01, minInterval: 3600)
        #expect(throttle.accept(0) == 0)
        #expect(throttle.accept(0.004) == nil)       // moins de 1 %, trop tôt
        #expect(throttle.accept(0.02) == 0.02)
        #expect(throttle.accept(0.01) == nil)        // recul
        #expect(throttle.finish())
        #expect(!throttle.finish())
        #expect(throttle.accept(0.5) == nil)         // après la fin de l'envoi
    }
}
