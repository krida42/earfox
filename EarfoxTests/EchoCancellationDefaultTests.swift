import Foundation
import Testing
@testable import Earfox

/// L'annulation d'écho de macOS baisse ou coupe le micro dans les autres apps (Discord…) : désactivée par défaut.
@Suite("Enregistrement : annulation d'écho désactivée par défaut")
struct EchoCancellationDefaultTests {
    private func freshDefaults() -> UserDefaults {
        let name = "earfox-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test("Rien de mémorisé : désactivée")
    func offWhenNothingStored() {
        #expect(RecordingPreferences.echoCancellation(in: freshDefaults()) == false)
        #expect(RecordingConfiguration().echoCancellation == false)
        #expect(RecordingConfiguration(mode: .call).effectiveEchoCancellation == false)
    }

    @Test("L'ancien réglage (« active », ancienne clé) est ignoré")
    func oldStoredValueIgnored() {
        let defaults = freshDefaults()
        defaults.set(true, forKey: "recording.echoCancellation")
        #expect(RecordingPreferences.echoCancellation(in: defaults) == false)
    }

    @Test("Activée à la main : gardée")
    func explicitOptInKept() {
        let defaults = freshDefaults()
        defaults.set(true, forKey: RecordingPreferences.echoCancellationKey)
        #expect(RecordingPreferences.echoCancellation(in: defaults))
        #expect(RecordingConfiguration(mode: .call, echoCancellation: true).effectiveEchoCancellation)
    }
}
