import SwiftUI

/// Message passager en bas de la transcription, au-dessus du lecteur. Disparaît seul après quelques secondes.
struct ToastOverlay: View {
    @Environment(AppState.self) private var appState

    /// Durée d'affichage d'un message.
    static let duration: Duration = .seconds(4)

    var body: some View {
        ZStack {
            if let toast = appState.toast {
                ToastView(toast: toast) {
                    toast.action?()
                    withAnimation(Theme.spring) { appState.dismissToast(toast.id) }
                }
                .id(toast.id)
                .transition(.move(edge: .bottom).combined(with: .opacity).combined(with: .scale(scale: 0.96, anchor: .bottom)))
                .task(id: toast.id) {
                    try? await Task.sleep(for: Self.duration)
                    guard !Task.isCancelled else { return }
                    withAnimation(Theme.spring) { appState.dismissToast(toast.id) }
                }
            }
        }
        .animation(Theme.spring, value: appState.toast)
        .padding(.bottom, 14)
    }
}

struct ToastView: View {
    let toast: Toast
    var onAction: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: toast.systemImage)
                .foregroundStyle(.tint)
            Text(verbatim: toast.message)
                .lineLimit(1)
            if let title = toast.actionTitle {
                Text(verbatim: "·")
                    .foregroundStyle(.tertiary)
                Button(title, action: onAction)
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                    .fontWeight(.semibold)
                    .pointerStyle(.link)
            }
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        .accessibilityElement(children: .combine)
    }
}
