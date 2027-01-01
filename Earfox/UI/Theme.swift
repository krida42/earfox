import SwiftUI

/// Couleurs et constantes visuelles d'Earfox.
/// Assets attendus dans `Resources/Assets.xcassets` : `AccentColor`, `Mascot` (le renard, fond transparent),
/// `AppIcon`, et les couleurs `Cream`, `Peach`, `Blush`.
enum Theme {
    /// Palette des speakers : couleurs système (adaptées au mode sombre), choisies pour être douces et distinctes.
    static let speakerPalette: [Color] = [
        Color(red: 0.95, green: 0.50, blue: 0.40), // corail (accent)
        .blue,
        .green,
        .purple,
        .pink,
        .teal,
        .indigo,
        .orange,
        .mint,
        .brown,
    ]

    static func speakerColor(_ index: Int) -> Color {
        speakerPalette[((index % speakerPalette.count) + speakerPalette.count) % speakerPalette.count]
    }

    static let cream = Color("Cream")
    static let peach = Color("Peach")
    static let blush = Color("Blush")

    /// Animation par défaut pour les changements d'état (ressort doux).
    static let spring = Animation.spring(response: 0.42, dampingFraction: 0.86)
    static let snappy = Animation.snappy(duration: 0.25)

    static let cornerRadius: CGFloat = 14

    /// Relecture : texte changé (correction en vigueur, proposition acceptée), fond bleu léger.
    static let reviewBlue = Color(red: 0.22, green: 0.52, blue: 0.98)
    /// Relecture : « besoin de toi », fond ambre.
    static let reviewAmber = Color(red: 0.99, green: 0.68, blue: 0.12)
}

enum TimeFormat {
    /// 75 → "1:15", 3725 → "1:02:05".
    static func clock(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }

    /// Durée lisible et traduite selon la langue du système : 42 → « 42 s », 75 → « 1 min », 3725 → « 1 h 2 min ».
    static func duration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "—" }
        if seconds < 59.5 {
            return Duration.seconds(max(1, Int(seconds.rounded())))
                .formatted(.units(allowed: [.seconds], width: .abbreviated))
        }
        let minutes = Int((seconds / 60).rounded())
        return Duration.seconds(minutes * 60)
            .formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
    }
}
