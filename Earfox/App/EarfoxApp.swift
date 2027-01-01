import AppKit
import SwiftUI

@main
struct EarfoxApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store: LibraryStore
    @State private var models: LocalModelManager
    @State private var engines: EngineRegistry
    @State private var coordinator: TranscriptionCoordinator
    @State private var glossary: GlossaryStore
    @State private var reviewer: ReviewCoordinator
    @State private var formatter: FormattingCoordinator
    @State private var appState: AppState
    @State private var recorder: RecordingController
    @State private var shortcuts: RecordingShortcutCenter

    init() {
        let store = LibraryStore()
        let models = LocalModelManager()
        let engines = EngineRegistry(models: models)
        _store = State(initialValue: store)
        _models = State(initialValue: models)
        _engines = State(initialValue: engines)
        let glossary = GlossaryStore()
        let reviewer = ReviewCoordinator(store: store, glossary: glossary)
        _glossary = State(initialValue: glossary)
        _reviewer = State(initialValue: reviewer)
        // Le glossaire part au moteur avec les mots clés ; chaque nouvelle transcription relance la relecture.
        let coordinator = TranscriptionCoordinator(
            store: store, engines: engines, glossary: glossary, reviewer: reviewer
        )
        _coordinator = State(initialValue: coordinator)
        // Mise en forme (couche formatted.json), mise de côté à chaque nouvelle transcription.
        let formatter = FormattingCoordinator(library: store)
        coordinator.formatter = formatter
        _formatter = State(initialValue: formatter)
        // Enregistrement partagé par la fenêtre, la barre des menus et le raccourci global.
        let appState = AppState()
        let recorder = RecordingController(
            store: store, coordinator: coordinator, appState: appState,
            readyEngine: { RecordingController.readyDefaultEngine(engines) }
        )
        // Retour du raccourci global : petit panneau flottant et son discret.
        recorder.onFeedback = { RecordingHUD.shared.show($0) }
        let shortcuts = RecordingShortcutCenter { [weak recorder] in recorder?.toggle(from: .shortcut) }
        _appState = State(initialValue: appState)
        _recorder = State(initialValue: recorder)
        _shortcuts = State(initialValue: shortcuts)
        AppDelegate.recorder = recorder
        AppDelegate.shortcuts = shortcuts
        AppDelegate.transcriber = coordinator
        AppDelegate.reviewer = reviewer
        AppDelegate.formatter = formatter
        // Enregistrements interrompus par un plantage : finalisés (hors du fil principal) et ajoutés à la
        // bibliothèque. Jamais depuis l'app hôte des tests ni à côté d'une autre instance, qui enregistre
        // peut-être en ce moment.
        if AppRuntime.mayCleanSharedFolders {
            Task { await store.recoverInterruptedCaptures() }
        }
    }

    var body: some Scene {
        WindowGroup("Earfox", id: "main") {
            ContentView()
                .environment(store)
                .environment(models)
                .environment(engines)
                .environment(coordinator)
                .environment(glossary)
                .environment(reviewer)
                .environment(formatter)
                .environment(appState)
                .environment(recorder)
                .environment(shortcuts)
                .frame(minWidth: 820, minHeight: 520)
        }
        .windowToolbarStyle(.unified)
        .commands {
            // Une seule fenêtre principale : la sélection est partagée (AppState), deux fenêtres seraient des miroirs.
            // ⌘O rouvre la fenêtre si elle a été fermée.
            CommandGroup(replacing: .newItem) {
                ImportCommand(appState: appState)
            }
            // Fichier › Exporter… (⌘E) ; Édition › Copier le texte (⇧⌘C), la version affichée.
            CommandGroup(replacing: .importExport) {
                ExportCommand(appState: appState, store: store)
            }
            CommandGroup(after: .pasteboard) {
                CopyTextCommand(appState: appState, store: store, formatter: formatter)
            }
        }

        Settings {
            SettingsView()
                .environment(store)
                .environment(models)
                .environment(engines)
                .environment(glossary)
                .environment(reviewer)
                .environment(formatter)
                .environment(shortcuts)
        }

        // Barre des menus : enregistrer sans ouvrir la fenêtre, voir la durée, arrêter. Absente de l'app hôte
        // des tests.
        MenuBarExtra(isInserted: .constant(!AppRuntime.isTestHost)) {
            MenuBarPanel()
                .environment(recorder)
                .environment(appState)
                .environment(shortcuts)
        } label: {
            // L'état est lu dans la vue de l'icône elle-même : elle seule se redessine.
            MenuBarIcon(recorder: recorder)
                .providesMainWindowOpener(recorder: recorder, appState: appState)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Ramène la fenêtre principale au premier plan, ou l'ouvre si elle est fermée (une seule fenêtre principale).
enum MainWindow {
    static func show(appState: AppState, openWindow: OpenWindowAction) {
        // Jamais depuis l'app hôte des tests : elle doit rester invisible.
        guard !AppRuntime.isTestHost else { return }
        NSApp.unhide(nil)
        NSApp.activate()
        if appState.mainWindowCount > 0, let window = appState.mainWindow {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: "main")
        }
    }
}

extension View {
    /// Donne au contrôleur d'enregistrement de quoi montrer la fenêtre principale (un échec à signaler alors
    /// que l'enregistrement a été lancé depuis la barre des menus ou le raccourci).
    func providesMainWindowOpener(recorder: RecordingController, appState: AppState) -> some View {
        modifier(MainWindowOpener(recorder: recorder, appState: appState))
    }
}

private struct MainWindowOpener: ViewModifier {
    let recorder: RecordingController
    let appState: AppState
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onAppear {
            let openWindow = openWindow
            recorder.showMainWindow = { [appState] in MainWindow.show(appState: appState, openWindow: openWindow) }
        }
    }
}

/// Le processus en cours, pour les nettoyages au lancement qui touchent des dossiers partagés
/// (modèles locaux, dossier temporaire) : ils ne doivent jamais toucher au travail d'une autre instance.
enum AppRuntime {
    /// Vrai quand Earfox sert d'app hôte aux tests (`xcodebuild test`). XCTest pose ces variables au
    /// lancement de l'app hôte (`XCTestConfigurationFilePath` peut être présente mais vide) ; l'app
    /// lancée normalement n'en a aucune.
    nonisolated static var isTestHost: Bool {
        let environment = ProcessInfo.processInfo.environment
        return ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier"]
            .contains { environment[$0] != nil }
    }

    /// Vrai si une autre instance d'Earfox tourne : l'app installée pendant une version de développement,
    /// l'app hôte des tests… Elle télécharge ou envoie peut-être un fichier en ce moment (Mac en veille compris).
    static var hasOtherInstance: Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        let current = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .contains { $0.processIdentifier != current }
    }

    /// Les nettoyages au lancement des dossiers partagés n'ont lieu que dans l'app lancée normalement,
    /// quand elle est la seule instance.
    static var mayCleanSharedFolders: Bool { !isTestHost && !hasOtherInstance }
}

/// ⌘O : rouvre la fenêtre principale si elle est fermée, puis ouvre le sélecteur d'import.
private struct ImportCommand: View {
    let appState: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Importer un fichier audio…") {
            if appState.mainWindowCount == 0 {
                appState.hasPendingImport = true
                openWindow(id: "main")
            } else {
                appState.importRequest += 1
            }
        }
        .keyboardShortcut("o")
    }
}

/// ⌘E : ouvre la feuille d'export de la transcription affichée. Actif dès qu'elle est affichée
/// (`AppState.shownTranscriptID`, observé).
private struct ExportCommand: View {
    let appState: AppState
    let store: LibraryStore

    var body: some View {
        Button("Exporter…") { appState.exportRequest += 1 }
            .keyboardShortcut("e")
            .disabled(!TranscriptExport.canExportSelection(appState, store: store))
    }
}

/// ⇧⌘C : copie le texte de la version affichée (Brut, Relu ou Propre), sans passer par la feuille. Le texte est
/// calculé hors du fil principal.
private struct CopyTextCommand: View {
    let appState: AppState
    let store: LibraryStore
    let formatter: FormattingCoordinator

    var body: some View {
        Button("Copier le texte") {
            let mode = appState.transcriptViewMode
            let selection = appState.selection
            Task {
                let copied = await TranscriptExport.copyDisplayedText(of: selection, mode: mode, store: store, formatter: formatter)
                if copied {
                    appState.showToast(Toast(message: mode.copiedMessage, systemImage: "doc.on.doc"))
                }
            }
        }
        .keyboardShortcut("c", modifiers: [.command, .shift])
        .disabled(!TranscriptExport.canExportSelection(appState, store: store))
    }
}
