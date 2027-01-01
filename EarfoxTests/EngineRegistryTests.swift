import Foundation
import Testing
@testable import Earfox

/// Présélection du moteur dans la carte « Transcrire » (la touche Retour lance ce moteur) :
/// un enregistrement ne part jamais en ligne vers un service qui n'est pas le moteur par défaut.
@Suite("Moteurs : présélection")
@MainActor
struct EngineRegistryTests {
    static let scribe = EngineRegistry.scribeID
    static let openAI = EngineRegistry.openAIID
    static let local = EngineRegistry.localWhisperID

    /// Les trois moteurs, dans l'ordre d'affichage, avec leur disponibilité.
    func engines(scribe: Bool, openAI: Bool, local: Bool) -> [EngineDescriptor] {
        func descriptor(_ id: String, isLocal: Bool, available: Bool) -> EngineDescriptor {
            EngineDescriptor(id: id, name: id, subtitle: "", isLocal: isLocal, unavailableReason: available ? nil : "indisponible")
        }
        return [
            descriptor(Self.scribe, isLocal: false, available: scribe),
            descriptor(Self.openAI, isLocal: false, available: openAI),
            descriptor(Self.local, isLocal: true, available: local),
        ]
    }

    func preferred(default id: String, _ descriptors: [EngineDescriptor]) -> String? {
        EngineRegistry.preferredEngine(defaultID: id, among: descriptors)
    }

    @Test("Défaut jamais changé (Scribe) sans clé ElevenLabs : Whisper local, même avec une clé OpenAI")
    func fallsBackToLocalNotOpenAI() {
        #expect(preferred(default: Self.scribe, engines(scribe: false, openAI: false, local: true)) == Self.local)
        // La clé OpenAI ajoutée pour la relecture ne change rien.
        #expect(preferred(default: Self.scribe, engines(scribe: false, openAI: true, local: true)) == Self.local)
    }

    @Test("Moteur par défaut utilisable : toujours lui")
    func keepsAvailableDefault() {
        #expect(preferred(default: Self.scribe, engines(scribe: true, openAI: true, local: true)) == Self.scribe)
        #expect(preferred(default: Self.openAI, engines(scribe: true, openAI: true, local: true)) == Self.openAI)
        #expect(preferred(default: Self.local, engines(scribe: true, openAI: true, local: true)) == Self.local)
    }

    @Test("Seul un moteur en ligne qui n'est pas le défaut est utilisable : rien de présélectionné")
    func neverPreselectsUnchosenCloudEngine() {
        #expect(preferred(default: Self.scribe, engines(scribe: false, openAI: true, local: false)) == nil)
        // Défaut local momentanément indisponible (modèle en préparation, supprimé) : pas de bascule en ligne.
        #expect(preferred(default: Self.local, engines(scribe: true, openAI: true, local: false)) == nil)
        #expect(preferred(default: Self.openAI, engines(scribe: true, openAI: false, local: false)) == nil)
    }

    @Test("Défaut en ligne devenu indisponible : Whisper local s'il est là")
    func cloudDefaultFallsBackToLocal() {
        #expect(preferred(default: Self.openAI, engines(scribe: true, openAI: false, local: true)) == Self.local)
    }

    @Test("Aucun moteur utilisable, ou défaut inconnu : rien, ou Whisper local")
    func edgeCases() {
        #expect(preferred(default: Self.scribe, engines(scribe: false, openAI: false, local: false)) == nil)
        #expect(preferred(default: "moteur.disparu", engines(scribe: true, openAI: true, local: false)) == nil)
        #expect(preferred(default: "moteur.disparu", engines(scribe: true, openAI: true, local: true)) == Self.local)
    }
}
