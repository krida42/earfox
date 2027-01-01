import Foundation
import Testing
@testable import Earfox

/// Glossaire global, toujours dans un dossier temporaire : jamais le vrai `glossary.json`.
@Suite("Relecture : glossaire")
@MainActor
struct GlossaryStoreTests {
    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "earfox-glossary-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
            .appending(path: "glossary.json")
    }

    private func cleanUp(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    @Test("Ajout, ordre alphabétique, enregistré et relu")
    func addAndReload() throws {
        let url = temporaryFile()
        defer { cleanUp(url) }
        let glossary = GlossaryStore(fileURL: url)
        #expect(glossary.entries.isEmpty)

        let eleven = try #require(glossary.add(term: "  ElevenLabs ", misheard: ["élevant l'ab", "", "ElevenLabs"], note: "IA vocale", source: .review))
        glossary.add(term: "Camille", source: .manual)
        #expect(eleven.term == "ElevenLabs")
        // Forme vide et forme identique au terme retirées.
        #expect(eleven.misheard == ["élevant l'ab"])
        #expect(glossary.keyterms == ["Camille", "ElevenLabs"])
        #expect(glossary.lastSaveError == nil)

        // Relu depuis le disque (les dates y sont arrondies à la seconde).
        let reloaded = GlossaryStore(fileURL: url)
        #expect(reloaded.entries.map(\.id) == glossary.entries.map(\.id))
        #expect(reloaded.entries.map(\.term) == glossary.entries.map(\.term))
        #expect(reloaded.entries.map(\.misheard) == glossary.entries.map(\.misheard))
        #expect(reloaded.entries.map(\.note) == glossary.entries.map(\.note))
        #expect(reloaded.entries.map(\.source) == [.manual, .review])
    }

    @Test("Même terme (casse et accents ignorés) : complété, pas doublé")
    func mergesExistingTerm() throws {
        let url = temporaryFile()
        defer { cleanUp(url) }
        let glossary = GlossaryStore(fileURL: url)
        // Une forme qui ne diffère que par la casse ou les accents est le terme lui-même : pas gardée.
        glossary.add(term: "Chloé", misheard: ["Chloe", "Cloé"], source: .review)
        let merged = try #require(glossary.add(term: "CHLOE", misheard: ["chloe", "Clohé", "cloé", "  "], note: "collègue", source: .review))
        #expect(glossary.entries.count == 1)
        #expect(merged.term == "Chloé")
        // Formes reprises une fois chacune, la plus récente écriture en dernier.
        #expect(merged.misheard == ["Clohé", "cloé"])
        #expect(merged.note == "collègue")
        // Une note déjà là n'est pas remplacée.
        glossary.add(term: "Chloé", note: "autre", source: .manual)
        #expect(glossary.entry(matching: "chloe")?.note == "collègue")
    }

    @Test("Terme vide ignoré ; modification et suppression")
    func updateAndRemove() throws {
        let url = temporaryFile()
        defer { cleanUp(url) }
        let glossary = GlossaryStore(fileURL: url)
        #expect(glossary.add(term: "   ", source: .manual) == nil)

        var entry = try #require(glossary.add(term: "Zed", source: .manual))
        glossary.add(term: "Bravo", source: .manual)
        entry.term = "  Alpha "
        glossary.update(entry)
        #expect(glossary.keyterms == ["Alpha", "Bravo"])

        entry.term = " "
        glossary.update(entry)
        #expect(glossary.keyterms == ["Alpha", "Bravo"])

        glossary.remove(entry.id)
        #expect(glossary.keyterms == ["Bravo"])
        #expect(GlossaryStore(fileURL: url).keyterms == ["Bravo"])
    }

    @Test("Fichier illisible : mis de côté, jamais écrasé")
    func unreadableFile() throws {
        let url = temporaryFile()
        defer { cleanUp(url) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("pas du JSON".utf8).write(to: url)

        let glossary = GlossaryStore(fileURL: url)
        #expect(glossary.entries.isEmpty)
        let files = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        #expect(files.contains { $0.hasPrefix("glossary-unreadable-") })
    }

    @Test("Écriture impossible : erreur exposée, terme gardé en mémoire")
    func saveError() throws {
        let url = temporaryFile()
        defer { cleanUp(url) }
        // Le dossier du glossaire est en fait un fichier.
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let blocked = folder.appending(path: "bloque")
        try Data().write(to: blocked)

        let glossary = GlossaryStore(fileURL: blocked.appending(path: "glossary.json"))
        glossary.add(term: "Camille", source: .manual)
        #expect(glossary.lastSaveError != nil)
        #expect(glossary.keyterms == ["Camille"])
    }

    @Test("Formes venues de la relecture : ni trop courtes ni faites de mots courants ; à la main, gardées")
    func usefulForms() throws {
        let url = temporaryFile()
        defer { cleanUp(url) }
        let glossary = GlossaryStore(fileURL: url)
        let thomas = try #require(glossary.add(term: "Thomas", misheard: ["Tu m'as", "Toma", "mer", "vers", "de la"], source: .review))
        #expect(thomas.misheard == ["Toma"])
        let manual = try #require(glossary.add(term: "Maire", misheard: ["mer"], source: .manual))
        #expect(manual.misheard == ["mer"])

        #expect(GlossaryStore.isUsefulMisheardForm("élevant l'ab"))
        #expect(GlossaryStore.isUsefulMisheardForm("Camil"))
        #expect(!GlossaryStore.isUsefulMisheardForm("Tu m’as,"))
        #expect(!GlossaryStore.isUsefulMisheardForm("ab"))
        #expect(!GlossaryStore.isUsefulMisheardForm("de la"))
    }

    @Test("5 formes mal entendues au plus, les plus récentes")
    func formsLimit() throws {
        let url = temporaryFile()
        defer { cleanUp(url) }
        let glossary = GlossaryStore(fileURL: url)
        glossary.add(term: "ElevenLabs", misheard: ["forme1", "forme2", "forme3", "forme4"], source: .manual)
        let entry = try #require(glossary.add(term: "ElevenLabs", misheard: ["forme5", "forme6", "forme2"], source: .manual))
        // « forme2 » revue : elle devient la plus récente ; « forme1 », la plus ancienne, sort.
        #expect(entry.misheard == ["forme3", "forme4", "forme5", "forme6", "forme2"])
    }

    @Test("lastUsedAt rafraîchi à chaque fusion ; termes classés du plus récemment servi au plus ancien")
    func recency() throws {
        let url = temporaryFile()
        defer { cleanUp(url) }
        let glossary = GlossaryStore(fileURL: url)
        let first = try #require(glossary.add(term: "Alpha", source: .manual))
        glossary.add(term: "Bravo", source: .manual)
        #expect(glossary.entriesByRecency.map(\.term) == ["Bravo", "Alpha"])
        let used = try #require(glossary.add(term: "alpha", source: .review))
        let before = try #require(first.lastUsedAt)
        let after = try #require(used.lastUsedAt)
        #expect(after > before)
        #expect(used.addedAt == first.addedAt)
        #expect(glossary.entriesByRecency.map(\.term) == ["Alpha", "Bravo"])

        // Un fichier écrit avant ce champ se lit encore (lastUsedAt absent : addedAt fait foi).
        let old = #"[{"addedAt":"2026-01-01T00:00:00Z","id":"8C1A2B3C-0000-4000-8000-000000000001","misheard":[],"source":"manual","term":"Ancien"}]"#
        let oldURL = temporaryFile()
        defer { cleanUp(oldURL) }
        try FileManager.default.createDirectory(at: oldURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(old.utf8).write(to: oldURL)
        let reloaded = GlossaryStore(fileURL: oldURL)
        #expect(reloaded.entries.first?.lastUsedAt == nil)
        #expect(reloaded.entries.first?.recency == reloaded.entries.first?.addedAt)
    }

    @Test("Orthographe mise à jour seulement sur acceptation explicite")
    func spellingUpdate() throws {
        let url = temporaryFile()
        defer { cleanUp(url) }
        let glossary = GlossaryStore(fileURL: url)
        glossary.add(term: "elevenlabs", source: .manual)
        glossary.add(term: "Elevenlabs", source: .review)
        #expect(glossary.keyterms == ["elevenlabs"])
        glossary.add(term: "ElevenLabs", source: .review, updatingSpelling: true)
        #expect(glossary.keyterms == ["ElevenLabs"])
    }

    @Test("Modifier un terme vers l'orthographe d'un autre : les deux fusionnent")
    func updateMerges() throws {
        let url = temporaryFile()
        defer { cleanUp(url) }
        let glossary = GlossaryStore(fileURL: url)
        glossary.add(term: "Camille", misheard: ["Camil"], note: "design", source: .manual)
        var other = try #require(glossary.add(term: "Kamille", misheard: ["Kamil", "Camil"], source: .manual))
        other.term = "camille"
        glossary.update(other)
        #expect(glossary.entries.count == 1)
        let merged = try #require(glossary.entries.first)
        #expect(merged.id == other.id)
        #expect(merged.term == "camille")
        #expect(Set(merged.misheard) == ["Kamil", "Camil"])
        #expect(merged.note == "design")
    }

    @Test("Fichier présent mais illisible (droits) : jamais écrasé")
    func unreadableForPermissions() throws {
        let url = temporaryFile()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
            cleanUp(url)
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = Data(#"[{"addedAt":"2026-01-01T00:00:00Z","id":"8C1A2B3C-0000-4000-8000-000000000002","misheard":[],"source":"manual","term":"Précieux"}]"#.utf8)
        try original.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)

        let glossary = GlossaryStore(fileURL: url)
        #expect(glossary.entries.isEmpty)
        #expect(glossary.lastSaveError != nil)
        glossary.add(term: "Nouveau", source: .manual)
        #expect(glossary.lastSaveError != nil)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        #expect(try Data(contentsOf: url) == original)
    }

    @Test("Clé de comparaison : casse, accents et espaces")
    func key() {
        #expect(GlossaryStore.key("  Élevant   l'Ab ") == GlossaryStore.key("elevant l'ab"))
        #expect(GlossaryStore.key("Chloé") != GlossaryStore.key("Chloée"))
    }
}
