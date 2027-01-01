import Foundation

/// Réglages personnels lus par le cœur de l'app (UserDefaults). Le champ qui les modifie vit dans les Réglages.
nonisolated enum UserSettings {
    /// Prénom de l'utilisateur (`String`). En appel, il est proposé pour la voix du micro quand elle est seule
    /// (SPEC : « Toi »).
    static let firstNameKey = "user.firstName"

    /// Prénom rempli, sans espaces autour ; nil s'il est vide ou absent.
    static func firstName(in defaults: UserDefaults) -> String? {
        let value = defaults.string(forKey: firstNameKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? nil : value
    }
}
