import SwiftUI

/// Inspecteur à droite de la transcription : À vérifier · Contexte · Glossaire.
struct ReviewInspector: View {
    let recording: Recording
    let transcript: Transcript?
    /// Relecture de la transcription affichée, s'il y en a une.
    let review: Review?

    @AppStorage("inspector.attention.expanded") private var showsAttention = true
    @AppStorage("inspector.context.expanded") private var showsContext = true
    @AppStorage("inspector.glossary.expanded") private var showsGlossary = true
    @Environment(GlossaryStore.self) private var glossary

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                InspectorSection(
                    title: String(localized: "À vérifier"),
                    systemImage: "checklist",
                    badge: pendingCount,
                    isExpanded: $showsAttention
                ) {
                    AttentionList(recording: recording, transcript: transcript, review: review)
                }
                InspectorDivider()
                InspectorSection(
                    title: String(localized: "Contexte"),
                    systemImage: "text.bubble",
                    isExpanded: $showsContext
                ) {
                    InspectorContext(recording: recording, review: review)
                }
                InspectorDivider()
                InspectorSection(
                    title: String(localized: "Glossaire"),
                    systemImage: "character.book.closed",
                    badge: glossary.entries.isEmpty ? nil : glossary.entries.count,
                    badgeIsQuiet: true,
                    isExpanded: $showsGlossary
                ) {
                    InspectorGlossary()
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private var pendingCount: Int? {
        guard let review, review.pendingCount > 0 else { return nil }
        return review.pendingCount
    }
}

// MARK: - Sections

/// Section repliable : un titre avec chevron, son contenu en dessous.
private struct InspectorSection<Content: View>: View {
    let title: String
    let systemImage: String
    var badge: Int?
    /// Compteur neutre (gris) plutôt qu'ambre.
    var badgeIsQuiet = false
    @Binding var isExpanded: Bool
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                withAnimation(Theme.spring) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Label(title, systemImage: systemImage)
                        .font(.headline)
                    if let badge {
                        Text("\(badge)")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 1.5)
                            .background(
                                Capsule().fill(badgeIsQuiet ? Color.primary.opacity(0.08) : Theme.reviewAmber.opacity(0.28))
                            )
                            .contentTransition(.numericText(value: Double(badge)))
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isHeader)
            .accessibilityValue(Text(isExpanded ? "Déplié" : "Replié"))

            if isExpanded {
                content
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.vertical, 12)
        .clipped()
    }
}

private struct InspectorDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.07))
            .frame(height: 1)
    }
}

private struct InspectorNote: View {
    let text: String
    var systemImage: String?

    var body: some View {
        Group {
            if let systemImage {
                Label(text, systemImage: systemImage)
            } else {
                Text(text)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - À vérifier

private struct AttentionList: View {
    let recording: Recording
    let transcript: Transcript?
    let review: Review?

    @Environment(AppState.self) private var appState
    @Environment(ReviewCoordinator.self) private var reviewer

    var body: some View {
        if let review, let transcript {
            let items = review.attentionItems(in: transcript)
            if items.isEmpty {
                InspectorNote(text: String(localized: "Rien à vérifier : tout est relu."), systemImage: "checkmark.circle")
            } else {
                let segments = Dictionary(uniqueKeysWithValues: transcript.segments.map { ($0.id, $0) })
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(items) { item in
                        let segment = segments[item.segmentID]
                        AttentionRow(
                            item: item,
                            speakerName: segment.flatMap { recording.speaker($0.speakerID)?.displayName } ?? String(localized: "Speaker"),
                            start: segment.flatMap { $0.words.indices.contains(item.wordRange.lowerBound) ? $0.words[item.wordRange.lowerBound].start : nil },
                            isOpen: appState.openReviewItemID == item.id
                        ) {
                            withAnimation(Theme.spring) { appState.openReviewItem(item, scroll: true) }
                        }
                    }
                }
                .padding(.horizontal, -8)
            }
        } else if reviewer.state(for: recording.id).isRunning {
            InspectorNote(text: String(localized: "Relecture en cours…"))
        } else if transcript == nil {
            InspectorNote(text: String(localized: "La relecture arrive après la transcription."))
        } else {
            InspectorNote(text: String(localized: "Pas encore de relecture."))
        }
    }
}

private struct AttentionRow: View {
    let item: ReviewItem
    let speakerName: String
    let start: TimeInterval?
    let isOpen: Bool
    var onOpen: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onOpen) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                marker
                VStack(alignment: .leading, spacing: 3) {
                    if item.level == .question {
                        Text(item.question ?? String(localized: "Qu'est-ce qui a été dit ici ?"))
                            .font(.callout.weight(.medium))
                            .lineLimit(2)
                        Text("Entendu : « \(item.original) »")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text("\(Text(verbatim: item.original).foregroundStyle(.secondary)) → \(Text(verbatim: item.replacement).fontWeight(.medium))")
                            .font(.callout)
                            .lineLimit(2)
                    }
                    Text(verbatim: start.map { "\(speakerName) · \(TimeFormat.clock($0))" } ?? speakerName)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isOpen ? Color.accentColor.opacity(0.12) : Color.primary.opacity(isHovered ? 0.05 : 0))
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(Theme.snappy, value: isHovered)
        .animation(Theme.snappy, value: isOpen)
        .help("Aller à cette proposition")
    }

    /// Même code que dans le texte : ambre pour une question, bleu (anneau, pas encore appliquée) pour une suggestion.
    @ViewBuilder
    private var marker: some View {
        if item.level == .question {
            Circle()
                .fill(Theme.reviewAmber)
                .frame(width: 8, height: 8)
        } else {
            Circle()
                .strokeBorder(Theme.reviewBlue, lineWidth: 1.6)
                .frame(width: 8, height: 8)
        }
    }
}

// MARK: - Contexte

private struct InspectorContext: View {
    let recording: Recording
    let review: Review?

    @Environment(LibraryStore.self) private var store
    @Environment(ReviewCoordinator.self) private var reviewer
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ContextField(text: $draft, showsIcon: false, lineLimit: 2...12, onCommit: commit)
            Text("Aide la relecture à reconnaître les noms et les sujets. Pour la transcription, ajoute les noms au glossaire.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if contextChanged {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Le contexte a changé depuis la relecture.")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        commit()
                        withAnimation(Theme.spring) { reviewer.start(recording.id) }
                    } label: {
                        Label("Relancer la relecture", systemImage: "arrow.clockwise")
                    }
                    .disabled(!reviewer.isReady || reviewer.state(for: recording.id).isRunning)
                    .help(reviewer.isReady
                        ? String(localized: "Relire avec le nouveau contexte")
                        : reviewer.readinessIssue ?? String(localized: "Le modèle de relecture n'est pas prêt."))
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
            }
        }
        .animation(Theme.spring, value: contextChanged)
        .onAppear { draft = recording.context ?? "" }
        .onChange(of: recording.context) { _, context in
            if ReviewNavigation.normalizedContext(context) != ReviewNavigation.normalizedContext(draft) {
                draft = context ?? ""
            }
        }
        .onDisappear(perform: commit)
    }

    /// Le contexte (même en cours de saisie) n'est plus celui donné au LLM.
    private var contextChanged: Bool {
        guard let review else { return false }
        return ReviewNavigation.normalizedContext(draft) != ReviewNavigation.normalizedContext(review.context)
    }

    private func commit() {
        let value = ReviewNavigation.normalizedContext(draft)
        guard value != ReviewNavigation.normalizedContext(recording.context) else { return }
        store.modify(recording.id) { $0.context = value }
    }
}

// MARK: - Glossaire

private struct InspectorGlossary: View {
    @Environment(GlossaryStore.self) private var glossary
    @Environment(\.openSettings) private var openSettings
    @State private var newTerm = ""
    @State private var isAdding = false
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if glossary.entries.isEmpty {
                InspectorNote(text: String(localized: "Les noms propres que tu valides pendant la relecture s'ajoutent ici tout seuls."))
            } else {
                FlowLayout(spacing: 6, lineSpacing: 6) {
                    ForEach(glossary.entries) { entry in
                        GlossaryChip(entry: entry) {
                            withAnimation(Theme.spring) { glossary.remove(entry.id) }
                        }
                    }
                }
            }

            // Le champ n'apparaît qu'à la demande : présent d'office, macOS pourrait lui donner le focus
            // et Espace ne lancerait plus la lecture.
            if isAdding {
                HStack(spacing: 6) {
                    TextField("Nouveau terme", text: $newTerm)
                        .textFieldStyle(.roundedBorder)
                        .focused($isFieldFocused)
                        .onSubmit(add)
                        .onExitCommand(perform: stopAdding)
                        .onAppear { isFieldFocused = true }
                        .onChange(of: isFieldFocused) { _, focused in
                            if !focused, newTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { stopAdding() }
                        }
                    Button("Ajouter", action: add)
                        .disabled(newTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .controlSize(.small)
                .transition(.opacity)
            }

            HStack(spacing: 16) {
                if !isAdding {
                    Button {
                        withAnimation(Theme.snappy) { isAdding = true }
                    } label: {
                        Label("Ajouter un terme", systemImage: "plus")
                    }
                }
                Button("Tout modifier…") {
                    SettingsView.open(.review, with: openSettings)
                }
                .help("Modifier le glossaire dans les Réglages")
            }
            .buttonStyle(.link)
            .font(.callout)
        }
        .animation(Theme.spring, value: glossary.entries)
    }

    private func add() {
        guard !newTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        withAnimation(Theme.spring) {
            _ = glossary.add(term: newTerm, source: .manual)
        }
        // Le champ reste ouvert pour enchaîner les termes.
        newTerm = ""
    }

    private func stopAdding() {
        newTerm = ""
        withAnimation(Theme.snappy) { isAdding = false }
    }
}

private struct GlossaryChip: View {
    let entry: GlossaryEntry
    var onDelete: () -> Void

    var body: some View {
        Text(verbatim: entry.term)
            .font(.callout)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color.primary.opacity(0.06)))
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.06)))
            .help(help)
            .contextMenu {
                Button("Retirer du glossaire", systemImage: "trash", role: .destructive, action: onDelete)
            }
    }

    private var help: String {
        var lines: [String] = []
        if !entry.misheard.isEmpty {
            lines.append(String(localized: "Entendu : \(entry.misheard.joined(separator: ", "))"))
        }
        if let note = entry.note, !note.isEmpty { lines.append(note) }
        return lines.joined(separator: "\n")
    }
}
