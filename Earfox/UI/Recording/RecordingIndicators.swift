import AppKit
import SwiftUI

extension Theme {
    /// Rouge de l'enregistrement (pastille, bouton Arrêter).
    static let recordingRed = Color(red: 0.96, green: 0.27, blue: 0.24)
    /// Couleur du niveau « Toi » (le micro) et de « L'appel » : celles des voix du micro et de l'appel dans la
    /// transcription.
    static let microphoneColor = speakerColor(0)
    static let callColor = speakerColor(1)
}

/// Pastille rouge de l'enregistrement, qui bat doucement pendant la capture.
struct RecordingDot: View {
    var size: CGFloat = 9
    var isPulsing = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let dot = Circle()
            .fill(Theme.recordingRed)
            .frame(width: size, height: size)
        if isPulsing && !reduceMotion {
            dot.phaseAnimator([false, true]) { content, dim in
                content
                    .opacity(dim ? 0.4 : 1)
                    .shadow(color: Theme.recordingRed.opacity(dim ? 0 : 0.55), radius: size * 0.45)
            } animation: { _ in
                .easeInOut(duration: 0.85)
            }
        } else {
            dot
        }
    }
}

/// Niveau d'une source en petites barres qui défilent, les plus récentes à droite. Une barre par mesure :
/// `tick` change à chaque nouvelle mesure de la session (~15 par seconde).
struct LevelBars: View {
    var level: Float
    var tick: TimeInterval
    var color: Color
    var barCount = 40
    var height: CGFloat = 30
    var spacing: CGFloat = 3

    @State private var history: [Float] = []

    var body: some View {
        HStack(alignment: .center, spacing: spacing) {
            ForEach(0..<barCount, id: \.self) { index in
                let value = index < history.count ? history[index] : 0
                Capsule()
                    .fill(color.opacity(0.4 + 0.6 * Double(index) / Double(max(1, barCount - 1))))
                    .frame(maxWidth: .infinity)
                    .frame(height: Self.barHeight(value, height: height))
            }
        }
        .frame(height: height)
        .animation(.smooth(duration: 0.16), value: history)
        .onAppear {
            if history.isEmpty { history = Array(repeating: 0, count: barCount) }
        }
        .onChange(of: tick) {
            var next = history.isEmpty ? Array(repeating: 0, count: barCount) : history
            next.append(level)
            next.removeFirst(max(0, next.count - barCount))
            history = next
        }
        .accessibilityElement()
        // Pourcentage selon la langue : « 42 % » en français, « 42% » en anglais.
        .accessibilityValue(Text(Double(level).formatted(.percent.precision(.fractionLength(0)))))
    }

    /// Le bruit de fond (bas de l'échelle en dB) reste à plat ; la voix fait monter les barres.
    static func barHeight(_ level: Float, height: CGFloat) -> CGFloat {
        let minimum = min(4, height)
        let shaped = CGFloat(max(0, min(1, (level - 0.18) / 0.72)))
        return minimum + shaped * (height - minimum)
    }
}

/// La mascotte qui écoute : la tête penchée et des ondes qui arrivent vers ses grandes oreilles, plus nettes
/// quand quelqu'un parle.
struct ListeningFox: View {
    var size: CGFloat = 116
    /// Niveau le plus fort des sources, 0…1.
    var level: Float
    var isListening: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        MascotView(size: size, mood: isListening ? .listening : .working)
            .frame(width: size * 2, height: size)
            .background {
                if isListening {
                    SoundWaves(size: size, level: level, isAnimated: !reduceMotion)
                        .transition(.opacity)
                }
            }
            .animation(Theme.spring, value: isListening)
    }
}

/// Arcs qui avancent vers chaque oreille, de part et d'autre de la mascotte.
private struct SoundWaves: View {
    var size: CGFloat
    var level: Float
    var isAnimated: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !isAnimated)) { context in
            let time = isAnimated ? context.date.timeIntervalSinceReferenceDate : 0.4
            Canvas { canvas, area in
                let strength = 0.3 + 0.7 * Double(max(0, min(1, (level - 0.15) / 0.7)))
                let center = CGPoint(x: area.width / 2, y: area.height / 2)
                for side in [-1.0, 1.0] {
                    // Source virtuelle loin sur le côté, à hauteur des oreilles.
                    let source = CGPoint(x: center.x + side * size * 0.98, y: center.y - size * 0.2)
                    for wave in 0..<3 {
                        let phase = (time / 1.7 + Double(wave) / 3).truncatingRemainder(dividingBy: 1)
                        let radius = size * (0.12 + 0.36 * phase)
                        let opacity = sin(phase * .pi) * strength
                        // L'arc regarde vers la mascotte.
                        let facing = side > 0 ? Angle.degrees(180) : Angle.degrees(0)
                        var arc = Path()
                        arc.addArc(center: source, radius: radius,
                                   startAngle: facing - .degrees(34), endAngle: facing + .degrees(34), clockwise: false)
                        canvas.stroke(arc, with: .color(Color.accentColor.opacity(opacity)),
                                      style: StrokeStyle(lineWidth: max(2, size * 0.026), lineCap: .round))
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Icône de la barre des menus : le renard d'Earfox, en symbole modèle (adapté au thème de la barre).
/// Pendant l'enregistrement, une pastille rouge s'ajoute ; pendant la préparation et la finalisation, un petit
/// anneau ouvert (en symbole modèle lui aussi).
enum FoxGlyph {
    enum State {
        case idle, recording, busy
    }

    static let idle = makeImage(.idle)
    static let recording = makeImage(.recording)
    static let busy = makeImage(.busy)

    static func image(for phase: RecordingController.Phase) -> NSImage {
        switch phase {
        case .idle: idle
        case .recording: recording
        case .starting, .stopping: busy
        }
    }

    private static func makeImage(_ state: State) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: true) { rect in
            NSGraphicsContext.saveGraphicsState()
            if state != .idle {
                // Un anneau vide autour de la pastille la détache du renard.
                let clip = NSBezierPath(rect: rect)
                clip.appendOval(in: dotRect.insetBy(dx: -1.4, dy: -1.4))
                clip.windingRule = .evenOdd
                clip.addClip()
            }
            // Modèle : seule l'opacité compte. Sinon, la couleur du texte de la barre (claire ou sombre).
            (state == .recording ? NSColor.labelColor : NSColor.black).setFill()
            foxPath().fill()
            NSGraphicsContext.restoreGraphicsState()
            switch state {
            case .idle:
                break
            case .recording:
                NSColor.systemRed.setFill()
                NSBezierPath(ovalIn: dotRect).fill()
            case .busy:
                // Anneau ouvert, comme une attente.
                let ring = NSBezierPath()
                ring.appendArc(
                    withCenter: NSPoint(x: dotRect.midX, y: dotRect.midY), radius: dotRect.width / 2 - 0.8,
                    startAngle: -60, endAngle: 230, clockwise: false
                )
                ring.lineWidth = 1.6
                ring.lineCapStyle = .round
                NSColor.black.setStroke()
                ring.stroke()
            }
            return true
        }
        image.isTemplate = state != .recording
        // Redessiné à chaque affichage : la couleur du renard suit l'apparence de la barre des menus.
        if state == .recording { image.cacheMode = .never }
        image.accessibilityDescription = switch state {
        case .idle: "Earfox"
        case .recording: String(localized: "Earfox, enregistrement en cours")
        case .busy: String(localized: "Earfox, finalisation en cours")
        }
        return image
    }

    nonisolated private static let dotRect = NSRect(x: 11.2, y: 11.2, width: 6.6, height: 6.6)

    /// Tête de renard en 18 × 18 (y vers le bas) : grandes oreilles pointues, joues larges, museau en pointe,
    /// yeux évidés.
    nonisolated static func foxPath() -> NSBezierPath {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: 2.2, y: 0.4))
        // Bord intérieur de l'oreille gauche, haut de la tête, bord intérieur de l'oreille droite.
        path.curve(to: NSPoint(x: 6.6, y: 5.6), controlPoint1: NSPoint(x: 4.4, y: 1.6), controlPoint2: NSPoint(x: 5.9, y: 3.6))
        path.curve(to: NSPoint(x: 11.4, y: 5.6), controlPoint1: NSPoint(x: 7.9, y: 4.8), controlPoint2: NSPoint(x: 10.1, y: 4.8))
        path.curve(to: NSPoint(x: 15.8, y: 0.4), controlPoint1: NSPoint(x: 12.1, y: 3.6), controlPoint2: NSPoint(x: 13.6, y: 1.6))
        // Bord extérieur de l'oreille droite jusqu'à la joue, puis le museau en pointe.
        path.curve(to: NSPoint(x: 16.8, y: 10.0), controlPoint1: NSPoint(x: 17.4, y: 3.4), controlPoint2: NSPoint(x: 17.6, y: 7.0))
        path.curve(to: NSPoint(x: 9.0, y: 16.9), controlPoint1: NSPoint(x: 14.6, y: 12.6), controlPoint2: NSPoint(x: 10.6, y: 15.4))
        path.curve(to: NSPoint(x: 1.2, y: 10.0), controlPoint1: NSPoint(x: 7.4, y: 15.4), controlPoint2: NSPoint(x: 3.4, y: 12.6))
        path.curve(to: NSPoint(x: 2.2, y: 0.4), controlPoint1: NSPoint(x: 0.4, y: 7.0), controlPoint2: NSPoint(x: 0.6, y: 3.4))
        path.close()
        // Yeux évidés.
        path.appendOval(in: NSRect(x: 5.3, y: 8.7, width: 1.9, height: 2.4))
        path.appendOval(in: NSRect(x: 10.8, y: 8.7, width: 1.9, height: 2.4))
        path.windingRule = .evenOdd
        return path
    }
}

extension RecordingConfiguration {
    /// « Appel · Tout le Mac », « Appel · Zoom », « Présentiel ».
    var summary: String {
        switch mode {
        case .inPerson:
            return String(localized: "Présentiel")
        case .call:
            switch systemAudio {
            case .allApps:
                return String(localized: "Appel · Tout le Mac")
            case .app(let bundleID):
                let name = AudibleApps.app(bundleID: bundleID)?.name ?? bundleID
                return String(localized: "Appel · \(name)")
            }
        }
    }
}
