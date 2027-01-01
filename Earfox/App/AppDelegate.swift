import AppKit

/// Délégué de l'app : raccourci global de l'enregistrement, et confirmation avant de quitter pendant une capture,
/// une transcription, une relecture ou une mise en forme.
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Posés par `EarfoxApp` au lancement.
    static var recorder: RecordingController?
    static var shortcuts: RecordingShortcutCenter?
    static var transcriber: TranscriptionCoordinator?
    static var reviewer: ReviewCoordinator?
    static var formatter: FormattingCoordinator?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // App hôte des tests : invisible (ni Dock, ni premier plan) pour ne pas voler la main à l'utilisateur
        // pendant que les tests tournent. Les captures d'écran des tests se font hors écran et marchent quand même.
        if AppRuntime.isTestHost { NSApp.setActivationPolicy(.prohibited) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Jamais depuis l'app hôte des tests : le raccourci appartient à l'app lancée normalement.
        guard !AppRuntime.isTestHost else {
            // La fenêtre principale ouverte par SwiftUI reste cachée.
            for window in NSApp.windows { window.orderOut(nil) }
            return
        }
        Self.shortcuts?.activate()
    }

    func applicationWillTerminate(_ notification: Notification) {
        Self.shortcuts?.deactivate()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Un travail en cours (peut-être déjà facturé) serait perdu : on prévient, « Attendre » garde l'app ouverte.
        if let warning = QuitWarning.make(PendingWork.current(
            transcriber: Self.transcriber, reviewer: Self.reviewer, formatter: Self.formatter
        )) {
            let alert = NSAlert()
            alert.messageText = warning.title
            alert.informativeText = warning.message
            alert.addButton(withTitle: String(localized: "Attendre"))
            alert.addButton(withTitle: String(localized: "Quitter quand même"))
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        }
        guard let recorder = Self.recorder, recorder.isActive else { return .terminateNow }
        if recorder.phase == .recording {
            let alert = NSAlert()
            alert.messageText = String(localized: "Un enregistrement est en cours")
            alert.informativeText = String(localized: "Arrête-le pour le garder dans ta bibliothèque, puis Earfox quittera. Tu pourras le transcrire au prochain lancement.")
            alert.addButton(withTitle: String(localized: "Arrêter et enregistrer"))
            alert.addButton(withTitle: String(localized: "Annuler"))
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }
        // Démarrage abandonné, enregistrement finalisé ou finalisation attendue, puis on quitte.
        Task {
            await recorder.finishBeforeQuitting()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

/// Ce qui tourne encore au moment de quitter, et ce qui passe par un service en ligne (payant).
struct PendingWork: Equatable {
    var transcriptions = 0
    var onlineTranscriptions = 0
    var reviews = 0
    var onlineReviews = 0
    var formattings = 0
    var onlineFormattings = 0

    var isEmpty: Bool { transcriptions + reviews + formattings == 0 }
    var isPaid: Bool { onlineTranscriptions + onlineReviews + onlineFormattings > 0 }

    /// État des trois coordinateurs. Une relecture ou une mise en forme passe par un service en ligne si le modèle
    /// choisi demande une clé (tout sauf Apple Intelligence et le serveur local).
    static func current(
        transcriber: TranscriptionCoordinator?, reviewer: ReviewCoordinator?, formatter: FormattingCoordinator?
    ) -> PendingWork {
        var work = PendingWork()
        if let transcriber {
            let running = transcriber.runningRecordingIDs
            work.transcriptions = running.count
            work.onlineTranscriptions = running.count { transcriber.isRunningOnline($0) }
        }
        if let reviewer {
            work.reviews = reviewer.states.values.count(where: \.isRunning)
            work.onlineReviews = reviewer.selectedModel.provider.requiresKey ? work.reviews : 0
        }
        if let formatter {
            work.formattings = formatter.states.values.count(where: \.isRunning)
            work.onlineFormattings = formatter.selectedModel.provider.requiresKey ? work.formattings : 0
        }
        return work
    }
}

/// L'alerte avant de quitter pendant un travail en cours : « Attendre » (on reste) ou « Quitter quand même ».
struct QuitWarning: Equatable {
    var title: String
    var message: String

    /// Nil s'il n'y a rien en cours.
    static func make(_ work: PendingWork) -> QuitWarning? {
        guard !work.isEmpty else { return nil }
        let title: String
        if work.transcriptions > 0 {
            title = work.transcriptions == 1
                ? String(localized: "Une transcription est en cours")
                : String(localized: "\(work.transcriptions) transcriptions sont en cours")
        } else if work.reviews > 0 {
            title = work.reviews == 1
                ? String(localized: "Une relecture est en cours")
                : String(localized: "\(work.reviews) relectures sont en cours")
        } else {
            title = work.formattings == 1
                ? String(localized: "Une mise en forme est en cours")
                : String(localized: "\(work.formattings) mises en forme sont en cours")
        }
        let message = work.isPaid
            ? String(localized: "Si tu quittes maintenant, son résultat est perdu, alors que le service en ligne le facture peut-être déjà. Attends la fin pour le garder.")
            : String(localized: "Si tu quittes maintenant, ce travail est perdu et il faudra le relancer. Attends la fin pour le garder.")
        return QuitWarning(title: title, message: message)
    }
}
