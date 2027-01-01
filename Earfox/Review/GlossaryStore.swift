import Foundation
import Observation

/// Glossaire global : noms propres et jargon, dans `~/Library/Application Support/Earfox/glossary.json`.
/// Il s'enrichit à chaque correction acceptée ; il est envoyé au moteur de transcription (mots clés)
/// et au LLM de relecture.
@Observable
final class GlossaryStore {
    /// Par ordre alphabétique.
    private(set) var entries: [GlossaryEntry] = []
    /// Dernière erreur d'écriture (ou de lecture qui bloque l'écriture), à montrer à l'utilisateur.
    private(set) var lastSaveError: String?

    let fileURL: URL
    /// Le fichier existe mais n'a pas pu être lu (droits, disque…) : il n'est jamais écrasé.
    @ObservationIgnored private var unreadableFileError: String?

    /// Formes mal entendues gardées par terme (les plus récentes).
    nonisolated static let maxMisheardForms = 5

    static var defaultURL: URL {
        URL.applicationSupportDirectory
            .appending(path: "Earfox", directoryHint: .isDirectory)
            .appending(path: "glossary.json")
    }

    init(fileURL: URL = GlossaryStore.defaultURL) {
        self.fileURL = fileURL
        load()
    }

    /// Termes à envoyer au moteur de transcription, dans l'ordre alphabétique.
    var keyterms: [String] { entries.map(\.term) }

    /// Termes du plus récemment servi au plus ancien : ceux gardés quand il faut en limiter le nombre.
    var entriesByRecency: [GlossaryEntry] { entries.sorted { $0.recency > $1.recency } }

    func entry(matching term: String) -> GlossaryEntry? {
        let key = Self.key(term)
        return entries.first { Self.key($0.term) == key }
    }

    /// Ajoute un terme, ou complète celui qui existe déjà (même orthographe, casse et accents ignorés) avec
    /// les nouvelles formes mal entendues. Renvoie l'entrée, ou nil si le terme est vide.
    /// - `source == .review` : les formes trop courtes ou faites de mots courants ne sont pas gardées
    ///   (voir `isUsefulMisheardForm`) ; elles feraient « corriger » des mots justes ailleurs.
    /// - `updatingSpelling` : acceptation explicite, l'orthographe d'un terme existant qui ne diffère que par
    ///   la casse ou les accents est remplacée par celle-ci.
    @discardableResult
    func add(
        term: String,
        misheard: [String] = [],
        note: String? = nil,
        source: GlossaryEntry.Source,
        updatingSpelling: Bool = false
    ) -> GlossaryEntry? {
        let cleanTerm = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTerm.isEmpty else { return nil }
        let forms = misheard
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { source != .review || Self.isUsefulMisheardForm($0) }

        if let index = entries.firstIndex(where: { Self.key($0.term) == Self.key(cleanTerm) }) {
            var entry = entries[index]
            if updatingSpelling { entry.term = cleanTerm }
            entry.misheard = Self.cleanedForms(entry.misheard + forms, term: entry.term)
            if entry.note == nil, let note, !note.isEmpty { entry.note = note }
            entry.lastUsedAt = .now
            entries[index] = entry
            sortEntries()
            save()
            return entry
        }
        let now = Date.now
        let entry = GlossaryEntry(
            term: cleanTerm, misheard: Self.cleanedForms(forms, term: cleanTerm), note: note,
            source: source, addedAt: now, lastUsedAt: now
        )
        entries.append(entry)
        sortEntries()
        save()
        return entry
    }

    /// Modifie un terme. S'il prend l'orthographe d'un autre terme (casse et accents ignorés), les deux sont
    /// fusionnés dans celui-ci : formes mal entendues réunies, note gardée.
    func update(_ entry: GlossaryEntry) {
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        let term = entry.term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        var cleaned = entry
        cleaned.term = term
        let duplicates = entries.filter { $0.id != entry.id && Self.key($0.term) == Self.key(term) }
        for duplicate in duplicates {
            cleaned.misheard += duplicate.misheard
            if cleaned.note?.isEmpty ?? true { cleaned.note = duplicate.note }
            cleaned.addedAt = min(cleaned.addedAt, duplicate.addedAt)
            cleaned.lastUsedAt = [cleaned.lastUsedAt, duplicate.lastUsedAt].compactMap { $0 }.max()
        }
        cleaned.misheard = Self.cleanedForms(cleaned.misheard, term: term)
        entries[index] = cleaned
        let duplicateIDs = Set(duplicates.map(\.id))
        entries.removeAll { duplicateIDs.contains($0.id) }
        sortEntries()
        save()
    }

    func remove(_ id: UUID) {
        entries.removeAll { $0.id == id }
        save()
    }

    // MARK: - Formes mal entendues

    /// Formes non vides, différentes du terme, sans doublon, les `maxMisheardForms` plus récentes
    /// (la dernière de la liste est la plus récente).
    nonisolated static func cleanedForms(_ forms: [String], term: String) -> [String] {
        var unique: [String] = []
        for form in forms.reversed() {
            let clean = form.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, key(clean) != key(term), !unique.contains(where: { key($0) == key(clean) }) else { continue }
            unique.append(clean)
        }
        return Array(unique.prefix(maxMisheardForms).reversed())
    }

    /// Vrai si une forme mal entendue vaut la peine d'être retenue : plus de 3 lettres, et pas seulement des
    /// mots courants (« vers », « tu m'as », « de la »), qui sont justes dans la plupart des phrases.
    nonisolated static func isUsefulMisheardForm(_ form: String) -> Bool {
        let letters = form.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count
        guard letters > 3 else { return false }
        let words = key(form)
            .split { $0.isWhitespace || "'’-".contains($0) }
            .map { $0.trimmingCharacters(in: .punctuationCharacters) }
            .filter { !$0.isEmpty }
        return !words.allSatisfy { commonWords.contains($0) }
    }

    /// Mots-outils et mots très courants (français et anglais), sous forme de clé (sans casse ni accents).
    /// Une liste fixe plutôt que le dictionnaire du système : NSSpellChecker n'est pas garanti hors du
    /// thread principal.
    nonisolated static let commonWords: Set<String> = Set("""
    a à ai aie aient ais ait alors as au aucun aucune aussi autre autres aux avais avait avant avec avez avoir avons \
    bah ben bien bon bonne ça car ce ceci cela celle celles celui cet cette ces c ceux chaque chez ci comme comment \
    d dans de des deja déjà depuis dit dire dois doit donc dont du elle elles en encore entre es est et etaient \
    étaient etais étais etait était ete été etre être eu eux faire fais fait faut fois font hein hum ici il ils j \
    je jamais juste l la là le les leur leurs lui m ma mais me meme même mes moi moins mon n ne ni non nos notre nous \
    on ont ou où oui par parce pas peu peut peux plus pour pourquoi puis qu quand que quel quelle quelles quels qui \
    quoi rien s sa sans se ses si sien son sont sous suis sur t ta te tes toi ton tous tout toute toutes tres très \
    trop tu un une va vais vas vers voila voilà vont vos votre vous vu y euh truc chose ok okay ouais \
    about after again all also am an and any are as at be been but by can could did do does done for from had has \
    have he her here him his how i if in into is it its just me more most my no not now of on one only or our out \
    over she so some such than that the their them then there these they this those to too up us very was we were \
    what when where which who why will with would yes you your yeah
    """.split(whereSeparator: \.isWhitespace).map { key(String($0)) })

    // MARK: - Fichier

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            // Présent mais illisible (droits, disque) : il contient peut-être tout le glossaire. Rien n'est écrit
            // par-dessus tant qu'il ne redevient pas lisible (au prochain lancement).
            unreadableFileError = String(localized: "Le glossaire n'a pas pu être lu (\(error.localizedDescription)) ; il ne sera pas modifié.")
            lastSaveError = unreadableFileError
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([GlossaryEntry].self, from: data) {
            entries = decoded
            sortEntries()
        } else {
            // JSON invalide : on le garde de côté plutôt que de l'écraser au prochain enregistrement.
            let stamp = ISO8601DateFormatter().string(from: .now).replacingOccurrences(of: ":", with: "-")
            try? FileManager.default.moveItem(
                at: fileURL,
                to: fileURL.deletingLastPathComponent().appending(path: "glossary-unreadable-\(stamp).json")
            )
        }
    }

    private func save() {
        if let unreadableFileError {
            lastSaveError = unreadableFileError
            return
        }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(entries).write(to: fileURL, options: .atomic)
            lastSaveError = nil
        } catch {
            lastSaveError = error.localizedDescription
        }
    }

    private func sortEntries() {
        entries.sort { $0.term.localizedStandardCompare($1.term) == .orderedAscending }
    }

    /// Clé de comparaison : casse et accents ignorés, espaces superflus retirés.
    nonisolated static func key(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}
