import SwiftUI

/// Ce que la ligne de la mise en forme montre en vue Propre, calculé sans interface (testé à part).
struct FormattingStatus: Equatable {
    enum Phase: Equatable {
        /// Pas encore de mise en forme : aperçu des règles fixes. `canPunctuate` : le modèle peut répondre.
        case preview(canPunctuate: Bool)
        case running(fraction: Double?)
        /// Mise en forme enregistrée. `modelName` : modèle qui a ponctué (nil : règles fixes seules).
        case formatted(modelName: String?, removedWords: Int)
    }

    /// Pourquoi « Mettre à jour » est proposé.
    enum UpdateReason: Equatable {
        /// Des tours relus ont changé depuis la mise en forme.
        case outdatedTurns(Int)
        /// Les réglages (tics de langage) ont changé.
        case optionsChanged
    }

    var phase: Phase
    /// Échec sans résultat (écriture impossible…), affiché sans bloquer ; la mise en forme précédente reste.
    var failure: String?
    /// Ponctuation absente sur tout ou partie du texte (clé, réseau…) : le texte reste propre par les règles fixes.
    var llmIssue: String?
    /// Ce qui empêche de ponctuer maintenant (clé manquante, Apple Intelligence indisponible).
    var readinessIssue: String?
    var update: UpdateReason?
    /// Le modèle peut répondre : « Mettre à jour » est proposé. Sinon le bandeau dit ce qui manque.
    var canUpdate: Bool

    /// `saveError` : l'écriture de la dernière mise en forme a échoué (montré comme un échec, hors mise en forme
    /// en cours).
    init(
        state: FormattingRunState,
        formatted: FormattedTranscript?,
        optionsChanged: Bool,
        readiness: LLMReadiness,
        saveError: String? = nil
    ) {
        switch state {
        case .running(let fraction):
            phase = .running(fraction: fraction)
        case .idle, .failed:
            if let formatted {
                phase = .formatted(modelName: formatted.modelName, removedWords: formatted.removedWordCount)
            } else {
                phase = .preview(canPunctuate: readiness.isReady)
            }
        }
        if case .failed(let message) = state {
            failure = message
        } else if !state.isRunning {
            failure = saveError
        }
        canUpdate = readiness.isReady
        if case .formatted = phase, let formatted {
            llmIssue = formatted.llmIssue
            if optionsChanged {
                update = .optionsChanged
            } else if formatted.outdatedTurnCount > 0 {
                update = .outdatedTurns(formatted.outdatedTurnCount)
            }
        }
        readinessIssue = readiness.message
    }

    /// Le bouton « Ponctuer avec… » de l'aperçu est actif.
    var canStart: Bool {
        if case .preview(let canPunctuate) = phase { canPunctuate } else { false }
    }

    /// Le bandeau « Mettre à jour » est affiché (avec le bouton si `canUpdate`, sinon ce qui manque au modèle).
    var showsUpdate: Bool { update != nil }
}

/// Ligne de la mise en forme dans l'en-tête, en vue Propre.
struct FormattingStatusRow: View {
    let recordingID: UUID

    @Environment(FormattingCoordinator.self) private var formatter
    /// Suivi pour proposer « Mettre à jour » dès que le réglage change.
    @AppStorage(FormattingSettings.removeLexicalTicsKey) private var removeLexicalTics = false

    var body: some View {
        let _ = removeLexicalTics
        let readiness = formatter.llmReadiness
        FormattingStatusContent(
            status: FormattingStatus(
                state: formatter.state(for: recordingID),
                formatted: formatter.formatted(for: recordingID),
                optionsChanged: formatter.optionsChanged(for: recordingID),
                readiness: readiness,
                saveError: formatter.saveError(for: recordingID)
            ),
            model: formatter.selectedModel,
            issuePane: ReviewStatusRow.settingsPane(for: readiness),
            onStart: { withAnimation(Theme.spring) { formatter.start(recordingID) } },
            onUpdate: { withAnimation(Theme.spring) { formatter.update(recordingID) } },
            onRetry: { withAnimation(Theme.spring) { formatter.retry(recordingID) } },
            onCancel: { withAnimation(Theme.spring) { formatter.cancel(recordingID) } },
            onDismissFailure: { withAnimation(Theme.spring) { formatter.dismissFailure(recordingID) } }
        )
    }
}

/// Contenu de la ligne, sans dépendance à l'environnement (captures d'écran de chaque état).
struct FormattingStatusContent: View {
    let status: FormattingStatus
    let model: LLMModel
    var issuePane: SettingsView.Pane = .apiKeys
    var onStart: () -> Void
    var onUpdate: () -> Void
    /// « Réessayer » après un échec : la même opération que celle qui a échoué.
    var onRetry: () -> Void = {}
    /// Arrête la mise en forme en cours.
    var onCancel: () -> Void
    /// Masque le message d'échec.
    var onDismissFailure: () -> Void = {}

    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let failure = status.failure {
                failed(failure)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            switch status.phase {
            case .preview(let canPunctuate):
                preview(canPunctuate: canPunctuate)
                    .transition(.blurReplace)
            case .running(let fraction):
                running(fraction: fraction)
                    .transition(.blurReplace)
            case .formatted(let modelName, let removedWords):
                formatted(modelName: modelName, removedWords: removedWords)
                    .transition(.blurReplace)
            }
            if let update = status.update {
                UpdateBanner(
                    reason: update,
                    readinessIssue: status.canUpdate ? nil : status.readinessIssue ?? String(localized: "Le modèle n'est pas prêt."),
                    onUpdate: onUpdate,
                    onOpenSettings: { SettingsView.open(issuePane, with: openSettings) }
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(Theme.spring, value: status)
    }

    // MARK: - États

    private func preview(canPunctuate: Bool) -> some View {
        HStack(spacing: 10) {
            Label("Aperçu sans ponctuation", systemImage: "text.alignleft")
                .font(.callout)
                .foregroundStyle(.secondary)
                .help("Les « euh » sont déjà retirés. Le modèle ajoute la ponctuation et les paragraphes.")
            Button(action: onStart) {
                Label(String(localized: "Ponctuer avec \(model.displayName)"), systemImage: "sparkles")
                    .foregroundStyle(canPunctuate ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
            }
            .buttonStyle(.borderless)
            .font(.callout.weight(.medium))
            .disabled(!canPunctuate)
            .help(String(localized: "\(model.displayName) ajoute la ponctuation et les paragraphes, sans changer un mot."))
            if !canPunctuate, let issue = status.readinessIssue {
                Text(issue)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Ouvrir les Réglages") { SettingsView.open(issuePane, with: openSettings) }
                    .buttonStyle(.link)
                    .font(.callout)
            }
        }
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
            Text(Self.fractionLabel(fraction))
                .font(.callout)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .contentTransition(.numericText())
            Button("Arrêter", action: onCancel)
                .buttonStyle(.borderless)
                .font(.callout)
        }
    }

    static func fractionLabel(_ fraction: Double?) -> String {
        guard let fraction else { return String(localized: "Mise en forme…") }
        let percent = Int((min(max(fraction, 0), 1) * 100).rounded())
        return String(localized: "Mise en forme… \(percent) %")
    }

    private func formatted(modelName: String?, removedWords: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Label {
                    Text(modelName.map { String(localized: "Ponctué par \($0)") } ?? String(localized: "Sans ponctuation"))
                } icon: {
                    Image(systemName: modelName == nil ? "text.alignleft" : "sparkles")
                }
                if removedWords > 0 {
                    Label {
                        Text(removedWords == 1
                            ? String(localized: "1 mot retiré")
                            : String(localized: "\(removedWords) mots retirés"))
                    } icon: {
                        Image(systemName: "option")
                    }
                    .help("Maintiens ⌥ pour les voir en gris")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)

            if let issue = status.llmIssue {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label {
                        Text(issue)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                    // Avec le bandeau « Mettre à jour », c'est lui qui propose la suite.
                    if status.update == nil {
                        if status.canUpdate {
                            Button("Réessayer", action: onUpdate)
                                .buttonStyle(.link)
                        } else {
                            Button("Ouvrir les Réglages") { SettingsView.open(issuePane, with: openSettings) }
                                .buttonStyle(.link)
                        }
                    }
                }
                .font(.callout)
            }
        }
    }

    private func failed(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Label {
                Text("La mise en forme n'a pas abouti : \(message)")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            .font(.callout)
            Spacer(minLength: 8)
            Button("Réessayer", action: onRetry)
            Button(action: onDismissFailure) {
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
}

/// Bandeau discret : la mise en forme ne suit plus la relecture ou les réglages. Si le modèle n'est pas prêt
/// (`readinessIssue`), il dit ce qui manque au lieu de proposer « Mettre à jour » (qui ne ferait que les règles
/// fixes).
private struct UpdateBanner: View {
    let reason: FormattingStatus.UpdateReason
    var readinessIssue: String?
    var onUpdate: () -> Void
    var onOpenSettings: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(message)
                    .fixedSize(horizontal: false, vertical: true)
                if let readinessIssue {
                    Text(readinessIssue)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if readinessIssue == nil {
                Button("Mettre à jour", action: onUpdate)
                    .controlSize(.small)
            } else {
                Button("Ouvrir les Réglages", action: onOpenSettings)
                    .buttonStyle(.link)
            }
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.accentColor.opacity(0.18)))
    }

    private var message: String {
        switch reason {
        case .optionsChanged:
            String(localized: "Les réglages de mise en forme ont changé.")
        case .outdatedTurns(1):
            String(localized: "Un passage a changé depuis la mise en forme.")
        case .outdatedTurns(let count):
            String(localized: "\(count) passages ont changé depuis la mise en forme.")
        }
    }
}
