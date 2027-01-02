import Foundation
import Testing
@testable import Earfox

/// Le modèle de la mise en forme suit celui de la relecture, sauf si un autre est choisi.
@Suite("Mise en forme : choix du modèle")
struct FormattingModelSettingTests {
    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "earfox-formatting-model-\(UUID().uuidString)")!
    }

    @Test("Rien choisi : le modèle de la relecture, et il suit ses changements")
    func followsReview() {
        let defaults = makeDefaults()
        #expect(FormattingSettings.selectedModel(in: defaults).id == LLMCatalog.defaultModelID)
        defaults.set("openAI/gpt-6.2-sol", forKey: ReviewSettings.modelKey)
        #expect(FormattingSettings.selectedModel(in: defaults).id == "openAI/gpt-6.2-sol")
        // « Comme la relecture » dans le menu.
        defaults.set("", forKey: FormattingSettings.modelKey)
        #expect(FormattingSettings.selectedModel(in: defaults).id == "openAI/gpt-6.2-sol")
    }

    @Test("Un modèle choisi pour la mise en forme ne change pas celui de la relecture")
    func separateModel() {
        let defaults = makeDefaults()
        defaults.set(LLMCatalog.localServerModelID, forKey: ReviewSettings.modelKey)
        defaults.set(LLMCatalog.appleModelID, forKey: FormattingSettings.modelKey)
        #expect(FormattingSettings.selectedModel(in: defaults).id == LLMCatalog.appleModelID)
        #expect(ReviewSettings.selectedModel(in: defaults).id == LLMCatalog.localServerModelID)
    }

    @Test("Modèle retiré du catalogue : gardé tel quel, jamais remplacé en douce")
    func retiredModel() {
        let defaults = makeDefaults()
        defaults.set("openAI/gpt-5.5", forKey: FormattingSettings.modelKey)
        let model = FormattingSettings.selectedModel(in: defaults)
        #expect(model.isRetired)
        #expect(model.id == "openAI/gpt-5.5")
    }
}
