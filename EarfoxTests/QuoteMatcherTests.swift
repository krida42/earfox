import Foundation
import Testing
@testable import Earfox

/// Retrouver les mots cités par le LLM dans la transcription.
@Suite("Relecture : citations")
struct QuoteMatcherTests {
    private func segments(_ turns: [String]) -> [TranscriptSegment] {
        TestTranscripts.make(turns.map { ("S1", $0) }).segments
    }

    private func locate(
        _ quote: String, turn: Int, in turns: [String],
        allowed: Range<Int>? = nil, taken: [Int: [Range<Int>]] = [:]
    ) -> QuoteMatcher.Match? {
        let segments = segments(turns)
        return QuoteMatcher.locate(quote: quote, turnIndex: turn, in: segments, allowed: allowed ?? 0..<segments.count, taken: taken)
    }

    @Test("Citation exacte : casse et ponctuation de bord ignorées, original = texte brut")
    func exact() throws {
        let match = try #require(locate("peut-être avec chloe", turn: 0, in: ["Peut-être avec Chloe, dis-moi."]))
        #expect(match.segmentIndex == 0)
        #expect(match.wordRange == 0..<3)
        #expect(match.original == "Peut-être avec Chloe,")
    }

    @Test("Accents : l'identique passe avant la forme sans accents")
    func accents() throws {
        // Sans accents seulement : « Chloe » retrouve « Chloé ».
        let loose = try #require(locate("Chloe", turn: 0, in: ["On attend Chloé, merci."]))
        #expect(loose.original == "Chloé,")
        // Les deux formes dans le tour : la citation exacte gagne, même si elle vient après.
        let exact = try #require(locate("Chloé", turn: 0, in: ["chloe dit bonjour à Chloé."]))
        #expect(exact.wordRange == 4..<5)
    }

    @Test("Apostrophes typographiques et droites se valent")
    func apostrophes() throws {
        let curly = try #require(locate("élevant l’ab", turn: 0, in: ["chez élevant l'ab on travaille"]))
        #expect(curly.wordRange == 1..<3)
        #expect(curly.original == "élevant l'ab")
        let straight = try #require(locate("aujourd'hui", turn: 0, in: ["L’idée aujourd’hui, c’est"]))
        #expect(straight.original == "aujourd’hui,")
    }

    @Test("Mode exposé : à l'identique, sans accents")
    func modes() throws {
        let exact = try #require(locate("avec Chloé", turn: 0, in: ["Demain, avec Chloé."]))
        #expect(exact.mode == .exact)
        #expect(exact.isCertain)
        let loose = try #require(locate("avec Chloe", turn: 0, in: ["Demain, avec Chloé."]))
        #expect(loose.mode == .withoutAccents)
        #expect(loose.isCertain)
    }

    @Test("Mots répétés : la première occurrence libre, et le nombre d'occurrences")
    func repeatedWords() throws {
        let turns = ["le chat et le chat et le chat"]
        let first = try #require(locate("le chat", turn: 0, in: turns))
        #expect(first.wordRange == 0..<2)
        #expect(first.occurrences == 3)
        let second = try #require(locate("le chat", turn: 0, in: turns, taken: [0: [0..<2]]))
        #expect(second.wordRange == 3..<5)
        let third = try #require(locate("le chat", turn: 0, in: turns, taken: [0: [0..<2, 3..<5]]))
        #expect(third.wordRange == 6..<8)
        // Toutes prises : chevauchement, la première proposition est gardée.
        #expect(locate("le chat", turn: 0, in: turns, taken: [0: [0..<2, 3..<5, 6..<8]]) == nil)
    }

    @Test("Mauvais numéro de tour : cherchée dans les voisins, pas plus loin, et signalée comme incertaine")
    func wrongTurn() throws {
        let turns = ["un deux trois", "quatre cinq six", "sept huit neuf", "dix onze douze"]
        let previous = try #require(locate("cinq six", turn: 2, in: turns))
        #expect(previous.segmentIndex == 1)
        #expect(!previous.isInIndicatedTurn)
        #expect(!previous.isCertain)
        #expect(try #require(locate("sept huit", turn: 1, in: turns)).segmentIndex == 2)
        #expect(locate("dix onze", turn: 0, in: turns) == nil)
    }

    @Test("Voisins : seulement si la citation est absente du tour indiqué, et unique autour")
    func neighbourRules() throws {
        // Présente dans les deux voisins : ambigu.
        #expect(locate("la mer", turn: 1, in: ["Je vais à la mer", "Il a vu le maire", "Puis la mer encore"]) == nil)
        // Deux fois chez le même voisin : ambigu.
        #expect(locate("la mer", turn: 1, in: ["la mer et la mer", "Il a vu le maire"]) == nil)
        // Approchante (4 mots, un mot proche) dans le tour indiqué : on y reste, même si un voisin l'a telle quelle.
        let turns = ["sur le premier avril", "on part sur le premier avrill alors"]
        let match = try #require(locate("sur le premier avril", turn: 1, in: turns))
        #expect(match.segmentIndex == 1)
        #expect(match.mode == .oneWordOff)
    }

    @Test("Tour de contexte seul : la citation y est écartée")
    func contextOnlyTurns() throws {
        let turns = ["un deux trois", "quatre cinq six", "sept huit neuf"]
        // Trouvée dans le tour indiqué, mais il n'est là que pour le contexte.
        #expect(locate("un deux", turn: 0, in: turns, allowed: 1..<2) == nil)
        // Trouvée chez un voisin de contexte seul.
        #expect(locate("sept huit", turn: 1, in: turns, allowed: 1..<2) == nil)
        // Le tour indiqué est du contexte, mais les mots sont dans le tour à relire voisin.
        #expect(try #require(locate("cinq six", turn: 0, in: turns, allowed: 1..<2)).segmentIndex == 1)
    }

    @Test("Introuvable")
    func notFound() {
        #expect(locate("rien à voir", turn: 0, in: ["bonjour tout le monde"]) == nil)
        #expect(locate("   ", turn: 0, in: ["bonjour"]) == nil)
        #expect(locate("bonjour", turn: 5, in: ["bonjour"]) == nil)
    }

    @Test("Chevauchement partiel avec une proposition déjà prise : écartée")
    func overlap() {
        #expect(locate("tout le monde", turn: 0, in: ["bonjour tout le monde"], taken: [0: [0..<2]]) == nil)
        // Plage voisine sans chevauchement : acceptée.
        #expect(locate("le monde", turn: 0, in: ["bonjour tout le monde"], taken: [0: [0..<2]])?.wordRange == 2..<4)
    }

    @Test("Un mot différent toléré à partir de 4 mots, s'il est proche et que l'endroit est unique")
    func oneWordOff() throws {
        let turns = ["on part sur le premier avril alors"]
        let match = try #require(locate("sur le premier avrill", turn: 0, in: turns))
        #expect(match.wordRange == 2..<6)
        #expect(match.mode == .oneWordOff)
        #expect(!match.isCertain)
        // 3 mots : plus de tolérance (« de la mer » ne doit pas se poser sur « de la mère » ni ailleurs).
        #expect(locate("le premier avrill", turn: 0, in: turns) == nil)
        #expect(locate("de la mer", turn: 0, in: ["Je pense de la maison puis on parle de la mère du village"]) == nil)
        // Mot différent mais pas proche : non.
        #expect(locate("sur le premier janvier", turn: 0, in: turns) == nil)
        // 2 mots différents sur 4 : non.
        #expect(locate("sur la premier avrill", turn: 0, in: turns) == nil)
        // Deux endroits approchants dans le tour : ambigu, abandon.
        #expect(locate("le chat noir dor", turn: 0, in: ["le chat noir dort et le chat noir dore"]) == nil)
    }

    @Test("Mots proches et ressemblance")
    func closeness() {
        #expect(QuoteMatcher.isClose("mer", "mere"))
        #expect(QuoteMatcher.isClose("camil", "camille"))
        #expect(!QuoteMatcher.isClose("de", "la"))
        #expect(!QuoteMatcher.isClose("avril", "janvier"))
        #expect(QuoteMatcher.editDistance("chat", "chats") == 1)
        #expect(QuoteMatcher.similarity("Tu m'as,", "Thomas,") > 0.6)
        #expect(QuoteMatcher.similarity("oui", "non, je refuse de signer") < 0.4)
    }

    @Test("Jamais sur un passage non transcrit ni sur un son")
    func barriers() {
        let turns = ["avant […] après (rires) fin"]
        #expect(locate("avant après", turn: 0, in: turns) == nil)
        #expect(locate("après fin", turn: 0, in: turns) == nil)
        #expect(locate("(rires)", turn: 0, in: turns) == nil)
        #expect(locate("[…]", turn: 0, in: turns) == nil)
        #expect(locate("après", turn: 0, in: turns)?.wordRange == 2..<3)
    }

    @Test("Un mot fait seulement de ponctuation est sauté")
    func punctuationWord() throws {
        let match = try #require(locate("bon alors", turn: 0, in: ["bon — alors on y va"]))
        #expect(match.wordRange == 0..<3)
        #expect(match.original == "bon — alors")
    }

    @Test("Comparaison du remplacement avec l'original")
    func sameText() {
        #expect(QuoteMatcher.isSameText("Chloé,", "Chloé"))
        #expect(QuoteMatcher.isSameText("c’est  bien", "c'est bien."))
        #expect(!QuoteMatcher.isSameText("a", "à"))
        // Casse seule : la consigne l'interdit, ce n'est pas une correction.
        #expect(QuoteMatcher.isSameText("bof bof", "Bof bof"))
    }

    @Test("Ponctuation de bord reportée quand le LLM l'oublie")
    func edgePunctuation() {
        #expect(QuoteMatcher.restoringEdgePunctuation(of: "Eleven Lab,", to: "ElevenLabs") == "ElevenLabs,")
        #expect(QuoteMatcher.restoringEdgePunctuation(of: "« élevant", to: "ElevenLabs") == "« ElevenLabs")
        #expect(QuoteMatcher.restoringEdgePunctuation(of: "avril ?", to: "avril") == "avril ?")
        // Déjà ponctué de ce côté : on n'y touche pas.
        #expect(QuoteMatcher.restoringEdgePunctuation(of: "avril,", to: "avril.") == "avril.")
        // Apostrophe finale : ce n'est pas de la ponctuation à reporter.
        #expect(QuoteMatcher.restoringEdgePunctuation(of: "l'", to: "la") == "la")
        #expect(QuoteMatcher.restoringEdgePunctuation(of: "Camil,", to: "") == "")
    }
}
