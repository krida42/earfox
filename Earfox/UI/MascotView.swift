import AppKit
import SwiftUI

extension Theme {
    /// Police de lecture de la transcription.
    static let transcriptFont = Font.system(size: 15)
    /// Largeur de lecture confortable pour la transcription.
    static let readingWidth: CGFloat = 760
    /// Fond des cartes de contenu.
    static let cardFill = Color(nsColor: .controlBackgroundColor)
}

/// Le renard d'Earfox, avec une petite animation selon l'humeur.
struct MascotView: View {
    enum Mood {
        /// Immobile.
        case still
        /// Flotte doucement.
        case idle
        /// Travaille : petits sauts et oreilles qui bougent.
        case working
        /// Saute de joie (glisser-déposer).
        case excited
        /// Écoute : penche doucement la tête d'un côté puis de l'autre (enregistrement).
        case listening
    }

    var size: CGFloat = 96
    var mood: Mood = .idle

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let image = MascotImage(size: size)
        switch reduceMotion ? .still : mood {
        case .still:
            image
        case .idle:
            image.phaseAnimator([false, true]) { content, up in
                content
                    .offset(y: up ? -size * 0.04 : 0)
                    .scaleEffect(up ? 1.015 : 1, anchor: .bottom)
            } animation: { _ in
                .easeInOut(duration: 1.8)
            }
        case .working:
            image.keyframeAnimator(initialValue: MascotPose(), repeating: true) { content, pose in
                content
                    .rotationEffect(.degrees(pose.angle), anchor: .bottom)
                    .offset(y: pose.lift)
                    .scaleEffect(x: pose.squash, y: 2 - pose.squash, anchor: .bottom)
            } keyframes: { _ in
                KeyframeTrack(\.lift) {
                    SpringKeyframe(-size * 0.08, duration: 0.32, spring: .bouncy)
                    SpringKeyframe(0, duration: 0.32, spring: .bouncy)
                    LinearKeyframe(0, duration: 0.5)
                }
                KeyframeTrack(\.angle) {
                    CubicKeyframe(-5, duration: 0.32)
                    CubicKeyframe(5, duration: 0.32)
                    CubicKeyframe(0, duration: 0.5)
                }
                KeyframeTrack(\.squash) {
                    CubicKeyframe(0.97, duration: 0.16)
                    CubicKeyframe(1.02, duration: 0.32)
                    CubicKeyframe(1, duration: 0.66)
                }
            }
        case .listening:
            image.phaseAnimator([false, true]) { content, right in
                content
                    .rotationEffect(.degrees(right ? 3 : -3), anchor: .bottom)
                    .offset(y: right ? -size * 0.012 : 0)
            } animation: { _ in
                .easeInOut(duration: 1.9)
            }
        case .excited:
            image.phaseAnimator([false, true]) { content, up in
                content
                    .offset(y: up ? -size * 0.1 : 0)
                    .rotationEffect(.degrees(up ? 4 : -4), anchor: .bottom)
            } animation: { _ in
                .spring(response: 0.35, dampingFraction: 0.55)
            }
        }
    }
}

private struct MascotPose {
    var lift: CGFloat = 0
    var angle: Double = 0
    var squash: CGFloat = 1
}

private struct MascotImage: View {
    var size: CGFloat

    var body: some View {
        Group {
            if NSImage(named: "Mascot") != nil {
                Image("Mascot")
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                Image(systemName: "hare.fill")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(Theme.speakerColor(0))
                    .padding(size * 0.18)
            }
        }
        .frame(width: size, height: size)
        .shadow(color: .black.opacity(0.08), radius: size * 0.06, y: size * 0.04)
        .accessibilityHidden(true)
    }
}
