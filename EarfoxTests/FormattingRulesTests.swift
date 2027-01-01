import Foundation
import Testing
@testable import Earfox

/// Règles fixes de la mise en forme : bruits de remplissage, pauses, tics lexicaux, sons, langues.
@Suite("Mise en forme : règles fixes")
struct FormattingRulesTests {
    typealias F = FormattingFixtures

    // MARK: - Bruits de remplissage

    @Test("« mmh » ou « hum hum » formant à lui seul une réplique : gardé")
    func backchannelKept() {
        #expect(F.clean("mmh") == "mmh")
        #expect(F.clean("Hum hum.") == "Hum hum.")
        #expect(F.rules("mmh").allSatisfy { !$0.removed })
        // Dans une phrase, ce n'est plus une réponse.
        #expect(F.clean("Mmh, d'accord.") == "D'accord.")
    }

    @Test("« euh » au milieu d'une phrase : retiré, sans « … »")
    func fillerInMiddleRemoved() throws {
        let tokens = F.rules("Je pense euh que c'est bien.")
        #expect(F.cleanText(tokens) == "Je pense que c'est bien.")
        let filler = try #require(tokens.first { $0.text == "euh" })
        #expect(filler.removed)
        #expect(filler.removalReason == .filler)
        #expect(!filler.ellipsis)
        #expect(tokens.count == 6)
    }

    @Test("« euh » suivi d'une vraie pause : remplacé par « … »")
    func fillerBeforePauseBecomesEllipsis() {
        let tokens = F.rules("Je pense euh | que c'est bien.")
        #expect(F.cleanText(tokens) == "Je pense… que c'est bien.")
        #expect(tokens.filter(\.ellipsis).map(\.text) == ["euh"])
        #expect(tokens.first { $0.text == "euh" }?.removed == true)
        // Variantes, et un remplissage en fin de tour (la phrase reste en suspens).
        #expect(F.clean("Il faut heu | voir.") == "Il faut… voir.")
        #expect(F.clean("C'est ça, euh") == "C'est ça…")
    }

    @Test("Seuil de pause : 0,6 s par défaut, réglable")
    func pauseThreshold() {
        // 0,1 s entre deux mots : pas de pause.
        #expect(F.clean("Je pense euh que oui.") == "Je pense que oui.")
        // 1,1 s : pause, sauf si le seuil est plus long.
        #expect(F.clean("Je pense euh | que oui.") == "Je pense… que oui.")
        #expect(F.clean("Je pense euh | que oui.", options: FormattingOptions(pauseThreshold: 2)) == "Je pense que oui.")
    }

    @Test("« euh » en tout début de réplique : retiré, sans « … », majuscule reportée")
    func fillerAtStartRemoved() {
        let tokens = F.rules("Euh, | on y va.")
        #expect(F.cleanText(tokens) == "On y va.")
        #expect(!tokens.contains { $0.ellipsis })
        #expect(F.clean("Euh | hum | bon, on commence.") == "Bon, on commence.")
    }

    @Test("Jamais deux « … » de suite")
    func neverTwoEllipses() {
        let tokens = F.rules("Alors euh | heu | on y va.")
        #expect(F.cleanText(tokens) == "Alors… on y va.")
        #expect(tokens.count { $0.ellipsis } == 1)
        // Le moteur avait déjà mis « … » : pas de second.
        #expect(F.clean("Alors… euh | on y va.") == "Alors… on y va.")
    }

    @Test("Fin de phrase portée par un remplissage : reportée sur le mot d'avant")
    func sentenceEndCarried() {
        #expect(F.clean("C'est bien euh.") == "C'est bien.")
        #expect(F.clean("Tu viens euh?") == "Tu viens\u{00A0}?")
    }

    // MARK: - Tics lexicaux

    @Test("Tics lexicaux gardés par défaut, retirés avec l'option")
    func lexicalTics() {
        let text = "Du coup, en fait, c'est genre trop bien, tu vois."
        #expect(F.clean(text) == text)
        let tokens = F.rules(text, options: FormattingOptions(removeLexicalTics: true))
        #expect(F.cleanText(tokens) == "C'est trop bien.")
        #expect(tokens.filter(\.removed).allSatisfy { $0.removalReason == .lexicalTic })
        #expect(tokens.filter(\.removed).map(\.text) == ["Du", "coup,", "en", "fait,", "genre", "tu", "vois."])

        let english = "So, like, it was fine, you know."
        #expect(F.clean(english, languageCode: "en") == english)
        #expect(F.clean(english, languageCode: "en", options: FormattingOptions(removeLexicalTics: true)) == "So, it was fine.")
        #expect(F.clean("I mean, it works.", languageCode: "en", options: FormattingOptions(removeLexicalTics: true)) == "It works.")
    }

    @Test("Option des tics : les mêmes mots, quand ce ne sont pas des tics, restent")
    func lexicalTicsFalsePositives() {
        let options = FormattingOptions(removeLexicalTics: true)
        for text in [
            "Le bruit du coup de feu m'a réveillé.",
            "Il en fait trop.",
            "C'est le genre de film que j'aime.",
            "Tu vois la maison là-bas.",
            "Tu vois.",
        ] {
            #expect(F.clean(text, options: options) == text)
        }
        for text in ["I like it.", "Do you know him?", "I mean it.", "You know."] {
            #expect(F.clean(text, languageCode: "en", options: options) == text)
        }
    }

    // MARK: - Sons et passages non transcrits

    @Test("Sons et passages non transcrits gardés tels quels")
    func soundsKept() throws {
        #expect(F.clean("C'est drôle (rires) euh | non.") == "C'est drôle (rires) non.")
        #expect(F.clean("(rires)") == "(rires)")

        let tokens = F.rules("Je disais […] euh voilà.")
        let passage = try #require(tokens.first { $0.kind == .untranscribed })
        #expect(!passage.removed)
        let text = F.cleanText(tokens)
        #expect(text.hasPrefix("Je disais [passage non transcrit"))
        #expect(text.hasSuffix("] voilà."))
        #expect(!text.contains("euh"))
    }

    @Test("Chaque mot relu a exactement un jeton")
    func everyWordHasOneToken() {
        let transcript = F.transcript([("S1", "Euh | bon (rires) je pense euh | que […] du coup euh c'est ça euh")])
        let tokens = FormattingRules.apply(
            to: ReviewedText.words(of: transcript.segments[0], review: nil),
            languageCode: "fr", options: FormattingOptions(removeLexicalTics: true)
        )
        #expect(tokens.flatMap(\.sourceIndices) == Array(transcript.segments[0].words.indices))
    }

    // MARK: - Langues

    @Test("Anglais : uh, um, er retirés ; uh-huh, err gardés")
    func englishFillers() {
        #expect(F.clean("So um I think uh | we should go.", languageCode: "en") == "So I think… we should go.")
        #expect(F.clean("Hmm, that's odd.", languageCode: "en") == "That's odd.")
        #expect(F.clean("Well er we erm tried.", languageCode: "en") == "Well we tried.")
        #expect(F.clean("Uh-huh.", languageCode: "en") == "Uh-huh.")
        #expect(F.clean("Uh-huh, I agree.", languageCode: "en") == "Uh-huh, I agree.")
        #expect(F.clean("To err is human.", languageCode: "en") == "To err is human.")
    }

    @Test("Français : « eu » (participe) n'est pas un remplissage ; variantes reconnues")
    func frenchFillers() {
        #expect(F.clean("J'ai eu peur.") == "J'ai eu peur.")
        #expect(F.clean("On a euhh eum hmm fini.") == "On a fini.")
    }

    @Test("La liste dépend de la langue de la transcription")
    func listDependsOnLanguage() {
        #expect(F.clean("C'est um bien.", languageCode: "fr") == "C'est um bien.")
        #expect(F.clean("It's euh fine.", languageCode: "en") == "It's euh fine.")
        // Langue inconnue : seulement les sons sans ambiguïté (pas « um », « er »).
        #expect(F.clean("C'est um euh bien.", languageCode: nil) == "C'est um bien.")
        // Autre langue : sons communs seulement.
        #expect(F.clean("Es euh bueno, hmm, sí.", languageCode: "es") == "Es euh bueno, sí.")
        // Code régional.
        #expect(F.clean("Je pense euh que oui.", languageCode: "fr-CA") == "Je pense que oui.")
    }

    @Test("Motifs : syntaxe et correspondance")
    func patterns() {
        let euh = FormattingRules.pattern("e+u+h+")
        #expect(FormattingRules.matches("euh", euh))
        #expect(FormattingRules.matches("eeuhhh", euh))
        #expect(!FormattingRules.matches("eu", euh))
        let mm = FormattingRules.pattern("m2+")
        #expect(FormattingRules.matches("mm", mm))
        #expect(!FormattingRules.matches("m", mm))
        let er = FormattingRules.pattern("e+rm*")
        #expect(FormattingRules.matches("er", er))
        #expect(FormattingRules.matches("erm", er))
        #expect(!FormattingRules.matches("err", er))
    }
}
