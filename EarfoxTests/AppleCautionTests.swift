import Foundation
import Testing
@testable import Earfox

/// Le modèle local d'Apple ne corrige d'office que vers un terme du glossaire.
@Suite("Relecture : prudence du modèle local")
struct AppleCautionTests {
    private let segment = UUID()

    private func item(_ original: String, _ replacement: String, level: ReviewItem.Level = .correction) -> ReviewItem {
        ReviewItem(level: level, segmentID: segment, wordRange: 0..<1, original: original, replacement: replacement, reason: "test")
    }

    private var apple: LLMModel { LLMCatalog.models.first { $0.provider == .appleIntelligence }! }
    private var claude: LLMModel { LLMCatalog.model(id: LLMCatalog.defaultModelID)! }
    private var glossary: [GlossaryEntry] { [GlossaryEntry(term: "Earfox", source: .manual)] }

    @Test("Apple : une correction vers un terme du glossaire reste appliquée")
    func glossaryCorrectionKept() {
        let result = ReviewCoordinator.applyingModelCaution([item("d'Air Fox", "d'Earfox.")], model: apple, glossary: glossary)
        #expect(result.first?.level == .correction)
    }

    @Test("Apple : une autre correction devient une suggestion")
    func otherCorrectionDowngraded() {
        let result = ReviewCoordinator.applyingModelCaution([item("l'ennui", "les tests")], model: apple, glossary: glossary)
        #expect(result.first?.level == .suggestion)
        #expect(result.first?.isInEffect == false)
    }

    @Test("Apple : suggestions et questions inchangées")
    func otherLevelsUnchanged() {
        let items = [item("a", "b", level: .suggestion), item("c", "", level: .question)]
        let result = ReviewCoordinator.applyingModelCaution(items, model: apple, glossary: glossary)
        #expect(result.map(\.level) == [.suggestion, .question])
    }

    @Test("Modèles en ligne : rien ne change")
    func onlineModelsUnchanged() {
        let result = ReviewCoordinator.applyingModelCaution([item("l'ennui", "la nuit")], model: claude, glossary: glossary)
        #expect(result.first?.level == .correction)
    }
}
