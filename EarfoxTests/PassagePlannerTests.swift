import Foundation
import Testing
@testable import Earfox

private typealias Span = PassagePlanner.Span

private func turn(_ speaker: String, _ start: Double, _ end: Double) -> TranscriptBuilder.SpeakerTurn {
    TranscriptBuilder.SpeakerTurn(speaker: speaker, start: start, end: end)
}

/// Un mot reconnu par Whisper, avec une confiance nette par défaut.
private func word(_ text: String, _ start: Double, _ end: Double, confidence: Double = 0.9) -> TranscriptWord {
    TranscriptWord(text: text, start: start, end: end, confidence: confidence)
}

/// Une phrase étalée régulièrement sur `start`…`end`.
private func words(_ sentence: String, _ start: Double, _ end: Double, confidence: Double = 0.9) -> [TranscriptWord] {
    let parts = sentence.split(separator: " ").map(String.init)
    let step = (end - start) / Double(parts.count)
    return parts.enumerated().map { index, text in
        word(text, start + Double(index) * step, start + Double(index + 1) * step - 0.02, confidence: confidence)
    }
}

/// Énergie constante, avec des creux aux instants donnés.
private func envelope(duration: Double, dips: [Double]) -> EnergyEnvelope {
    let frame = 0.02
    var values = [Float](repeating: 0.3, count: Int(duration / frame))
    for dip in dips {
        let center = Int(dip / frame)
        for index in max(0, center - 10)...min(values.count - 1, center + 10) { values[index] = 0.01 }
    }
    return EnergyEnvelope(frameDuration: frame, values: values)
}

/// Bruit de fond à -60 dB, voix (ou musique) à -20 dB (`loud`) et voix faible à -38 dB (`quiet`).
private func speechEnvelope(duration: Double, loud: [(Double, Double)], quiet: [(Double, Double)] = []) -> EnergyEnvelope {
    let frame = 0.02
    var values = [Float](repeating: 0.001, count: Int(duration / frame))
    for (level, spans) in [(Float(0.1), loud), (Float(0.0126), quiet)] {
        for (start, end) in spans {
            for index in Int(start / frame)..<min(values.count, Int(end / frame)) { values[index] = level }
        }
    }
    return EnergyEnvelope(frameDuration: frame, values: values)
}

@Suite("Passages parlés et fenêtres Whisper")
struct PassagePlanningTests {
    @Test("Les tours qui se chevauchent ou se suivent de près forment un passage")
    func mergesTurns() {
        let regions = PassagePlanner.speechRegions(from: [
            turn("A", 0.66, 2.78),
            turn("B", 3.67, 16.5),
            turn("A", 15.3, 18.0),   // chevauche B
            turn("B", 18.3, 19.0),   // 0,3 s après : même passage
            turn("A", 21.0, 21.5),   // 2 s après : nouveau passage
            turn("A", 30.0, 30.0),   // vide
        ], duration: 25)
        #expect(regions == [Span(start: 0.66, end: 2.78), Span(start: 3.67, end: 19.0), Span(start: 21.0, end: 21.5)])
    }

    @Test("Tours hors du fichier bornés, ordre rétabli")
    func clampsTurns() {
        let regions = PassagePlanner.speechRegions(from: [turn("B", 8, 12), turn("A", -1, 2)], duration: 10)
        #expect(regions == [Span(start: 0, end: 2), Span(start: 8, end: 10)])
    }

    @Test("Fenêtres : passages entiers, au plus 28 s de parole, marges sans recouvrement")
    func packsWindows() {
        // 12 répliques de 4 s séparées de 1 s : 60 s de dialogue.
        let regions = (0..<12).map { Span(start: Double($0) * 5, end: Double($0) * 5 + 4) }
        let windows = PassagePlanner.planWindows(regions: regions, duration: 61)
        #expect(windows.count == 3)
        #expect(windows.flatMap(\.regions) == regions)
        for window in windows {
            #expect(window.regions.last!.end - window.regions.first!.start <= PassagePlanner.maxWindowLength)
            #expect(window.end - window.start < 30)
            #expect(window.start <= window.regions.first!.start)
            #expect(window.end >= window.regions.last!.end)
        }
        for (previous, next) in zip(windows, windows.dropFirst()) {
            #expect(previous.end <= next.start)
        }
        #expect(windows.first!.start == 0)
        #expect(abs(windows[0].end - 24.3) < 0.001)
        #expect(abs(windows[1].start - 24.7) < 0.001)
        #expect(abs(windows.last!.end - 59.3) < 0.001)

        // Passages proches de part et d'autre d'une coupure : les marges s'arrêtent à mi-chemin.
        let close = PassagePlanner.planWindows(regions: [Span(start: 0, end: 27.8), Span(start: 28.2, end: 30)], duration: 31)
        #expect(close.count == 2)
        #expect(abs(close[0].end - 28) < 0.001)
        #expect(abs(close[1].start - 28) < 0.001)
    }

    @Test("Un passage trop long est coupé sur un creux d'énergie")
    func splitsLongRegion() {
        let energy = envelope(duration: 70, dips: [20, 45])
        let pieces = PassagePlanner.split(Span(start: 0, end: 66), maxLength: 28, energy: energy)
        #expect(pieces.count == 3)
        #expect(abs(pieces[0].end - 20) < 0.25)
        #expect(abs(pieces[1].end - 45) < 0.25)
        #expect(pieces.last!.end == 66)
        #expect(pieces.allSatisfy { $0.duration <= 28 })
        for (previous, next) in zip(pieces, pieces.dropFirst()) { #expect(previous.end == next.start) }

        // Les morceaux deviennent des fenêtres sans marge à la coupure (aucun mot lu deux fois).
        let windows = PassagePlanner.planWindows(regions: pieces, duration: 70)
        #expect(windows.count == 3)
        #expect(windows[0].end == pieces[0].end)
        #expect(windows[1].start == pieces[0].end)
    }

    @Test("Coupure sans creux : jamais de morceau final minuscule")
    func splitsWithoutDip() {
        let pieces = PassagePlanner.split(Span(start: 10, end: 38.5), maxLength: 28, energy: EnergyEnvelope(frameDuration: 0.02, values: []))
        #expect(pieces.count == 2)
        #expect(pieces.last!.duration >= 2)
        #expect(pieces.allSatisfy { $0.duration <= 28 })
    }

    @Test("Énergie calculée par tranches de 20 ms")
    func computesEnvelope() {
        var samples = [Float](repeating: 0.5, count: 16_000)
        for index in 8_000..<12_000 { samples[index] = 0 }
        let energy = EnergyEnvelope(samples: samples, sampleRate: 16_000)
        #expect(energy.values.count == 50)
        #expect(abs(energy.values[0] - 0.5) < 0.001)
        #expect(energy.values[30] == 0)
        let quiet = energy.quietestTime(in: 0.1...0.9)
        #expect(quiet >= 0.5 && quiet <= 0.75)
    }

    @Test("Plan complet : de la diarisation aux fenêtres")
    func fullPlan() {
        let plan = PassagePlanner.plan(
            turns: [turn("A", 0.66, 2.78), turn("B", 3.67, 16.5), turn("A", 15.3, 18.0)],
            duration: 18.26,
            energy: envelope(duration: 18.26, dips: [])
        )
        #expect(plan.regions.count == 2)
        #expect(plan.windows.count == 1)
        #expect(abs(plan.windows[0].start - 0.36) < 0.001)
        #expect(plan.windows[0].end == 18.26)
    }

    @Test("Sans tour de parole : Whisper lit les passages assez forts, sans vérification ni repère")
    func noTurnsFallback() async throws {
        // Un « Oui. » d'une seconde et demie, trop court pour la diarisation.
        let plan = PassagePlanner.plan(turns: [], duration: 30, energy: speechEnvelope(duration: 30, loud: [(5, 6.5)]))
        #expect(plan.speech.isEmpty)
        #expect(plan.windows.count == 1)
        #expect(plan.regions.count == 1 && abs(plan.regions[0].start - 5) < 0.03 && abs(plan.regions[0].end - 6.5) < 0.03)

        // Rien à vérifier, même si la fenêtre ne donne rien : pas de « passage non transcrit » sur un bruit.
        #expect(PassagePlanner.retrySpans(regions: plan.speech, emptyWindows: plan.windows, words: []).isEmpty)
        let verified = try await PassagePlanner.verify(pending: [], words: [], attempts: 3, plan: plan, duration: 30) { _, _ in
            Issue.record("Aucune retranscription attendue")
            return []
        }
        #expect(verified.isEmpty)

        // Le mot entendu est gardé (net), et va à un seul speaker.
        let kept = PassagePlanner.removeHallucinations([[word("Oui.", 5.2, 6.0)]], regions: plan.regions, speech: plan.speech)
        #expect(kept.map(\.text) == ["Oui."])
        let segments = TranscriptBuilder.makeSegments(from: TranscriptBuilder.assignSpeakers(words: kept, turns: []))
        #expect(segments.map(\.speakerID) == ["S1"])
    }

    @Test("Ni parole ni passage assez fort : plan vide (audio silencieux)")
    func emptyPlan() {
        let silent = PassagePlanner.plan(turns: [], duration: 30, energy: speechEnvelope(duration: 30, loud: []))
        #expect(silent.windows.isEmpty)
        #expect(silent.regions.isEmpty)
        let digital = PassagePlanner.plan(turns: [], duration: 10, energy: EnergyEnvelope(frameDuration: 0.02, values: [Float](repeating: 0, count: 500)))
        #expect(digital.windows.isEmpty)
    }

    @Test("Énergie : voix forte et voix faible trouvées, bruit de fond et clics ignorés")
    func loudSpans() {
        var energy = speechEnvelope(duration: 20, loud: [(4, 6), (6.2, 8), (15, 15.1)], quiet: [(0.5, 3)])
        let spans = energy.loudSpans()
        #expect(spans.count == 2)
        #expect(abs(spans[0].start - 0.5) < 0.03 && abs(spans[0].end - 3) < 0.03)
        // Creux de 0,2 s comblé ; clic de 0,1 s ignoré.
        #expect(abs(spans[1].start - 4) < 0.03 && abs(spans[1].end - 8) < 0.03)

        // Silence numérique : rien.
        energy.values = [Float](repeating: 0, count: 500)
        #expect(energy.loudSpans().isEmpty)
    }

    @Test("Une voix que la diarisation a manquée est lue par Whisper, sans être vérifiée")
    func missedVoice() {
        // A parle faiblement de 0,5 à 3 s, la diarisation ne trouve que B (4–8 s).
        let plan = PassagePlanner.plan(
            turns: [turn("B", 4, 8)],
            duration: 20,
            energy: speechEnvelope(duration: 20, loud: [(4, 8)], quiet: [(0.5, 3)])
        )
        #expect(plan.windows.count == 1)
        #expect(plan.windows[0].start < 0.5)
        #expect(plan.speech == [Span(start: 4, end: 8)])
        // Un mot de A, reconnu nettement, n'est pas une hallucination…
        let kept = PassagePlanner.removeHallucinations([[word("Alors,", 1, 1.4)]], regions: plan.regions, speech: plan.speech)
        #expect(kept.count == 1)
        // … mais sans mot, aucun repère « non transcrit » n'est posé sur ce passage (ce pourrait être un bruit).
        #expect(PassagePlanner.retrySpans(regions: plan.speech, emptyWindows: plan.windows, words: []) == plan.speech)
    }
}

@Suite("Langue détectée une seule fois")
struct LanguageChoiceTests {
    @Test("Détection sur les fenêtres les plus parlées")
    func probesWindowsWithMostSpeech() {
        let spans = [2.0, 20, 5, 25, 1].enumerated().map { index, speech in
            Span(start: Double(index) * 30, end: Double(index) * 30 + speech)
        }
        let windows = spans.map { PassagePlanner.Window(start: $0.start, end: $0.start + 29, regions: [$0]) }
        let weights = PassagePlanner.languageWeights(windows, speech: spans)
        #expect(zip(weights, [2.0, 20, 5, 25, 1]).allSatisfy { abs($0 - $1) < 1e-9 })
        #expect(PassagePlanner.languageProbeWindows(weights) == [1, 2, 3])
        #expect(PassagePlanner.languageProbeWindows(Array(weights.prefix(1))) == [0])
        // Une fenêtre sans parole n'est jamais sondée.
        #expect(PassagePlanner.languageProbeWindows([0, 12, 0]) == [1])
    }

    @Test("Intro musicale : la langue se décide sur la parole de la diarisation, pas sur la musique")
    func musicIntro() {
        // Podcast : 60 s de musique (forte, sans personne pour la diarisation), puis 4 répliques, puis un long
        // silence (le bruit de fond doit être connu pour que l'énergie trouve la musique).
        let turns = [turn("A", 62, 80), turn("B", 81, 100), turn("A", 101, 118), turn("B", 119, 140)]
        let plan = PassagePlanner.plan(
            turns: turns,
            duration: 200,
            energy: speechEnvelope(duration: 200, loud: [(0, 60), (62, 140)])
        )
        let musicWindows = plan.windows.indices.filter { plan.windows[$0].end <= 61 }
        #expect(musicWindows.count >= 2)

        // Avant : poids = passages lus, musique comprise → les fenêtres de musique étaient sondées.
        let byRegions = PassagePlanner.languageProbeWindows(plan.windows.map(\.speechDuration))
        #expect(!Set(byRegions).isDisjoint(with: musicWindows))

        // Maintenant : seules les fenêtres avec de la parole sont sondées, pondérées par cette parole.
        let weights = PassagePlanner.languageWeights(plan.windows, speech: plan.speech)
        for index in musicWindows { #expect(weights[index] == 0) }
        let probes = PassagePlanner.languageProbeWindows(weights)
        #expect(!probes.isEmpty)
        #expect(Set(probes).isDisjoint(with: musicWindows))

        // Whisper entend de l'anglais (avec assurance) dans la musique, du français dans la parole.
        func detect(_ index: Int) -> PassagePlanner.LanguageVote {
            let isMusic = musicWindows.contains(index)
            return .init(language: isMusic ? "en" : "fr", logProbability: log(isMusic ? 0.97 : 0.6), weight: weights[index])
        }
        #expect(PassagePlanner.chooseLanguage(probes.map(detect)) == "fr")
        // Même si une fenêtre de musique votait, elle ne pèserait rien.
        #expect(PassagePlanner.chooseLanguage((musicWindows + probes).map(detect)) == "fr")
    }

    @Test("Sans parole de la diarisation, la langue se décide sur les passages lus")
    func weightsWithoutSpeech() {
        let windows = [PassagePlanner.Window(start: 0, end: 10, regions: [Span(start: 1, end: 4)])]
        #expect(PassagePlanner.languageWeights(windows, speech: []) == [3])
    }

    @Test("Langue absente des probabilités : aucune confiance, jamais 1")
    func missingProbability() {
        #expect(PassagePlanner.logProbability(of: "en", in: ["fr": log(0.8)]) == -.infinity)
        #expect(abs(PassagePlanner.logProbability(of: "fr", in: ["fr": log(0.8)]) - log(0.8)) < 1e-6)
        // « en » sans probabilité (repli de WhisperKit) sur une grande fenêtre ne bat pas un « fr » moyen.
        let choice = PassagePlanner.chooseLanguage([
            .init(language: "en", logProbability: PassagePlanner.logProbability(of: "en", in: [:]), weight: 28),
            .init(language: "fr", logProbability: log(0.5), weight: 6),
        ])
        #expect(choice == "fr")
    }

    @Test("Vote pondéré par la parole et la confiance")
    func votes() {
        let choice = PassagePlanner.chooseLanguage([
            .init(language: "fr", logProbability: log(0.9), weight: 25),
            .init(language: "de", logProbability: log(0.6), weight: 20),
            .init(language: "fr", logProbability: log(0.5), weight: 5),
        ])
        #expect(choice == "fr")
        // Une fenêtre très parlée et sûre l'emporte sur deux petites.
        let other = PassagePlanner.chooseLanguage([
            .init(language: "en", logProbability: log(0.95), weight: 28),
            .init(language: "fr", logProbability: log(0.5), weight: 4),
            .init(language: "fr", logProbability: log(0.5), weight: 4),
        ])
        #expect(other == "en")
        #expect(PassagePlanner.chooseLanguage([]) == nil)
    }
}

@Suite("Vérification et passages non transcrits")
struct CoverageTests {
    @Test("Un passage d'au moins 0,8 s sans mot est à retranscrire ; un plus court non")
    func uncoveredRegions() {
        let regions = [Span(start: 0.66, end: 2.78), Span(start: 3.67, end: 18), Span(start: 19, end: 19.5)]
        let found = words("Alors commence avec les tests", 1.0, 2.6)
        let spans = PassagePlanner.retrySpans(regions: regions, words: found)
        #expect(spans == [Span(start: 3.67, end: 18)])
    }

    @Test("Un mot qui déborde sur le passage suffit à le couvrir")
    func overlapCounts() {
        let spans = PassagePlanner.retrySpans(regions: [Span(start: 5, end: 6)], words: [word("oui", 4.5, 5.2)])
        #expect(spans.isEmpty)
    }

    @Test("Un long trou sans mot dans un passage est à retranscrire")
    func holes() {
        let region = Span(start: 0, end: 20)
        let found = words("un deux trois quatre", 0.2, 4) + words("cinq six sept", 12, 13.5)
        let spans = PassagePlanner.retrySpans(regions: [region], words: found)
        #expect(spans.count == 2)
        #expect(abs(spans[0].start - 3.98) < 0.01 && spans[0].end == 12)
        #expect(abs(spans[1].start - 13.48) < 0.01 && spans[1].end == 20)
    }

    @Test("Fenêtre vide : tous ses passages sont retranscrits, même courts")
    func emptyWindow() {
        let regions = [Span(start: 0, end: 0.5), Span(start: 1, end: 3)]
        let window = PassagePlanner.Window(start: 0, end: 3.3, regions: regions)
        let spans = PassagePlanner.retrySpans(regions: regions, emptyWindows: [window], words: [])
        #expect(spans == regions)
        // Un passage d'une autre fenêtre n'est pas concerné.
        let other = PassagePlanner.Window(start: 10, end: 13, regions: [])
        #expect(PassagePlanner.retrySpans(regions: regions, emptyWindows: [other], words: []) == [regions[1]])
    }

    @Test("Les repères non transcrits ne comptent pas comme des mots")
    func placeholdersDontCover() {
        let regions = [Span(start: 1, end: 3)]
        let spans = PassagePlanner.retrySpans(regions: regions, words: [.untranscribed(start: 1, end: 3)])
        #expect(spans == regions)
    }

    @Test("Extrait de retranscription : marge, 2 s minimum, borné au fichier")
    func retrySlice() {
        #expect(PassagePlanner.retrySlice(for: Span(start: 5, end: 9), duration: 30) == Span(start: 4.5, end: 9.5))
        let short = PassagePlanner.retrySlice(for: Span(start: 5, end: 5.4), duration: 30)
        #expect(abs(short.duration - 2) < 0.001 && abs((short.start + short.end) / 2 - 5.2) < 0.001)
        let atStart = PassagePlanner.retrySlice(for: Span(start: 0.1, end: 0.6), duration: 30)
        #expect(atStart.start == 0 && abs(atStart.end - 2) < 0.001)
        let atEnd = PassagePlanner.retrySlice(for: Span(start: 9.5, end: 10), duration: 10)
        #expect(atEnd.end == 10 && abs(atEnd.start - 8) < 0.001)
    }

    @Test("Mots retranscrits : seulement ceux du passage, sans doublon")
    func retryWords() {
        let span = Span(start: 4, end: 8)
        let existing = [word("avant", 3.2, 3.9), word("après", 8.1, 8.6)]
        let candidates = [
            word("ant", 3.6, 3.95),      // fin du mot voisin, dans la marge
            word("bonjour", 4.1, 4.6),
            word("à", 4.7, 4.8),
            word("tous", 4.9, 7.9),
            word("après", 8.05, 8.6),    // déjà là
        ]
        let kept = PassagePlanner.wordsForSpan(candidates, span: span, existing: existing)
        #expect(kept.map(\.text) == ["bonjour", "à", "tous"])
    }

    @Test("Mot voisin réentendu un peu décalé : pas de « tests tests »")
    func retryTextDuplicates() {
        let existing = [word("les", 1.8, 2.15), word("tests", 2.2, 2.6)]
        let span = Span(start: 2.6, end: 6)
        let candidates = [
            word("Tests,", 2.55, 2.95),   // « tests » décalé de 0,35 s : à peine recouvert, mais même mot
            word("machin", 3.0, 3.4),
            word("tests", 3.5, 3.9),      // milieux à 1,5 s : un vrai second « tests »
        ]
        let kept = PassagePlanner.wordsForSpan(candidates, span: span, existing: existing)
        #expect(kept.map(\.text) == ["machin", "tests"])
    }

    @Test("Retranscription partielle : les trous restants passent à l'essai suivant, puis reçoivent un repère")
    func partialRetry() async throws {
        // Un passage de 20 s dont la fenêtre n'a rien donné.
        let region = Span(start: 0, end: 20)
        let plan = PassagePlanner.Plan(regions: [region], speech: [region], windows: [
            PassagePlanner.Window(start: 0, end: 20, regions: [region]),
        ])
        let pending = PassagePlanner.retrySpans(regions: plan.speech, emptyWindows: plan.windows, words: [])
        #expect(pending == [region])

        var requested: [[Span]] = []
        let result = try await PassagePlanner.verify(pending: pending, words: [], attempts: 3, plan: plan, duration: 20) { attempt, slices in
            requested.append(slices)
            switch attempt {
            case 0:
                // Un seul mot sur 20 s.
                return [[[word("Bon.", 0.2, 0.5)]]]
            case 1:
                // Le reste est relu (la marge contient « Bon. » : pas de doublon) ; deux phrases sortent.
                return [[[word("Bon.", 0.25, 0.55)], words("alors on commence", 5, 7), [word("voilà", 9, 9.5)]]]
            default:
                // Premier trou : échec ; second trou : toujours rien.
                return [nil, []]
            }
        }
        // Essai 1 : le passage entier ; essai 2 : ce qui suit « Bon. » ; essai 3 : les deux trous restants.
        #expect(requested.count == 3)
        #expect(requested[0] == [PassagePlanner.retrySlice(for: region, duration: 20)])
        #expect(requested[1].count == 1 && abs(requested[1][0].end - 20) < 0.001)
        #expect(requested[2].count == 2)

        #expect(result.filter { !$0.isUntranscribed }.map(\.text) == ["Bon.", "alors", "on", "commence", "voilà"])
        let marks = result.filter(\.isUntranscribed)
        #expect(marks.count == 2)
        #expect(abs(marks[0].start - 0.5) < 0.01 && abs(marks[0].end - 5) < 0.01)
        #expect(abs(marks[1].start - 9.5) < 0.01 && marks[1].end == 20)
        // Rien entre 7 et 9 s (2 s : trop court pour un repère), et l'ordre est rétabli.
        #expect(result.map(\.start) == result.map(\.start).sorted())
    }

    @Test("Ce qui reste d'un passage après un essai")
    func remainingSpans() {
        let span = Span(start: 10, end: 30)
        // Rien trouvé : tout le passage.
        #expect(PassagePlanner.remainingSpans(of: span, found: [], words: []) == [span])
        // Des mots au début et au milieu : les trous de 3 s et plus.
        let found = words("on y va", 10.2, 11.5) + words("et après", 20, 21)
        let left = PassagePlanner.remainingSpans(of: span, found: found, words: found)
        #expect(left.count == 2)
        #expect(abs(left[0].start - 11.48) < 0.01 && left[0].end == 20)
        #expect(abs(left[1].start - 20.98) < 0.01 && left[1].end == 30)
        // Bien couvert : plus rien.
        let dense = words("un deux trois quatre cinq six sept huit neuf dix", 10, 30)
        #expect(PassagePlanner.remainingSpans(of: span, found: dense, words: dense).isEmpty)
    }

    @Test("Repères pour les passages restés vides, sauf les très courts")
    func placeholders() {
        let marks = PassagePlanner.placeholders(for: [Span(start: 3.67, end: 16.5), Span(start: 20, end: 20.4)])
        #expect(marks.count == 1)
        #expect(marks[0].kind == .untranscribed)
        #expect(marks[0].text.isEmpty)
        #expect(marks[0].start == 3.67 && marks[0].end == 16.5)
    }

    @Test("Mots d'un extrait remis à l'heure du fichier")
    func shiftsWords() {
        let shifted = PassagePlanner.shift(
            [word("a", 0.2, 0.5), word("b", 9.8, 10.4)],
            by: 30,
            within: Span(start: 30, end: 40)
        )
        #expect(zip(shifted.map(\.start), [30.2, 39.8]).allSatisfy { abs($0 - $1) < 0.0001 })
        #expect(zip(shifted.map(\.end), [30.5, 40]).allSatisfy { abs($0 - $1) < 0.0001 })
    }
}

@Suite("Garde-fou contre les hallucinations")
struct HallucinationTests {
    /// Parole de la diarisation jusqu'à 16,2 s, puis un passage trouvé par l'énergie seule (musique, voix manquée).
    private let speech = [Span(start: 0, end: 4.1), Span(start: 4.5, end: 16.2)]
    private let energyOnly = Span(start: 20, end: 30)
    private var regions: [Span] { speech + [energyOnly] }

    private func clean(_ segments: [[TranscriptWord]]) -> [String] {
        PassagePlanner.removeHallucinations(segments, regions: regions, speech: speech).map(\.text)
    }

    @Test("Un mot loin de toute parole est retiré, un mot proche est gardé")
    func outsideSpeech() {
        let kept = clean([
            [word("Ok,", 15.0, 15.4), word("clair.", 16.3, 16.6)],   // 0,1 s après la fin : toléré
            [word("Merci.", 17.0, 17.5)],                           // 0,8 s après : retiré
        ])
        #expect(kept == ["Ok,", "clair."])
    }

    @Test("Génériques de sous-titres retirés, même collés à une vraie phrase")
    func credits() {
        let kept = clean([
            words("Oui, c'est bien noté.", 13.9, 15.5) + words("Sous-titrage Société Radio-Canada", 15.6, 16.1),
            words("Sous-titres réalisés par la communauté d'Amara.org", 1, 3),
            words("SOUS-TITRAGE ST' 501", 5, 6),
            words("Sous-titrage Société Radio-Canada", 22, 24),
        ])
        #expect(kept == ["Oui,", "c'est", "bien", "noté."])
    }

    @Test("Formules de fin : gardées dans la parole de la diarisation, retirées hors de la parole")
    func closings() {
        let kept = clean([
            words("Merci d'avoir regardé !", 5, 6),               // dans la parole : une vraie phrase
            words("Merci d'avoir regardé le dossier.", 7, 9),
            words("Thank you for watching.", 22, 23),             // sur de la musique : retirée
            words("Merci d'avoir regardé.", 26, 27.5),            // même sûre d'elle : retirée
            words("Thanks for watching", 16.0, 16.6),             // surtout après la fin de la parole : retirée
        ])
        #expect(kept == ["Merci", "d'avoir", "regardé", "!", "Merci", "d'avoir", "regardé", "le", "dossier."])
    }

    @Test("Les mots d'une formule pris isolément ne sont jamais retirés")
    func partialMatches() {
        let segment = words("Radio-Canada a diffusé les sous-titres de la société hier", 5, 9)
        let kept = PassagePlanner.removeHallucinations([segment], regions: regions, speech: speech)
        #expect(kept == segment)
    }

    @Test("Mots entendus grâce à l'énergie seule : gardés s'ils sont nets, retirés sinon")
    func energyOnlyWords() {
        let kept = clean([
            words("Alors, commence.", 21, 22.5, confidence: 0.85),     // voix faible manquée par la diarisation
            words("Bienvenue à tous", 24, 26, confidence: 0.3),     // texte inventé sur de la musique
            [word("…", 27, 27.3, confidence: 0.9)],                 // ponctuation seule
        ])
        #expect(kept == ["Alors,", "commence."])
    }

    @Test("Un segment à cheval : la partie dans la parole reste, la formule sur la musique part")
    func mixedSegment() {
        let segment = [word("Oui.", 15.5, 16.0)] + words("Merci d'avoir regardé", 21, 22.5)
        #expect(clean([segment]) == ["Oui."])
        // Groupe peu sûr à cheval : seule la partie hors parole est jugée.
        let unsure = words("Bon, on y va", 14, 15.5, confidence: 0.2) + words("la la la", 22, 23, confidence: 0.2)
        #expect(clean([unsure]) == ["Bon,", "on", "y", "va"])
    }

    @Test("Une fin de phrase juste après un tour coupé trop tôt est gardée, même peu sûre")
    func tailAfterSpeech() {
        let speech = [Span(start: 0, end: 10)]
        let regions = speech + [Span(start: 10, end: 14)]
        let tail = words("et puis voilà", 10.8, 12.0, confidence: 0.2)   // prolonge la parole
        let far = words("la la", 12.6, 13.5, confidence: 0.2)            // à 2,6 s : jugé seul
        let kept = PassagePlanner.removeHallucinations([tail, far], regions: regions, speech: speech).map(\.text)
        #expect(kept == ["et", "puis", "voilà"])
    }

    @Test("Moitié dans la parole ou non")
    func mostlyInSpeech() {
        #expect(PassagePlanner.isMostlyInSpeech(words("un deux", 15, 16), speech: speech))
        #expect(!PassagePlanner.isMostlyInSpeech(words("un deux", 16, 17), speech: speech))
        #expect(!PassagePlanner.isMostlyInSpeech(words("un deux", 22, 23), speech: []))
        #expect(!PassagePlanner.isMostlyInSpeech([], speech: speech))
    }

    @Test("Normalisation : sans casse, accents ni ponctuation")
    func normalization() {
        #expect(PassagePlanner.normalizedTokens("Sous-titres réalisés par la communauté d'Amara.org")
            == ["sous", "titres", "realises", "par", "la", "communaute", "d", "amara", "org"])
        #expect(PassagePlanner.normalizedTokens("ST’ 501.") == ["st", "501"])
    }
}

@Suite("Passages non transcrits dans la transcription")
struct UntranscribedModelTests {
    private func sampleTranscript() -> Transcript {
        let turns = [
            TranscriptBuilder.SpeakerTurn(speaker: "A", start: 0.6, end: 2.8),
            TranscriptBuilder.SpeakerTurn(speaker: "B", start: 3.6, end: 16.5),
            TranscriptBuilder.SpeakerTurn(speaker: "A", start: 17, end: 18),
        ]
        let all = words("Alors commence avec les tests.", 0.7, 2.7)
            + [.untranscribed(start: 3.67, end: 16.5)]
            + words("Ok, clair.", 17, 18)
        let labeled = TranscriptBuilder.assignSpeakers(words: all, turns: turns)
        return Transcript(
            engineID: EngineRegistry.localWhisperID, engineName: "Whisper", languageCode: "fr",
            createdAt: Date(timeIntervalSinceReferenceDate: 800_000_000),
            segments: TranscriptBuilder.makeSegments(from: labeled)
        )
    }

    @Test("Le repère garde son passage et prend le speaker de ce passage")
    func keepsPlaceholder() throws {
        let transcript = sampleTranscript()
        #expect(transcript.segments.map(\.speakerID) == ["S1", "S2", "S1"])
        let mark = try #require(transcript.segments[1].words.first)
        #expect(mark.isUntranscribed)
        #expect(mark.start == 3.67 && mark.end == 16.5)
        #expect(transcript.untranscribedPassages.count == 1)
    }

    @Test("Ni compté comme un mot, ni présent dans le texte")
    func notCounted() {
        let transcript = sampleTranscript()
        #expect(transcript.wordCount == 7)
        #expect(transcript.segments[1].text.isEmpty)
        let mixed = TranscriptSegment(speakerID: "S1", words: [
            word("avant", 0, 1), .untranscribed(start: 1, end: 5), word("après", 5, 6),
        ])
        #expect(mixed.text == "avant après")
    }

    @Test("JSON : aller-retour, et les anciennes transcriptions se lisent toujours")
    func json() throws {
        let transcript = sampleTranscript()
        let data = try JSONEncoder().encode(transcript)
        #expect(String(decoding: data, as: UTF8.self).contains("\"untranscribed\""))
        let decoded = try JSONDecoder().decode(Transcript.self, from: data)
        #expect(decoded == transcript)

        let old = """
        {"formatVersion":1,"engineID":"local.whisperkit","engineName":"Whisper","languageCode":"fr",
         "createdAt":0,"segments":[{"id":"6F2E4C1A-0000-4000-8000-000000000001","speakerID":"S1",
         "words":[{"text":"Bonjour","start":0,"end":0.4,"kind":"word"},{"text":"(rires)","start":0.5,"end":1,"kind":"audioEvent"}]}]}
        """
        let legacy = try JSONDecoder().decode(Transcript.self, from: Data(old.utf8))
        #expect(legacy.wordCount == 2)
        #expect(legacy.untranscribedPassages.isEmpty)
    }

    @Test("Lecture : le repère est le « mot » en cours pendant son passage")
    func playback() {
        let transcript = sampleTranscript()
        let timeline = PlaybackTimeline(segments: transcript.segments)
        let location = timeline.locate(10)
        #expect(location?.segment == transcript.segments[1].id)
        #expect(location?.word == 0)
    }
}
