import SwiftUI

/// Détail d'un enregistrement : carte de transcription, progression, erreur ou transcription,
/// avec le lecteur en bas.
struct RecordingDetailView: View {
    let recordingID: UUID

    @Environment(LibraryStore.self) private var store
    @Environment(AppState.self) private var appState
    @Environment(FormattingCoordinator.self) private var formatter
    @Environment(ReviewCoordinator.self) private var reviewer
    @Environment(TranscriptionCoordinator.self) private var coordinator

    @State private var player = PlayerModel()
    @State private var isRetrying = false
    @State private var showsRetranscribeSheet = false
    /// Transcription chargée hors du thread principal (nil tant qu'elle n'existe pas ou charge).
    @State private var transcript: Transcript?
    @State private var isLoadingTranscript = true
    /// Feuille d'export ouverte (⌘E ou bouton de partage).
    @State private var exportModel: ExportSheetModel?
    /// Transcription terminée (peut-être payée) mais jamais mise en place, proposée à la reprise.
    @State private var orphan: LibraryStore.OrphanTranscript?

    var body: some View {
        if let recording = store.recording(recordingID) {
            // Le cache du store a priorité : juste après une transcription, il contient déjà le nouveau texte
            // alors que `transcript` n'est rechargé qu'au cycle suivant (évite un passage par « introuvable »).
            let shown = store.cachedRawTranscript(for: recordingID) ?? transcript
            // La relecture ne vaut que pour la transcription qu'elle a relue.
            let review = shown.flatMap { transcript in
                store.cachedReview(for: recordingID).flatMap { $0.matches(transcript) ? $0 : nil }
            }
            let state = DetailState(
                recording: recording,
                hasTranscript: shown != nil,
                isLoading: isLoadingTranscript,
                isRetrying: isRetrying
            )

            ZStack {
                switch state {
                case .ready:
                    CenteredScroll {
                        VStack(spacing: 18) {
                            orphanBanner
                            TranscribeCard(recording: recording) { isRetrying = false }
                        }
                    }
                    .transition(.blurReplace)
                case .transcribing:
                    TranscribingView(recording: recording)
                        .transition(.blurReplace)
                case .failed:
                    CenteredScroll {
                        VStack(spacing: 24) {
                            orphanBanner
                            FailedView(message: recording.lastError) {
                                withAnimation(Theme.spring) { isRetrying = true }
                            }
                        }
                    }
                    .transition(.blurReplace)
                case .missing:
                    CenteredScroll {
                        VStack(spacing: 24) {
                            orphanBanner
                            FailedView(
                                title: String(localized: "Transcription introuvable"),
                                message: String(localized: "Le fichier de la transcription est absent ou illisible. Tu peux relancer une transcription.")
                            ) {
                                withAnimation(Theme.spring) { isRetrying = true }
                            }
                        }
                    }
                    .transition(.blurReplace)
                case .loading:
                    LoadingPlaceholder()
                        .transition(.opacity)
                case .transcript:
                    if let shown {
                        TranscriptView(
                            recording: recording,
                            transcript: shown,
                            review: review,
                            player: player,
                            failureMessage: recording.lastError,
                            onRetranscribe: { showsRetranscribeSheet = true }
                        )
                        .transition(.blurReplace)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(Theme.spring, value: state)
            // L'inspecteur est posé avant le lecteur : la barre de lecture reste sous toute la largeur.
            // Posé après, l'ouvrir faisait boucler la mise en page de la colonne (exception AppKit,
            // « Update Constraints in Window »), reproduit dans les tests de captures.
            .inspector(isPresented: Bindable(appState).isInspectorPresented) {
                ReviewInspector(
                    recording: recording,
                    transcript: state == .transcript ? shown : nil,
                    review: state == .transcript ? review : nil
                )
                .inspectorColumnWidth(min: 250, ideal: 290, max: 420)
            }
            // Messages passagers (« Ajouté au glossaire · Annuler », « Copié »), au-dessus du lecteur.
            .overlay(alignment: .bottom) { ToastOverlay() }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                PlayerBar(
                    player: player,
                    spans: WaveformSpan.spans(transcript: shown, speakers: recording.speakers),
                    showsFollowButton: shown != nil && state == .transcript
                )
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button(action: openExport) {
                        Label("Exporter", systemImage: "square.and.arrow.up")
                    }
                    .disabled(state != .transcript)
                    .help("Exporter ou copier la transcription (⌘E)")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        withAnimation(Theme.spring) { appState.isInspectorPresented.toggle() }
                    } label: {
                        Label("Inspecteur", systemImage: "sidebar.trailing")
                    }
                    .help(appState.isInspectorPresented
                        ? String(localized: "Masquer l'inspecteur (à vérifier, contexte, glossaire)")
                        : String(localized: "Afficher l'inspecteur (à vérifier, contexte, glossaire)"))
                }
            }
            .navigationTitle(recording.title)
            .task(id: recording.audioFileName) {
                player.load(store.audioURL(for: recording), knownDuration: recording.duration)
            }
            .onChange(of: shown?.createdAt, initial: true) {
                player.setTimeline(shown?.segments ?? [])
            }
            .task(id: shown?.createdAt) {
                // Charge la relecture (mise en cache et observée par le store : chaque décision s'affiche),
                // puis la mise en forme enregistrée, réconciliée avec elle.
                guard shown != nil else { return }
                _ = await store.loadReview(for: recordingID)
                guard !Task.isCancelled else { return }
                await formatter.load(recordingID)
            }
            .onChange(of: appState.exportRequest) {
                if state == .transcript { openExport() }
            }
            .onChange(of: reviewer.lastGlossaryAddition) { _, addition in
                guard let addition else { return }
                withAnimation(Theme.spring) {
                    appState.showToast(Toast.glossaryAddition(addition, reviewer: reviewer))
                }
            }
            .sheet(item: $exportModel) { model in
                ExportSheet(model: model) { toast in
                    withAnimation(Theme.spring) { appState.showToast(toast) }
                }
            }
            .task(id: "\(recordingID)-\(recording.status.rawValue)") {
                // Recharge quand l'enregistrement change ou qu'une nouvelle transcription arrive.
                if recording.status == .transcribing { return }
                if let cached = store.cachedRawTranscript(for: recordingID) {
                    transcript = cached
                    isLoadingTranscript = false
                    return
                }
                isLoadingTranscript = true
                let loaded = await store.loadRawTranscript(for: recordingID)
                guard !Task.isCancelled else { return }
                transcript = loaded
                isLoadingTranscript = false
            }
            .onChange(of: recording.status) { _, status in
                if status == .transcribing {
                    isRetrying = false
                    isLoadingTranscript = true
                    player.pause()
                }
            }
            .task(id: "\(recordingID)-\(recording.status.rawValue)") {
                // Transcription retrouvée (payée, jamais mise en place) : relue à chaque changement d'état.
                guard recording.status != .transcribing else { return }
                let found = await store.loadOrphanTranscript(for: recordingID)
                guard !Task.isCancelled else { return }
                withAnimation(Theme.spring) { orphan = found }
            }
            .sheet(isPresented: $showsRetranscribeSheet) {
                RetranscribeSheet(
                    recording: recording,
                    warning: RetranscribeWarning.text(
                        decisions: review?.items.count { $0.decision != .pending } ?? 0,
                        hasReview: review != nil,
                        hasFormatting: formatter.store.hasFile(for: recordingID)
                    ),
                    orphan: orphan,
                    onResume: resumeOrphan
                )
            }
            .onDisappear { player.pause() }
        }
    }

    @ViewBuilder
    private var orphanBanner: some View {
        if let orphan {
            OrphanTranscriptBanner(orphan: orphan, onResume: resumeOrphan)
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    private func resumeOrphan() {
        withAnimation(Theme.spring) {
            coordinator.resumeOrphan(recordingID)
            orphan = nil
        }
    }

    private func openExport() {
        guard let source = TranscriptExport.source(for: recordingID, store: store, formatter: formatter) else { return }
        exportModel = ExportSheetModel(source: source)
    }
}

private enum DetailState: Hashable {
    case ready, transcribing, failed, loading, missing, transcript

    /// La carte « Transcrire » n'apparaît jamais pour un enregistrement déjà transcrit,
    /// sauf si l'utilisateur la demande (isRetrying) : Retour ne peut pas relancer une transcription par erreur.
    init(recording: Recording, hasTranscript: Bool, isLoading: Bool, isRetrying: Bool) {
        switch recording.status {
        case .transcribing:
            self = .transcribing
        case .ready:
            self = .ready
        case .failed:
            if hasTranscript { self = .transcript }
            else if isLoading { self = .loading }
            else { self = isRetrying ? .ready : .failed }
        case .transcribed:
            if hasTranscript { self = .transcript }
            else if isLoading { self = .loading }
            else { self = isRetrying ? .ready : .missing }
        }
    }
}

/// Indicateur discret pendant le chargement d'une transcription ; n'apparaît qu'après un court délai
/// pour éviter un flash quand le chargement est rapide.
private struct LoadingPlaceholder: View {
    @State private var isVisible = false

    var body: some View {
        ProgressView()
            .controlSize(.small)
            .opacity(isVisible ? 1 : 0)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task {
                try? await Task.sleep(for: .milliseconds(300))
                withAnimation(.easeIn(duration: 0.2)) { isVisible = true }
            }
    }
}

/// Centre son contenu verticalement, avec défilement si la fenêtre est trop petite.
struct CenteredScroll<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                content
                    .padding(24)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

/// La transcription a échoué et il n'y a pas de transcription précédente.
private struct FailedView: View {
    var title: String = String(localized: "Oups, la transcription n'a pas marché")
    var message: String?
    var onRetry: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            MascotView(size: 96, mood: .still)
                .rotationEffect(.degrees(-6))
                .saturation(0.7)
            VStack(spacing: 6) {
                Text(title)
                    .font(.title2.weight(.semibold))
                if let message {
                    Text(message)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                        .frame(maxWidth: 420)
                }
            }
            HStack(spacing: 12) {
                SettingsLink {
                    Text("Ouvrir les Réglages")
                }
                .buttonStyle(.glass)
                Button(action: onRetry) {
                    Label("Réessayer", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        }
    }
}

/// Feuille pour relancer une transcription sur un enregistrement déjà transcrit. Elle dit ce qui sera mis de
/// côté (décisions de relecture, mise en forme) et propose une transcription retrouvée, plus récente.
private struct RetranscribeSheet: View {
    let recording: Recording
    /// Ce qui sera mis de côté (`RetranscribeWarning`), nil s'il n'y a rien.
    var warning: String?
    var orphan: LibraryStore.OrphanTranscript?
    var onResume: () -> Void = {}
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            if let orphan {
                OrphanTranscriptBanner(orphan: orphan) {
                    onResume()
                    dismiss()
                }
                .padding([.horizontal, .top], 24)
            }
            TranscribeCard(
                recording: recording,
                style: .sheet,
                note: String(localized: "La transcription actuelle est gardée dans l'historique, rien n'est perdu.")
            ) {
                dismiss()
            }
            .padding(24)
            if let warning {
                Label {
                    Text(warning)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.reviewAmber)
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 420, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.bottom, 4)
            }
            HStack {
                Spacer()
                Button("Annuler", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 480)
    }
}

/// Ce qu'une retranscription met de côté, à dire avant de la lancer. Rien n'est supprimé : la relecture et la mise
/// en forme sont archivées dans le dossier de l'enregistrement (`review-<date>.json`, `formatted-<date>.json`), et
/// les décisions dont le texte revient à l'identique au même moment sont reprises (`ReviewDecisionCarryOver`).
enum RetranscribeWarning {
    /// Nil s'il n'y a ni relecture ni mise en forme.
    static func text(decisions: Int, hasReview: Bool, hasFormatting: Bool) -> String? {
        let carried = String(localized: "Celles qui portent sur un passage retranscrit à l'identique seront reprises.")
        switch (decisions, hasReview || decisions > 0, hasFormatting) {
        case (1, _, true):
            return String(localized: "Ta décision de relecture et la mise en forme seront mises de côté (gardées dans le dossier). Elle sera reprise si son passage est retranscrit à l'identique.")
        case (1, _, false):
            return String(localized: "Ta décision de relecture sera mise de côté (gardée dans le dossier). Elle sera reprise si son passage est retranscrit à l'identique.")
        case (let count, _, true) where count > 1:
            return String(localized: "Tes \(count) décisions de relecture et la mise en forme seront mises de côté (gardées dans le dossier).") + " " + carried
        case (let count, _, false) where count > 1:
            return String(localized: "Tes \(count) décisions de relecture seront mises de côté (gardées dans le dossier).") + " " + carried
        case (_, true, true):
            return String(localized: "La relecture et la mise en forme seront mises de côté (gardées dans le dossier).")
        case (_, true, false):
            return String(localized: "La relecture sera mise de côté (gardée dans le dossier).")
        case (_, false, true):
            return String(localized: "La mise en forme sera mise de côté (gardée dans le dossier).")
        case (_, false, false):
            return nil
        }
    }
}

/// Une transcription terminée (et peut-être payée) qui n'a pas pu être enregistrée : la reprendre ne repaie rien.
private struct OrphanTranscriptBanner: View {
    let orphan: LibraryStore.OrphanTranscript
    var onResume: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "arrow.uturn.backward.circle.fill")
                .font(.title2)
                .foregroundStyle(.tint)
                .symbolRenderingMode(.hierarchical)
            VStack(alignment: .leading, spacing: 3) {
                Text("Transcription retrouvée")
                    .font(.callout.weight(.semibold))
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button("Reprendre", action: onResume)
                .buttonStyle(.glassProminent)
                .help("Enregistrer cette transcription, sans rien renvoyer au service")
        }
        .padding(14)
        .frame(maxWidth: 460)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Theme.cardFill)
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(.separator.opacity(0.6))
                }
        }
    }

    private var message: String {
        let date = orphan.transcript.createdAt.formatted(date: .abbreviated, time: .shortened)
        return String(localized: "\(orphan.transcript.engineName) l'avait terminée le \(date), mais elle n'avait pas pu être enregistrée. La reprendre ne coûte rien.")
    }
}
