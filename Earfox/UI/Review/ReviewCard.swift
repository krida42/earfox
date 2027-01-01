import SwiftUI

/// Petite carte d'une proposition, ouverte sous son paragraphe : avant / après, la raison et les actions.
/// Toute décision passe par `ReviewCoordinator.decide` et peut être annulée depuis la même carte.
struct ReviewCard: View {
    let item: ReviewItem
    let recordingID: UUID
    /// Mots du tour de parole, pour réécouter le passage.
    let words: [TranscriptWord]
    let speakerName: String
    let player: PlayerModel
    /// D'autres propositions restent à vérifier.
    let hasNext: Bool
    var onNext: () -> Void
    var onClose: () -> Void

    @Environment(ReviewCoordinator.self) private var reviewer
    @State private var isWriting = false
    @State private var draft = ""
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            switch item.level {
            case .question: questionContent
            case .correction, .suggestion: changeContent
            }

            if isWriting {
                writeField
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            footer
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: 480, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Theme.cardFill)
                .shadow(color: .black.opacity(0.08), radius: 14, y: 6)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08))
        }
        .animation(Theme.spring, value: item.decision)
        .animation(Theme.spring, value: isWriting)
        .onChange(of: item.id) {
            isWriting = false
            draft = ""
        }
    }

    // MARK: - En-tête

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            Circle()
                .fill(levelColor)
                .frame(width: 8, height: 8)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .contentTransition(.interpolate)
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 8)
            if item.level != .question {
                PassageButton(item: item, words: words, player: player, isCompact: true)
            }
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(Color.primary.opacity(0.06)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .help("Fermer (Échap)")
        }
    }

    /// Couleur du repère : celle de la marque dans le texte.
    private var levelColor: Color {
        switch ReviewMark(item) {
        case .applied: Theme.reviewBlue
        case .suggested: Theme.reviewBlue.opacity(0.45)
        case .question: Theme.reviewAmber
        case .dismissed: Color.secondary.opacity(0.5)
        }
    }

    private var title: String {
        switch (item.level, item.decision) {
        case (.correction, .pending): String(localized: "Corrigé automatiquement")
        case (.correction, .accepted): String(localized: "Correction gardée")
        case (.correction, .rejected): String(localized: "Original gardé")
        case (.suggestion, .pending): String(localized: "Suggestion")
        case (.suggestion, .accepted): String(localized: "Suggestion acceptée")
        case (.suggestion, .rejected): String(localized: "Suggestion ignorée")
        case (.question, .pending): String(localized: "Besoin de toi")
        case (.question, .accepted): String(localized: "Réponse choisie")
        case (.question, .rejected): String(localized: "Laissé tel quel")
        case (_, .edited): String(localized: "Modifié par toi")
        }
    }

    private var subtitle: String {
        guard let start = words.indices.contains(item.wordRange.lowerBound) ? words[item.wordRange.lowerBound].start : nil
        else { return "· \(speakerName)" }
        return "· \(speakerName) · \(TimeFormat.clock(start))"
    }

    // MARK: - Correction et suggestion

    private var changeContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    Text("Avant")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(verbatim: item.original)
                        .strikethrough(item.isInEffect, color: .secondary)
                        .foregroundStyle(item.isInEffect ? .secondary : .primary)
                }
                GridRow {
                    Text(item.decision == .edited ? "Toi" : "Après")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(verbatim: proposedText.isEmpty ? "—" : proposedText)
                        .fontWeight(.medium)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(Theme.reviewBlue.opacity(item.isInEffect ? 0.15 : 0))
                        )
                        .padding(.horizontal, -4)
                }
            }
            .font(Theme.transcriptFont)
            .textSelection(.enabled)

            reason
            glossaryNote
        }
    }

    /// Ce qui entrera dans le glossaire si la proposition est retenue.
    @ViewBuilder
    private var glossaryNote: some View {
        if item.decision == .pending, item.level != .correction, let term = item.glossaryTerm, !term.isEmpty {
            Label {
                Text("Accepter ajoute « \(term) » au glossaire.")
            } icon: {
                Image(systemName: "character.book.closed")
            }
            .font(.caption)
            .foregroundStyle(.tertiary)
        }
    }

    /// Texte proposé (ou saisi) affiché dans « Après ».
    private var proposedText: String {
        item.decision == .edited ? (item.userText ?? "") : item.replacement
    }

    @ViewBuilder
    private var reason: some View {
        if !item.reason.isEmpty {
            Text(item.reason)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Question

    private var questionContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(item.question ?? String(localized: "Qu'est-ce qui a été dit ici ?"))
                    .font(.title3.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                reason
            }

            HStack(spacing: 10) {
                PassageButton(item: item, words: words, player: player, isCompact: false)
                Text("Entendu : « \(item.original) »")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            if item.decision == .pending {
                FlowLayout(spacing: 8, lineSpacing: 8) {
                    ForEach(choices, id: \.self) { choice in
                        ChoiceButton(title: choice) { choose(choice) }
                    }
                    ChoiceButton(title: String(localized: "Autre…"), isSecondary: true) { startWriting(prefill: "") }
                }
            } else if item.isInEffect {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("Retenu")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(verbatim: item.displayText)
                        .fontWeight(.medium)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Theme.reviewBlue.opacity(0.15)))
                }
                .font(Theme.transcriptFont)
            }
        }
    }

    /// Possibilités du LLM, sans doublon ni texte vide.
    private var choices: [String] {
        var seen = Set<String>()
        return ([item.replacement] + item.alternatives)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    // MARK: - Saisie libre

    private var writeField: some View {
        HStack(spacing: 8) {
            TextField(item.level == .question ? "Ce qui a été dit" : "Ton texte", text: $draft)
                .textFieldStyle(.roundedBorder)
                .focused($isFieldFocused)
                .onSubmit(submitDraft)
            Button("Valider", action: submitDraft)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Annuler") { isWriting = false }
                .buttonStyle(.borderless)
        }
        .controlSize(.small)
    }

    private func startWriting(prefill: String) {
        draft = prefill
        isWriting = true
        Task { isFieldFocused = true }
    }

    private func submitDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        isWriting = false
        choose(text)
    }

    // MARK: - Actions

    private var footer: some View {
        HStack(spacing: 8) {
            actions
            Spacer(minLength: 8)
            if hasNext {
                Button(action: onNext) {
                    HStack(spacing: 4) {
                        Text("Suivante")
                        Image(systemName: "arrow.down")
                            .font(.caption.weight(.semibold))
                    }
                }
                .buttonStyle(.borderless)
                .help("Proposition suivante à vérifier (⌘↩)")
            }
        }
        .controlSize(.regular)
    }

    @ViewBuilder
    private var actions: some View {
        switch (item.level, item.decision) {
        case (.correction, .pending), (.correction, .accepted):
            Button("Revenir à l'original") { decide(.rejected) }
            editButton
        case (.correction, .rejected):
            Button("Rétablir la correction") { decide(.pending) }
        case (.suggestion, .pending):
            Button("Accepter") { decide(.accepted) }
                .buttonStyle(.borderedProminent)
            Button("Ignorer") { decide(.rejected) }
            editButton
        case (.question, .pending):
            Button("Laisser tel quel") { decide(.rejected) }
        case (_, .edited):
            Button("Annuler ma modification") { decide(.pending) }
        case (.question, _):
            Button("Changer ma réponse") { decide(.pending) }
        case (.suggestion, _):
            Button("Annuler") { decide(.pending) }
        }
    }

    private var editButton: some View {
        Button("Modifier…") {
            startWriting(prefill: item.displayText)
        }
        .buttonStyle(.borderless)
        .disabled(isWriting)
    }

    /// Un choix ou un texte saisi : la proposition elle-même, l'original, ou un texte à soi.
    private func choose(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !item.replacement.isEmpty, trimmed == item.replacement.trimmingCharacters(in: .whitespacesAndNewlines) {
            decide(.accepted)
        } else if trimmed == item.original.trimmingCharacters(in: .whitespacesAndNewlines) {
            decide(.rejected)
        } else {
            decide(.edited, text: trimmed)
        }
    }

    private func decide(_ decision: ReviewItem.Decision, text: String? = nil) {
        withAnimation(Theme.spring) {
            if decision == .pending {
                reviewer.undoDecision(item.id, in: recordingID)
            } else {
                reviewer.decide(item.id, in: recordingID, decision: decision, text: text)
            }
        }
    }
}

/// Bouton d'une possibilité, en capsule.
private struct ChoiceButton: View {
    let title: String
    var isSecondary = false
    var action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(isSecondary ? .callout : Theme.transcriptFont.weight(.medium))
                .foregroundStyle(isSecondary ? .secondary : .primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    Capsule().fill(isSecondary
                        ? Color.primary.opacity(isHovered ? 0.08 : 0.04)
                        : Theme.reviewAmber.opacity(isHovered ? 0.38 : 0.24))
                )
                .overlay {
                    if isSecondary {
                        Capsule().strokeBorder(
                            Color.primary.opacity(0.14),
                            style: StrokeStyle(lineWidth: 1, dash: [3, 2.5])
                        )
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(Theme.snappy, value: isHovered)
    }
}

/// ▶︎ Réécoute le passage d'une proposition (0,5 s avant à 0,5 s après), puis s'arrête tout seul.
struct PassageButton: View {
    let item: ReviewItem
    let words: [TranscriptWord]
    let player: PlayerModel
    /// Icône seule (en-tête de carte) ou bouton avec libellé.
    var isCompact: Bool

    @State private var watcher: Task<Void, Never>?
    @State private var isPlayingPassage = false
    /// Distingue les écoutes successives : seule la dernière remet le bouton au repos.
    @State private var playSerial = 0

    var body: some View {
        Group {
            if isCompact {
                button.buttonStyle(.plain)
            } else {
                button.buttonStyle(.bordered)
            }
        }
        .disabled(passage == nil || !player.canPlay)
        .help(isPlayingPassage ? "Arrêter" : "Réécouter le passage")
        .onDisappear { stop() }
        .onChange(of: item.id) { stop() }
    }

    private var passage: ClosedRange<TimeInterval>? {
        ReviewNavigation.passage(of: item, in: words)
    }

    private var button: some View {
        Button {
            if isPlayingPassage { stop() } else if let passage { play(passage) }
        } label: {
            if isCompact {
                Image(systemName: isPlayingPassage ? "stop.fill" : "play.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(Color.primary.opacity(0.06)))
                    .contentShape(Circle())
            } else {
                Label(
                    isPlayingPassage ? String(localized: "Arrêter") : String(localized: "Réécouter"),
                    systemImage: isPlayingPassage ? "stop.fill" : "play.fill"
                )
                .contentTransition(.symbolEffect(.replace))
            }
        }
    }

    private func play(_ passage: ClosedRange<TimeInterval>) {
        watcher?.cancel()
        player.seek(to: passage.lowerBound, andPlay: true)
        let seekSerial = player.seekCount
        playSerial += 1
        let serial = playSerial
        isPlayingPassage = true
        watcher = Task {
            defer { if playSerial == serial { isPlayingPassage = false } }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(30))
                // Arrêt manuel ou déplacement ailleurs : on laisse la main.
                guard player.isPlaying, player.seekCount == seekSerial else { return }
                if player.currentTime >= passage.upperBound {
                    player.pause()
                    return
                }
            }
        }
    }

    private func stop() {
        guard let watcher else { return }
        watcher.cancel()
        self.watcher = nil
        if isPlayingPassage, player.isPlaying { player.pause() }
        playSerial += 1
        isPlayingPassage = false
    }
}
