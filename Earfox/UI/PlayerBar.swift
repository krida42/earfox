import SwiftUI

/// Une zone de la forme d'onde colorée selon le speaker.
struct WaveformSpan: Hashable {
    var start: TimeInterval
    var end: TimeInterval
    var color: Color

    static func spans(transcript: Transcript?, speakers: [Speaker]) -> [WaveformSpan] {
        guard let transcript else { return [] }
        let colors = Dictionary(uniqueKeysWithValues: speakers.map { ($0.id, Theme.speakerColor($0.colorIndex)) })
        return transcript.segments
            .map { WaveformSpan(start: $0.start, end: $0.end, color: colors[$0.speakerID] ?? Theme.speakerColor(0)) }
            .sorted { $0.start < $1.start }
    }
}

/// Barre de lecture flottante en verre, en bas du détail.
struct PlayerBar: View {
    let player: PlayerModel
    let spans: [WaveformSpan]
    var showsFollowButton: Bool

    @State private var keyMonitor = PlaybackKeyMonitor()

    var body: some View {
        HStack(spacing: 14) {
            HStack(spacing: 4) {
                TransportButton(systemImage: "gobackward.5", help: "Reculer de 5 s (←)") {
                    player.skip(by: -5)
                }
                Button(action: player.togglePlayPause) {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .contentTransition(.symbolEffect(.replace.downUp))
                        .frame(width: 38, height: 38)
                        .foregroundStyle(.white)
                        .background(Circle().fill(Color.accentColor.gradient))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(player.isPlaying ? "Pause (espace)" : "Lecture (espace)")
                TransportButton(systemImage: "goforward.5", help: "Avancer de 5 s (→)") {
                    player.skip(by: 5)
                }
            }
            .disabled(!player.canPlay)

            Text(TimeFormat.clock(player.currentTime))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, alignment: .trailing)

            if let error = player.loadError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                    .transition(.opacity)
            } else {
                WaveformView(player: player, spans: spans)
                    .frame(height: 34)
            }

            Text(TimeFormat.clock(player.duration))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, alignment: .leading)

            Menu {
                Picker("Vitesse", selection: Binding(get: { player.rate }, set: { player.setRate($0) })) {
                    ForEach(PlayerModel.rates, id: \.self) { rate in
                        Text(Self.rateLabel(rate)).tag(rate)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Text(Self.rateLabel(player.rate))
                    .font(.callout.weight(.medium).monospacedDigit())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(!player.canPlay)
            .help("Vitesse de lecture")

            if showsFollowButton {
                Button {
                    withAnimation(Theme.snappy) { player.followsPlayback.toggle() }
                } label: {
                    Image(systemName: "text.line.first.and.arrowtriangle.forward")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(player.followsPlayback ? Color.accentColor : Color.secondary)
                        .frame(width: 28, height: 28)
                        .background(
                            Circle().fill(player.followsPlayback ? Color.accentColor.opacity(0.14) : .clear)
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(player.followsPlayback ? "Ne plus suivre la lecture" : "Suivre la lecture")
                .transition(.scale.combined(with: .opacity))
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 16)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 20)
        .padding(.bottom, 14)
        .padding(.top, 6)
        .animation(Theme.snappy, value: showsFollowButton)
        .background(WindowReader { keyMonitor.window = $0 })
        .onAppear { keyMonitor.install(player: player) }
        .onDisappear { keyMonitor.uninstall() }
    }

    private static func rateLabel(_ rate: Float) -> String {
        "\(Double(rate).formatted(.number.precision(.fractionLength(0...2))))×"
    }
}

private struct TransportButton: View {
    let systemImage: String
    let help: LocalizedStringKey
    var action: () -> Void

    @State private var isHovered = false
    @State private var bounces = 0

    var body: some View {
        Button {
            bounces += 1
            action()
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .medium))
                .symbolEffect(.bounce, value: bounces)
                .frame(width: 30, height: 30)
                .background(Circle().fill(Color.primary.opacity(isHovered ? 0.08 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
    }
}

/// Forme d'onde cliquable et glissable, colorée par speaker. La partie déjà lue est pleine.
private struct WaveformView: View {
    let player: PlayerModel
    let spans: [WaveformSpan]

    @State private var hoverX: CGFloat?

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            Canvas { context, size in
                draw(in: &context, size: size)
            }
            .overlay(alignment: .topLeading) {
                if let hoverX, player.duration > 0 {
                    Text(TimeFormat.clock(Double(hoverX / width) * player.duration))
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.regularMaterial, in: Capsule())
                        .fixedSize()
                        .offset(x: min(max(0, hoverX - 18), width - 40), y: -22)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        player.scrub(to: time(at: value.location.x, width: width))
                        hoverX = min(max(0, value.location.x), width)
                    }
                    .onEnded { value in
                        player.endScrub(at: time(at: value.location.x, width: width))
                    }
            )
            .onContinuousHover { phase in
                switch phase {
                case .active(let location): hoverX = min(max(0, location.x), width)
                case .ended: hoverX = nil
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Position de lecture")
        .accessibilityValue(TimeFormat.clock(player.currentTime))
        .accessibilityAdjustableAction { direction in
            player.skip(by: direction == .increment ? 5 : -5)
        }
    }

    private func time(at x: CGFloat, width: CGFloat) -> TimeInterval {
        Double(min(max(0, x / width), 1)) * player.duration
    }

    private func draw(in context: inout GraphicsContext, size: CGSize) {
        let peaks = player.peaks
        let duration = player.duration
        let currentTime = player.currentTime
        let barStep: CGFloat = 3
        let barCount = max(1, Int(size.width / barStep))
        let barWidth: CGFloat = 2
        let neutral = Color.primary.opacity(0.45)
        let spanStarts = spans.map(\.start)

        for bar in 0..<barCount {
            let fraction = (Double(bar) + 0.5) / Double(barCount)
            let value: CGFloat
            if peaks.isEmpty {
                value = 0.06
            } else {
                let start = Int(Double(bar) / Double(barCount) * Double(peaks.count))
                let end = max(start + 1, Int(Double(bar + 1) / Double(barCount) * Double(peaks.count)))
                value = CGFloat(peaks[start..<min(end, peaks.count)].max() ?? 0)
            }
            let height = max(2.5, value * size.height)
            let rect = CGRect(
                x: CGFloat(bar) * barStep,
                y: (size.height - height) / 2,
                width: barWidth,
                height: height
            )
            let time = fraction * duration
            let color = spanColor(at: time, starts: spanStarts) ?? neutral
            let played = duration > 0 && time <= currentTime
            context.fill(
                Path(roundedRect: rect, cornerRadius: barWidth / 2),
                with: .color(color.opacity(played ? 1 : 0.32))
            )
        }

        if duration > 0 {
            let x = CGFloat(currentTime / duration) * size.width
            let head = CGRect(x: x - 1, y: 0, width: 2, height: size.height)
            context.fill(Path(roundedRect: head, cornerRadius: 1), with: .color(Color.accentColor))
        }
    }

    private func spanColor(at time: TimeInterval, starts: [TimeInterval]) -> Color? {
        guard let index = PlaybackTimeline.lastIndex(in: starts, notAfter: time) else { return nil }
        return time <= spans[index].end + 0.4 ? spans[index].color : nil
    }
}
