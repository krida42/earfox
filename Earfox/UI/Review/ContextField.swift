import SwiftUI

/// Champ « contexte » (de quoi ça parle, noms, sujets…) qui ne devient éditable qu'après un clic :
/// sinon macOS lui donnerait le focus à l'ouverture de la fenêtre, et Espace ne lancerait plus la lecture.
/// `onCommit` est appelé quand la saisie se termine (Retour, Échap, clic ailleurs).
struct ContextField: View {
    @Binding var text: String
    var placeholder = String(localized: "De quoi ça parle ? Noms, sujets…")
    var showsIcon = true
    var lineLimit: ClosedRange<Int> = 1...4
    var onCommit: () -> Void = {}

    @State private var isEditing = false
    @State private var isHovered = false
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if showsIcon {
                Image(systemName: "text.bubble")
                    .foregroundStyle(isEditing ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            }
            Group {
                if isEditing {
                    TextField(placeholder, text: $text, axis: .vertical)
                        .textFieldStyle(.plain)
                        .lineLimit(lineLimit)
                        .focused($isFocused)
                        .onSubmit { isFocused = false }
                        .onExitCommand { isFocused = false }
                        .onAppear { isFocused = true }
                        .onChange(of: isFocused) { _, focused in
                            if !focused { finishEditing() }
                        }
                } else {
                    Text(verbatim: text.isEmpty ? placeholder : text)
                        .foregroundStyle(text.isEmpty ? .tertiary : .primary)
                        .lineLimit(lineLimit.upperBound)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(isEditing ? 0.025 : (isHovered ? 0.06 : 0.04)))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    isEditing ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.08),
                    lineWidth: isEditing ? 1.5 : 1
                )
        }
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture {
            guard !isEditing else { return }
            isEditing = true
        }
        .onHover { isHovered = $0 }
        .animation(Theme.snappy, value: isEditing)
        .animation(Theme.snappy, value: isHovered)
        .accessibilityElement(children: isEditing ? .contain : .ignore)
        .accessibilityLabel(Text(placeholder))
        .accessibilityValue(Text(verbatim: text))
        .accessibilityAddTraits(isEditing ? [] : .isButton)
        .accessibilityAction { isEditing = true }
    }

    private func finishEditing() {
        guard isEditing else { return }
        isEditing = false
        onCommit()
    }
}
