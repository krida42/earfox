import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Fenêtre principale : bibliothèque à gauche, enregistrement sélectionné à droite.
struct ContentView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(AppState.self) private var appState
    @Environment(ReviewCoordinator.self) private var reviewer
    @Environment(RecordingController.self) private var recorder
    @Environment(\.controlActiveState) private var activeState

    @State private var columnVisibility = NavigationSplitViewVisibility.all
    @State private var isDropTargeted = false
    @State private var isImporterPresented = false
    @State private var isImporting = false
    @State private var importsInFlight = 0
    @State private var importChain: Task<Void, Never>?
    @State private var importAlert: ImportAlert?
    /// Récupérations en échec dont le bandeau a été masqué pendant cette session.
    @State private var hiddenFailedRecoveries: Set<URL> = []

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 360)
        } detail: {
            detail
                .animation(Theme.spring, value: recorder.isActive)
                // Un échec s'affiche en bandeau flottant : la zone principale reste utilisable.
                .overlay(alignment: .top) {
                    VStack(spacing: 0) {
                        if let failure = recorder.failure {
                            RecordingFailureBanner(
                                failure: failure,
                                isRetrying: recorder.isRetrying,
                                onRetry: { Task { await recorder.retryFailure() } },
                                onDismiss: { withAnimation(Theme.spring) { recorder.dismissFailure() } }
                            )
                            .transition(.move(edge: .top).combined(with: .opacity))
                        }
                        let unrecovered = store.failedRecoveries.filter { !hiddenFailedRecoveries.contains($0) }
                        if !unrecovered.isEmpty {
                            FailedRecoveriesBanner(folders: unrecovered) {
                                withAnimation(Theme.spring) { hiddenFailedRecoveries.formUnion(unrecovered) }
                            }
                            .transition(.move(edge: .top).combined(with: .opacity))
                        }
                    }
                }
                .animation(Theme.spring, value: recorder.failure)
                .animation(Theme.spring, value: store.failedRecoveries)
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    isImporterPresented = true
                } label: {
                    if isImporting {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Importer", systemImage: "plus")
                    }
                }
                .help("Importer un fichier audio ou vidéo (⌘O)")

            }
        }
        .fileImporter(
            isPresented: $isImporterPresented,
            allowedContentTypes: LibraryStore.importableTypes,
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result { importFiles(urls) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            return importFiles(urls)
        } isTargeted: { targeted in
            withAnimation(Theme.spring) { isDropTargeted = targeted }
        }
        .overlay {
            if isDropTargeted {
                DropOverlay()
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
        }
        .alert(
            importAlert?.title ?? "",
            isPresented: Binding(get: { importAlert != nil }, set: { if !$0 { importAlert = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importAlert?.message ?? "")
        }
        .alert(
            "Modification non enregistrée",
            isPresented: Binding(
                get: { store.lastSaveError != nil && importAlert == nil },
                set: { if !$0 { store.dismissSaveError() } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.lastSaveError ?? "")
        }
        .alert(
            "Relecture non enregistrée",
            isPresented: Binding(
                get: { reviewer.lastSaveError != nil && store.lastSaveError == nil && importAlert == nil },
                set: { if !$0 { reviewer.dismissSaveError() } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(reviewer.lastSaveError ?? "")
        }
        .alert(
            recorder.silenceWarning?.title ?? "",
            isPresented: Binding(
                get: { recorder.silenceWarning != nil && importAlert == nil && store.lastSaveError == nil },
                set: { if !$0 { recorder.dismissSilenceWarning() } }
            ),
            presenting: recorder.silenceWarning
        ) { warning in
            if let url = warning.settingsURL {
                Button("Ouvrir les Réglages Système") { NSWorkspace.shared.open(url) }
            }
            Button("OK", role: .cancel) {}
        } message: { warning in
            Text(verbatim: warning.message)
        }
        .background(WindowReader { window in
            if let window { appState.mainWindow = window }
        })
        .providesMainWindowOpener(recorder: recorder, appState: appState)
        .onAppear {
            columnVisibility = store.recordings.isEmpty ? .detailOnly : .all
            // Pendant un enregistrement, la vue d'enregistrement garde la zone principale.
            if appState.selection == nil, !recorder.isActive { appState.selection = store.recordings.first?.id }
            appState.mainWindowCount += 1
            if appState.hasPendingImport {
                appState.hasPendingImport = false
                isImporterPresented = true
            }
        }
        .onDisappear { appState.mainWindowCount -= 1 }
        .onChange(of: appState.importRequest) {
            // ⌘O : seule la fenêtre au premier plan (ou l'unique fenêtre) ouvre le sélecteur.
            if activeState == .key || appState.mainWindowCount == 1 { isImporterPresented = true }
        }
        .onChange(of: store.recordings.isEmpty) { _, isEmpty in
            withAnimation(Theme.spring) { columnVisibility = isEmpty ? .detailOnly : .all }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if recorder.isActive, appState.selection == nil {
            RecordingView()
                .transition(.blurReplace)
        } else if store.recordings.isEmpty {
            EmptyLibraryView { isImporterPresented = true }
        } else if let id = appState.selection, store.recording(id) != nil {
            RecordingDetailView(recordingID: id)
                .id(id)
        } else {
            NoSelectionView()
        }
    }

    @discardableResult
    private func importFiles(_ urls: [URL]) -> Bool {
        let accepted = urls.filter(Self.isImportable)
        let rejected = urls.count - accepted.count
        if accepted.isEmpty {
            importAlert = ImportAlert(
                title: String(localized: "Import impossible"),
                message: urls.count > 1
                    ? String(localized: "Aucun de ces éléments n'est un fichier audio ou vidéo.")
                    : String(localized: "Cet élément n'est ni un fichier audio ni une vidéo.")
            )
            return false
        }
        // Les imports sont mis en file : un seul lot à la fois, dans l'ordre.
        importsInFlight += 1
        isImporting = true
        let previous = importChain
        importChain = Task {
            await previous?.value
            defer {
                importsInFlight -= 1
                isImporting = importsInFlight > 0
            }
            var lastImported: Recording?
            var failures: [String] = []
            for url in accepted {
                do {
                    lastImported = try await store.importAudio(from: url)
                } catch {
                    failures.append(url.lastPathComponent)
                }
            }
            if let lastImported {
                withAnimation(Theme.spring) { appState.selection = lastImported.id }
            }
            // Titre selon le résultat : rien n'est passé, ou seulement une partie.
            let title = lastImported == nil
                ? String(localized: "Import impossible")
                : String(localized: "Certains fichiers n'ont pas été importés")
            if !failures.isEmpty {
                var message = String(localized: "Ces fichiers n'ont pas pu être copiés : \(failures.joined(separator: ", ")).")
                if rejected > 0 {
                    message += " " + String(localized: "\(rejected) élément(s) ignoré(s) : ce n'était ni de l'audio ni de la vidéo.")
                }
                importAlert = ImportAlert(title: title, message: message)
            } else if rejected > 0 {
                importAlert = ImportAlert(
                    title: title,
                    message: String(localized: "\(rejected) élément(s) ignoré(s) : ce n'était ni de l'audio ni de la vidéo.")
                )
            }
        }
        return true
    }

    static func isImportable(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return LibraryStore.importableTypes.contains { type.conforms(to: $0) }
    }
}

/// Alerte affichée après un import incomplet ou impossible.
private struct ImportAlert {
    var title: String
    var message: String
}

/// Superposition affichée pendant un glisser-déposer de fichier.
private struct DropOverlay: View {
    var body: some View {
        ZStack {
            Rectangle().fill(.regularMaterial)
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.7), style: StrokeStyle(lineWidth: 2.5, dash: [10, 8]))
                .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                .padding(24)
            VStack(spacing: 14) {
                MascotView(size: 120, mood: .excited)
                Text("Lâche ton fichier ici")
                    .font(.title2.weight(.semibold))
                Text("Audio ou vidéo : je m'occupe du reste.")
                    .foregroundStyle(.secondary)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

/// Bibliothèque non vide mais rien de sélectionné.
private struct NoSelectionView: View {
    var body: some View {
        VStack(spacing: 12) {
            MascotView(size: 72, mood: .still)
                .opacity(0.85)
            Text("Choisis un enregistrement")
                .font(.title3)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
