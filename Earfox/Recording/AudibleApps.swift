import AppKit
import Foundation

/// Une app proposée pour « seulement cette app ».
nonisolated struct AudibleApp: Identifiable, Hashable {
    let bundleID: String
    let name: String
    let icon: NSImage?

    var id: String { bundleID }
}

/// Apps qui produisent du son en ce moment, pour le choix « seulement cette app » (côté MainActor : AppKit).
enum AudibleApps {
    /// Apps qui jouent du son en ce moment (Earfox exclu), triées par nom. Les assistants (Chrome Helper,
    /// avconferenced pour FaceTime…) sont rattachés à leur app. Lecture seule, sans autorisation.
    static func current() -> [AudibleApp] {
        let own = ProcessInfo.processInfo.processIdentifier
        let playing = AudioProcessCatalog.snapshots().filter { $0.isRunningOutput && $0.pid != own }
        var seen = Set<String>()
        var apps: [AudibleApp] = []
        for process in playing {
            guard let app = runningApp(for: process), seen.insert(app.bundleID).inserted else { continue }
            apps.append(app)
        }
        return apps.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Nom et icône d'une app d'après son identifiant, même si elle ne joue rien (choix mémorisé).
    /// Nil si l'app n'est pas installée.
    static func app(bundleID: String) -> AudibleApp? {
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
            return AudibleApp(bundleID: bundleID, name: running.localizedName ?? bundleID, icon: running.icon)
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        return AudibleApp(
            bundleID: bundleID,
            name: FileManager.default.displayName(atPath: url.path).replacing(/\.app$/, with: ""),
            icon: NSWorkspace.shared.icon(forFile: url.path)
        )
    }

    /// L'app visible (avec une icône dans le Dock ou la barre des menus) à laquelle appartient le processus.
    private static func runningApp(for process: AudioProcessSnapshot) -> AudibleApp? {
        var candidates: [String] = []
        if let owner = AudioProcessCatalog.ownerBundleID(of: process) { candidates.append(owner) }
        if let bundleID = process.bundleID { candidates.append(bundleID) }
        if let running = NSRunningApplication(processIdentifier: process.pid), let bundleID = running.bundleIdentifier {
            candidates.append(bundleID)
        }
        for candidate in candidates {
            guard let running = NSRunningApplication.runningApplications(withBundleIdentifier: candidate)
                .first(where: { $0.activationPolicy != .prohibited })
            else { continue }
            return AudibleApp(bundleID: candidate, name: running.localizedName ?? candidate, icon: running.icon)
        }
        return nil
    }
}
