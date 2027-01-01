import SwiftUI

/// Ligne de la relecture dans l'en-tête de la transcription : à vérifier, en cours, échec ou bouton « Relire ».
struct ReviewStatusRow: View {
    let recordingID: UUID
    /// Relecture de la transcription affichée, s'il y en a une.
    let review: Review?
    var onOpenNext: () -> Void

    @Environment(ReviewCoordinator.self) private var reviewer

    var body: some View {
        ReviewStatusContent(
            state: reviewer.state(for: recordingID),
            review: review,
            model: reviewer.selectedModel,
            isReady: reviewer.isReady,
            issue: reviewer.readinessIssue,
            issuePane: Self.settingsPane(for: reviewer.readiness),
            onStart: { withAnimation(Theme.spring) { reviewer.start(recordingID) } },
            // Arrête une relecture en cours ; sur un échec, remet l'état au repos (le message disparaît).
            onCancel: { withAnimation(Theme.spring) { reviewer.cancel(recordingID) } },
            onOpenNext: onOpenNext
        )
    }
}

extension ReviewStatusRow {
    /// Une clé manquante se règle dans Clés API ; Apple Intelligence indisponible, dans Relecture
    /// (qui mène aux Réglages Système).
    static func settingsPane(for readiness: LLMReadiness) -> SettingsView.Pane {
        if case .missingKey = readiness { .apiKeys } else { .review }
    }
}

/// Contenu de la ligne, sans dépendance à l'environnement (captures d'écran de chaque état).
struct ReviewStatusContent: View {
    let state: ReviewRunState
    let review: Review?
    let model: LLMModel
    let isReady: Bool
    /// Ce qui empêche de relire (clé manquante, Apple Intelligence indisponible…), à afficher.
    var issue: String? = nil
    /// Volet des Réglages où régler ce qui manque.
    var issuePane: SettingsView.Pane = .apiKeys
    var onStart: () -> Void
    /// Arrête la relecture en cours, ou masque le message d'échec.
    var onCancel: () -> Void
    var onOpenNext: () -> Void

    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if case .failed(let message) = state {
                failed(message: message)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            switch state {
            case .running(let fraction):
                running(fraction: fraction)
                    .transition(.blurReplace)
            case .failed, .idle:
                // Après un échec, la relecture précédente reste affichée et utilisable.
                if let review {
                    done(review)
                        .transition(.blurReplace)
                } else if state == .idle {
                    notReviewed
                        .transition(.blurReplace)
                }
            }
        }
        .animation(Theme.spring, value: state)
        .animation(Theme.spring, value: review?.pendingCount)
    }

    // MARK: - États

    private func done(_ review: Review) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            doneSummary(review)
            if let unreviewed = review.unreviewedSegmentIDs, !unreviewed.isEmpty {
                partialLine(count: unreviewed.count)
                    .transition(.opacity)
            }
        }
    }

    /// Relecture partielle : une ligne discrète pour relancer.
    private func partialLine(count: Int) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "circle.dashed")
            Text(count == 1
                ? String(localized: "1 tour non relu")
                : String(localized: "\(count) tours non relus"))
            Text(verbatim: "·")
                .foregroundStyle(.tertiary)
            Button("Relancer", action: onStart)
                .buttonStyle(.link)
                .disabled(!isReady)
                .help(isReady
                    ? String(localized: "Relire à nouveau avec \(model.displayName) ; tes décisions sont gardées")
                    : missingKeyText)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    private func doneSummary(_ review: Review) -> some View {
        let pending = review.pendingCount
        return HStack(spacing: 12) {
            if pending > 0 {
                Button(action: onOpenNext) {
                    HStack(spacing: 7) {
                        Circle()
                            .fill(Theme.reviewAmber)
                            .frame(width: 7, height: 7)
                        Text("\(pending) à vérifier")
                            .font(.callout.weight(.semibold))
                            .contentTransition(.numericText(value: Double(pending)))
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(Theme.reviewAmber.opacity(0.22), in: Capsule())
                    .overlay(Capsule().strokeBorder(Theme.reviewAmber.opacity(0.45)))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Ouvrir la suivante (⌘↩)")
                .pointerStyle(.link)
            } else {
                Label("Tout est vérifié", systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                    .symbolRenderingMode(.hierarchical)
            }
            Label {
                Text("Relu par \(review.modelName)")
            } icon: {
                Image(systemName: "sparkles")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .help(appliedHelp(review))
        }
    }

    private func appliedHelp(_ review: Review) -> String {
        let applied = review.appliedCount
        return applied == 0
            ? String(localized: "Aucun changement dans le texte")
            : String(localized: "\(applied) changement(s) dans le texte, surligné(s) en bleu")
    }

    private func running(fraction: Double?) -> some View {
        HStack(spacing: 10) {
            if let fraction {
                ProgressView(value: min(max(fraction, 0), 1))
                    .progressViewStyle(.linear)
                    .frame(width: 110)
                    .tint(Color.accentColor)
            } else {
                ProgressView()
                    .controlSize(.small)
            }
            Text(fractionLabel(fraction))
                .font(.callout)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .contentTransition(.numericText())
            Button("Arrêter", action: onCancel)
                .buttonStyle(.borderless)
                .font(.callout)
        }
    }

    private func fractionLabel(_ fraction: Double?) -> String {
        guard let fraction else { return String(localized: "Relecture…") }
        let percent = Int((min(max(fraction, 0), 1) * 100).rounded())
        return String(localized: "Relecture… \(percent) %")
    }

    private func failed(message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Label {
                Text("La relecture n'a pas abouti : \(message)")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            .font(.callout)
            Spacer(minLength: 8)
            if isReady {
                Button("Réessayer", action: onStart)
            } else {
                // Sans clé, réessayer échouerait encore : on mène à l'endroit où l'ajouter.
                Button("Ouvrir les Réglages") {
                    SettingsView.open(issuePane, with: openSettings)
                }
            }
            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Masquer ce message")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var notReviewed: some View {
        HStack(spacing: 10) {
            Button(action: onStart) {
                Label("Relire", systemImage: "sparkles")
            }
            .disabled(!isReady)
            .help(isReady
                ? String(localized: "Faire relire la transcription par \(model.displayName)")
                : missingKeyText)

            if isReady {
                Text("avec \(model.displayName)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Text(missingKeyText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Ouvrir les Réglages") {
                    SettingsView.open(issuePane, with: openSettings)
                }
                .buttonStyle(.link)
                .font(.callout)
            }
        }
    }

    private var missingKeyText: String {
        issue ?? String(localized: "Pour relire avec \(model.displayName), ajoute ta clé \(model.provider.displayName) dans les Réglages.")
    }
}
