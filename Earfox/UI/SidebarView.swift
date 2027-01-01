import AppKit
import SwiftUI

/// Bibliothèque groupée par date, avec recherche.
struct SidebarView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(AppState.self) private var appState

    @State private var searchText = ""
    @State private var renamingID: UUID?
    @State private var pendingTrash: Recording?
    @State private var trashError: String?
    @Environment(TranscriptionCoordinator.self) private var coordinator
    @Environment(ReviewCoordinator.self) private var reviewer
    @Environment(FormattingCoordinator.self) private var formatter

    var body: some View {
        @Bindable var appState = appState

        List(selection: $appState.selection) {
            ForEach(groups, id: \.group) { section in
                Section(section.group.title) {
                    ForEach(section.items) { recording in
                        RecordingRow(
                            recording: recording,
                            isRenaming: renamingID == recording.id,
                            onCommitRename: { title in
                                store.rename(recording.id, to: title)
                                renamingID = nil
                            },
                            onCancelRename: { renamingID = nil }
                        )
                        .tag(recording.id)
                        .contextMenu { contextMenu(for: recording) }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .top, spacing: 0) {
            SidebarRecordButton()
                .padding(.horizontal, 10)
                .padding(.top, 4)
                .padding(.bottom, 8)
        }
        .animation(Theme.spring, value: store.recordings.map(\.id))
        .searchable(text: $searchText, placement: .sidebar, prompt: "Rechercher")
        .overlay {
            if groups.isEmpty, !searchText.isEmpty {
                ContentUnavailableView.search(text: searchText)
            }
        }
        .onDeleteCommand {
            if let id = appState.selection { pendingTrash = store.recording(id) }
        }
        .confirmationDialog(
            "Mettre « \(pendingTrash?.title ?? "") » à la Corbeille ?",
            isPresented: Binding(get: { pendingTrash != nil }, set: { if !$0 { pendingTrash = nil } }),
            titleVisibility: .visible,
            presenting: pendingTrash
        ) { recording in
            Button("Mettre à la Corbeille", role: .destructive) { trash(recording) }
            Button("Annuler", role: .cancel) {}
        } message: { recording in
            let isReviewing = reviewer.state(for: recording.id).isRunning
            let isFormatting = formatter.state(for: recording.id).isRunning
            if coordinator.isRunning(recording.id) {
                Text("La transcription en cours sera annulée. L'audio ira dans la Corbeille du Mac.")
            } else if isReviewing, isFormatting {
                Text("La relecture et la mise en forme en cours seront annulées. L'audio et la transcription iront dans la Corbeille du Mac.")
            } else if isReviewing {
                Text("La relecture en cours sera annulée. L'audio et la transcription iront dans la Corbeille du Mac.")
            } else if isFormatting {
                Text("La mise en forme en cours sera annulée. L'audio et la transcription iront dans la Corbeille du Mac.")
            } else {
                Text("L'audio et la transcription iront dans la Corbeille du Mac. Tu pourras les récupérer.")
            }
        }
        .alert(
            "Impossible de mettre à la Corbeille",
            isPresented: Binding(get: { trashError != nil }, set: { if !$0 { trashError = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(trashError ?? "")
        }
    }

    @ViewBuilder
    private func contextMenu(for recording: Recording) -> some View {
        Button("Renommer", systemImage: "pencil") {
            appState.selection = recording.id
            renamingID = recording.id
        }
        Button("Afficher dans le Finder", systemImage: "folder") {
            NSWorkspace.shared.activateFileViewerSelecting([store.audioURL(for: recording)])
        }
        Divider()
        Button("Mettre à la Corbeille", systemImage: "trash", role: .destructive) {
            pendingTrash = recording
        }
    }

    private func trash(_ recording: Recording) {
        let wasSelected = appState.selection == recording.id
        let index = store.recordings.firstIndex { $0.id == recording.id }
        if coordinator.isRunning(recording.id) { coordinator.cancel(recording.id) }
        // Une relecture ou une mise en forme en cours écrirait encore dans le dossier parti à la Corbeille, et le
        // LLM serait payé pour rien.
        reviewer.cancel(recording.id)
        formatter.cancel(recording.id)
        withAnimation(Theme.spring) {
            do {
                try store.moveToTrash(recording.id)
            } catch {
                trashError = error.localizedDescription
                return
            }
            formatter.recordingRemoved(recording.id)
            guard wasSelected else { return }
            let remaining = store.recordings
            if let index, !remaining.isEmpty {
                appState.selection = remaining[min(index, remaining.count - 1)].id
            } else {
                appState.selection = nil
            }
        }
    }

    // MARK: - Regroupement

    private var groups: [(group: DateGroup, items: [Recording])] {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        let filtered = query.isEmpty
            ? store.recordings
            : store.recordings.filter { $0.title.localizedStandardContains(query) }
        let byGroup = Dictionary(grouping: filtered) { DateGroup(for: $0.createdAt) }
        return DateGroup.allCases.compactMap { group in
            guard let items = byGroup[group], !items.isEmpty else { return nil }
            return (group, items)
        }
    }
}

private enum DateGroup: Int, CaseIterable, Hashable {
    case today, yesterday, lastWeek, older

    init(for date: Date, calendar: Calendar = .current) {
        if calendar.isDateInToday(date) {
            self = .today
        } else if calendar.isDateInYesterday(date) {
            self = .yesterday
        } else if let weekAgo = calendar.date(byAdding: .day, value: -7, to: .now), date >= weekAgo {
            self = .lastWeek
        } else {
            self = .older
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .today: "Aujourd'hui"
        case .yesterday: "Hier"
        case .lastWeek: "7 derniers jours"
        case .older: "Plus ancien"
        }
    }
}

/// Une ligne de la bibliothèque.
private struct RecordingRow: View {
    let recording: Recording
    let isRenaming: Bool
    var onCommitRename: (String) -> Void
    var onCancelRename: () -> Void

    @State private var draft = ""
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                if isRenaming {
                    TextField("Titre", text: $draft)
                        .textFieldStyle(.plain)
                        .focused($isFieldFocused)
                        .onSubmit { onCommitRename(draft) }
                        .onExitCommand(perform: onCancelRename)
                        .onAppear {
                            draft = recording.title
                            isFieldFocused = true
                        }
                        .onChange(of: isFieldFocused) { _, focused in
                            if !focused { onCommitRename(draft) }
                        }
                } else {
                    Text(recording.title)
                        .lineLimit(1)
                }
                HStack(spacing: 4) {
                    Image(systemName: originSymbol)
                        .imageScale(.small)
                        .foregroundStyle(.tertiary)
                        .help(originHelp)
                    Text(subtitle)
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
                .lineLimit(1)
            }
            Spacer(minLength: 4)
            statusIcon
        }
        .padding(.vertical, 3)
        .animation(Theme.snappy, value: recording.status)
    }

    /// D'où vient l'audio, en une petite icône discrète.
    private var originSymbol: String {
        switch recording.resolvedOrigin {
        case .call: "phone.fill"
        case .inPerson: "person.2.fill"
        case .imported: "arrow.down.circle"
        }
    }

    private var originHelp: String {
        switch recording.resolvedOrigin {
        case .call: String(localized: "Appel enregistré")
        case .inPerson: String(localized: "Réunion enregistrée")
        case .imported: String(localized: "Fichier importé")
        }
    }

    private var subtitle: String {
        let date = Calendar.current.isDateInToday(recording.createdAt)
            ? recording.createdAt.formatted(date: .omitted, time: .shortened)
            : recording.createdAt.formatted(.dateTime.day().month(.abbreviated).hour().minute())
        guard let duration = recording.duration else { return date }
        return "\(date) · \(TimeFormat.duration(duration))"
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch recording.status {
        case .transcribing:
            Image(systemName: "waveform")
                .symbolEffect(.variableColor.iterative.dimInactiveLayers, options: .repeating)
                .foregroundStyle(Color.accentColor)
                .help("Transcription en cours")
                .transition(.scale.combined(with: .opacity))
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .help(recording.lastError ?? String(localized: "La transcription a échoué"))
                .transition(.scale.combined(with: .opacity))
        case .ready:
            Circle()
                .fill(Color.accentColor)
                .frame(width: 7, height: 7)
                .help("Pas encore transcrit")
                .transition(.scale.combined(with: .opacity))
        case .transcribed:
            EmptyView()
        }
    }
}
