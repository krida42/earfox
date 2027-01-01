import Foundation
import Testing
@testable import Earfox

/// Interface en anglais : catalogue complet, traductions compilées dans l'app, langue des explications du LLM.
@Suite("Traduction de l'interface")
struct LocalizationTests {
    static let english = Locale(identifier: "en")

    /// Traductions anglaises compilées dans l'app (`en.lproj`), quelle que soit la langue du Mac.
    static func bundle(_ language: String) throws -> Bundle {
        let path = try #require(Bundle.main.path(forResource: language, ofType: "lproj"), "\(language).lproj absent de l'app")
        return try #require(Bundle(path: path))
    }

    /// Le catalogue source, lu dans le dépôt.
    static var catalogURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Earfox/Resources/Localizable.xcstrings")
    }

    static func text(_ key: String, _ bundle: Bundle) -> String {
        bundle.localizedString(forKey: key, value: "∅", table: nil)
    }

    static func format(_ key: String, _ bundle: Bundle, locale: Locale = english, _ arguments: any CVarArg...) -> String {
        String(format: text(key, bundle), locale: locale, arguments: arguments)
    }

    @Test("Chaînes clés traduites en anglais")
    func keyStrings() throws {
        let en = try Self.bundle("en")
        #expect(Self.text("Transcrire", en) == "Transcribe")
        #expect(Self.text("Clés API", en) == "API Keys")
        #expect(Self.text("Relecture", en) == "Review")
        #expect(Self.text("Propre", en) == "Clean")
        #expect(Self.text("Bienvenue dans Earfox", en) == "Welcome to Earfox")
        // « Enregistrer » : le bouton d'enregistrement d'un son ; la sauvegarde a sa propre clé.
        #expect(Self.text("Enregistrer", en) == "Record")
        #expect(Self.text("action.save", en) == "Save")
        #expect(Self.text("action.save", try Self.bundle("fr")) == "Enregistrer")
        // Interpolations.
        #expect(Self.format("Mettre « %@ » à la Corbeille ?", en, "Point Julie") == "Move “Point Julie” to the Trash?")
        #expect(Self.format("Pour relire avec %@, ajoute ta clé %@ dans les Réglages.", en, "Claude Opus", "Anthropic")
            == "To review with Claude Opus, add your Anthropic key in Settings.")
        #expect(Self.format("Relecture… %lld %%", en, 42) == "Reviewing… 42%")
        // `String(localized:)` avec ce bundle donne la même chose.
        let name = "Julie"
        #expect(String(localized: "Mettre « \(name) » à la Corbeille ?", bundle: en) == "Move “Julie” to the Trash?")
    }

    @Test("Traductions revues : arrêter l'enregistrement, tics anglais, aide du contexte")
    func reviewedTranslations() throws {
        let en = try Self.bundle("en")
        #expect(Self.text("Arrêter et garder l'enregistrement", en) == "Stop and Save Recording")
        #expect(Self.format("Arrêter et garder l'enregistrement (%@)", en, "⌃⌥⌘R") == "Stop and Save Recording (⌃⌥⌘R)")
        #expect(Self.text("du coup, en fait, genre, tu vois…", en) == "like, you know, I mean…")
        // Le contexte n'aide que la relecture : aucun moteur de transcription n'a de champ pour lui.
        let help = Self.text("Aide la relecture à reconnaître les noms et les sujets. Pour la transcription, ajoute les noms au glossaire.", en)
        #expect(help != "∅")
        #expect(help.contains("glossary"))
        #expect(Self.text("Retirer du glossaire", en) == "Remove from Glossary")
    }

    /// `scripts/sync-strings.sh` : le dossier du build est exigé, et le premier dossier d'objets est pris quelle que
    /// soit la configuration. Rien n'est écrit dans le catalogue (aucun `.stringsdata` dans le faux build).
    @Test("Script de synchronisation du catalogue : dossier du build exigé, premier Objects-normal trouvé")
    func syncStringsScript() throws {
        let script = Self.catalogURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "scripts/sync-strings.sh")
        func run(_ arguments: [String]) throws -> (status: Int32, output: String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = [script.path] + arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            process.waitUntilExit()
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            return (process.terminationStatus, output)
        }
        let before = try Data(contentsOf: Self.catalogURL)

        let usage = try run([])
        #expect(usage.status == 2)
        #expect(usage.output.contains("Usage"))

        let root = FileManager.default.temporaryDirectory.appending(path: "earfox-sync-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let empty = try run([root.path])
        #expect(empty.status == 1)
        #expect(empty.output.contains("Objects-normal"))

        let objects = root.appending(path: "Build/Intermediates.noindex/Earfox.build/Release/Earfox.build/Objects-normal/x86_64")
        try FileManager.default.createDirectory(at: objects, withIntermediateDirectories: true)
        let found = try run([root.path])
        #expect(found.status == 1)
        #expect(found.output.contains("Release/Earfox.build/Objects-normal/x86_64"), "\(found.output)")
        #expect(try Data(contentsOf: Self.catalogURL) == before, "catalogue intact")
    }

    @Test("Pluriels anglais (et français quand la clé a « (s) »)")
    func plurals() throws {
        let en = try Self.bundle("en")
        #expect(Self.format("%lld mots retirés", en, 1) == "1 word removed")
        #expect(Self.format("%lld mots retirés", en, 3) == "3 words removed")
        #expect(Self.format("%lld tours non relus", en, 2) == "2 turns not reviewed")
        #expect(Self.format("%lld changement(s) dans le texte, surligné(s) en bleu", en, 1) == "1 change in the text, highlighted in blue")
        #expect(Self.format("%lld changement(s) dans le texte, surligné(s) en bleu", en, 4) == "4 changes in the text, highlighted in blue")
        // Pluriel parmi plusieurs arguments.
        let incomplete = "Relecture incomplète : %lld tour(s) de parole non relu(s). %@ Relance la relecture pour tout relire."
        #expect(Self.format(incomplete, en, 1, "Timeout.")
            == "Incomplete review: 1 turn wasn't reviewed. Timeout. Run the review again to cover everything.")
        #expect(Self.format(incomplete, en, 3, "Timeout.")
            == "Incomplete review: 3 turns weren't reviewed. Timeout. Run the review again to cover everything.")

        let fr = try Self.bundle("fr")
        let french = Locale(identifier: "fr")
        #expect(Self.format("%lld changement(s) dans le texte, surligné(s) en bleu", fr, locale: french, 1) == "1 changement dans le texte, surligné en bleu")
        #expect(Self.format("%lld changement(s) dans le texte, surligné(s) en bleu", fr, locale: french, 5) == "5 changements dans le texte, surlignés en bleu")
        #expect(Self.format(incomplete, fr, locale: french, 2, "Délai dépassé.")
            == "Relecture incomplète : 2 tours de parole non relus. Délai dépassé. Relance la relecture pour tout relire.")
    }

    @Test("Demandes d'autorisation (Info.plist) traduites")
    func infoPlist() throws {
        let en = try Self.bundle("en")
        let microphone = en.localizedString(forKey: "NSMicrophoneUsageDescription", value: nil, table: "InfoPlist")
        let audio = en.localizedString(forKey: "NSAudioCaptureUsageDescription", value: nil, table: "InfoPlist")
        #expect(microphone == "Earfox records your microphone during calls and meetings to transcribe them.")
        #expect(audio == "Earfox records your Mac's sound during calls to transcribe them.")
        let fr = try Self.bundle("fr")
        #expect(fr.localizedString(forKey: "NSMicrophoneUsageDescription", value: nil, table: "InfoPlist").hasPrefix("Earfox enregistre ton micro"))
    }

    /// Chaque chaîne à traduire du catalogue a sa traduction anglaise (pluriels compris), avec les mêmes
    /// interpolations, et aucune n'est périmée (le catalogue suit le code : `scripts/sync-strings.sh`).
    @Test("Toutes les chaînes du catalogue ont une traduction anglaise")
    func catalogIsComplete() throws {
        let data = try Data(contentsOf: Self.catalogURL)
        let catalog = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(catalog["sourceLanguage"] as? String == "fr")
        let strings = try #require(catalog["strings"] as? [String: [String: Any]])
        #expect(strings.count > 500)

        let en = try Self.bundle("en")
        var missing: [String] = []
        var stale: [String] = []
        var mismatched: [String] = []
        for (key, entry) in strings {
            if entry["extractionState"] as? String == "stale" { stale.append(key) }
            if entry["shouldTranslate"] as? Bool == false {
                // Seulement des formats sans mots (« %@ → %@ », « · »…).
                #expect(key.replacing(/%(\d+\$)?(lld|@)/, with: "").allSatisfy { !$0.isLetter }, "« \(key) » devrait être traduite")
                continue
            }
            let english = (entry["localizations"] as? [String: Any])?["en"] as? [String: Any]
            let values = Self.translatedValues(english)
            guard !values.isEmpty else { missing.append(key); continue }
            // Mêmes types d'arguments (positions mises à part) pour une chaîne sans pluriel.
            if english?["variations"] == nil, english?["substitutions"] == nil,
               Self.specifiers(values[0]) != Self.specifiers(key) {
                mismatched.append(key)
            }
            // Compilée dans l'app.
            if english?["variations"] == nil, english?["substitutions"] == nil, Self.text(key, en) == "∅" {
                missing.append("\(key) (absente de en.lproj)")
            }
        }
        #expect(missing.isEmpty, "Sans traduction anglaise : \(missing.sorted())")
        #expect(stale.isEmpty, "Chaînes périmées (relancer scripts/sync-strings.sh) : \(stale.sorted())")
        #expect(mismatched.isEmpty, "Interpolations différentes : \(mismatched.sorted())")
    }

    /// Valeurs traduites d'une localisation : la chaîne, ou chaque variante de pluriel (toutes requises : one, other).
    static func translatedValues(_ localization: [String: Any]?) -> [String] {
        guard let localization else { return [] }
        func value(_ unit: Any?) -> String? {
            guard let unit = (unit as? [String: Any])?["stringUnit"] as? [String: Any],
                  unit["state"] as? String == "translated",
                  let value = unit["value"] as? String, !value.isEmpty
            else { return nil }
            return value
        }
        func plural(_ variations: Any?) -> [String]? {
            guard let plural = (variations as? [String: Any])?["plural"] as? [String: Any] else { return nil }
            let forms = ["one", "other"].compactMap { value(plural[$0]) }
            return forms.count == 2 ? forms : []
        }
        if let forms = plural(localization["variations"]) { return forms }
        guard let main = value(localization) else { return [] }
        if let substitutions = localization["substitutions"] as? [String: Any] {
            for substitution in substitutions.values {
                guard let forms = plural((substitution as? [String: Any])?["variations"]), !forms.isEmpty else { return [] }
            }
        }
        return [main]
    }

    /// Types des arguments d'un format, dans l'ordre alphabétique et sans leur position (`%1$@` → `%@`).
    static func specifiers(_ format: String) -> [String] {
        format.replacing("%%", with: "")
            .matches(of: /%(?:\d+\$)?(lld|ld|d|lf|f|@)/)
            .map { "%" + $0.output.1 }
            .sorted()
    }

    @Test("Langue des explications du LLM : celle de l'interface, le français par défaut")
    @MainActor
    func interfaceLanguage() {
        #expect(ReviewServices.interfaceLanguage(preferredLocalizations: ["en"]) == "English")
        #expect(ReviewServices.interfaceLanguage(preferredLocalizations: ["en-GB", "fr"]) == "English")
        #expect(ReviewServices.interfaceLanguage(preferredLocalizations: ["fr", "en"]) == "French")
        #expect(ReviewServices.interfaceLanguage(preferredLocalizations: ["de"]) == "French")
        #expect(ReviewServices.interfaceLanguage(preferredLocalizations: []) == "French")
        // L'app réelle : la langue dans laquelle elle s'affiche.
        let shown = Bundle.main.preferredLocalizations.first ?? "fr"
        #expect(ReviewServices().interfaceLanguage == (shown.hasPrefix("en") ? "English" : "French"))
    }
}
