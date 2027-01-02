import Foundation
import Testing
@testable import Earfox

/// Le vrai serveur MCP rangé dans l'app (`Contents/Helpers/earfox-mcp`), lancé comme le ferait un client, sur une
/// bibliothèque factice écrite avec les vrais modèles.
@Suite("Serveur MCP")
@MainActor
struct MCPServerTests {
    // MARK: - Protocole

    @Test("Client à poignée de main : trois outils en lecture seule, schémas simples, rien d'autre que du JSON-RPC sur la sortie")
    func toolsOverHandshake() throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let replies = try MCPProcess.run(library: library.store.rootURL, requests: [["method": "tools/list"]])
        let tools = try #require(replies[0]["tools"] as? [[String: Any]])
        #expect(Set(tools.compactMap { $0["name"] as? String }) == ["list_recordings", "search_transcripts", "get_transcript"])
        for tool in tools {
            #expect((tool["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool == true)
            let schema = try #require(tool["inputSchema"] as? [String: Any])
            #expect(schema["type"] as? String == "object")
            #expect(schema["additionalProperties"] as? Bool == false)
            for property in try #require(schema["properties"] as? [String: [String: Any]]).values {
                #expect(["string", "integer"].contains(property["type"] as? String))
                #expect(Set(property.keys) == ["type", "description"])
            }
        }
    }

    @Test("Client sans état (2026-07-28) : même serveur, sans initialize")
    func statelessProtocol() throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: TestTranscripts.make([("S1", "Bonjour à tous.")]))
        let meta: [String: Any] = [
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities": [String: Any](),
        ]
        let replies = try MCPProcess.run(library: library.store.rootURL, handshake: false, requests: [
            ["method": "tools/call", "params": ["name": "list_recordings", "arguments": [String: Any](), "_meta": meta]],
        ])
        #expect(MCPProcess.text(replies[0]).contains(id.uuidString))
    }

    // MARK: - Lecture

    @Test("Transcription : texte relu (propositions en vigueur), noms des speakers, passages non transcrits visibles")
    func reviewedText() throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let transcript = TestTranscripts.make([("S1", "Bonjour Air Fox marche bien"), ("S2", "Oui […] vendredi")])
        let id = try library.addRecording(
            transcript: transcript,
            speakers: [Speaker(id: "S1", name: "Julie", colorIndex: 0), Speaker(id: "S2", colorIndex: 1)]
        )
        let segment = transcript.segments[0].id
        try library.store.saveReview(Review(
            modelID: "test/model", modelName: "Test", transcriptCreatedAt: transcript.createdAt,
            items: [
                ReviewItem(level: .correction, segmentID: segment, wordRange: 1..<3, original: "Air Fox", replacement: "Earfox", reason: ""),
                // Une suggestion en attente n'est pas appliquée.
                ReviewItem(level: .suggestion, segmentID: segment, wordRange: 4..<5, original: "bien", replacement: "mal", reason: ""),
            ]
        ), for: id)

        let text = try call("get_transcript", ["recording_id": id.uuidString], library)
        #expect(text.contains("1. [0:00] Julie: Bonjour Earfox marche bien\n"))
        #expect(text.contains("2. [0:03] Speaker 2: Oui [untranscribed passage 0:03–0:03] vendredi"))
        // Le repère se lit, mais n'a pas été dit : la recherche ne le trouve pas.
        #expect(try call("search_transcripts", ["query": "untranscribed"], library).hasPrefix("No match"))
        #expect(try call("search_transcripts", ["query": "vendredi"], library).contains("Oui [untranscribed passage"))
        #expect(text.contains("reviewed by Test; 1 doubtful spot(s)"))
        #expect(text.hasSuffix("End of the transcript."))
    }

    @Test("Relecture d'une version précédente de la transcription : ignorée, et dit")
    func outdatedReview() throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let transcript = TestTranscripts.make([("S1", "Bonjour Air Fox")])
        let id = try library.addRecording(transcript: transcript)
        try library.store.saveReview(Review(
            modelID: "test/model", modelName: "Test", transcriptCreatedAt: transcript.createdAt.addingTimeInterval(-60),
            items: [ReviewItem(level: .correction, segmentID: transcript.segments[0].id, wordRange: 1..<3, original: "Air Fox", replacement: "Earfox", reason: "")]
        ), for: id)
        let text = try call("get_transcript", ["recording_id": id.uuidString], library)
        #expect(text.contains("Bonjour Air Fox"))
        #expect(text.contains("not reviewed: its review is for an older version"))
        #expect(try call("search_transcripts", ["query": "fox"], library).contains("without their review"))
    }

    @Test("Longue transcription : pages bornées, aucun passage perdu ni répété, même dans un seul tour")
    func pagination() throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let words = (1...6_000).map { "mot\($0)" }
        let id = try library.addRecording(transcript: TestTranscripts.make([("S1", words.joined(separator: " "))]))

        var next: Int? = 1
        var read: [String] = []
        var pages = 0
        while let start = next {
            let text = try call("get_transcript", ["recording_id": id.uuidString, "start_passage": start], library)
            #expect(text.count < 14_000)
            read += text.matches(of: /mot\d+/).map { String($0.output) }
            next = text.firstMatch(of: /start_passage (\d+)/).flatMap { Int($0.output.1) }
            pages += 1
            try #require(pages < 20)
        }
        #expect(read == words)
        #expect(pages > 1)
    }

    // MARK: - Liste et recherche

    @Test("Liste : du plus récent au plus ancien, filtres par titre (sans accents) et par date, pages")
    func list() throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let calendar = Calendar.current
        for (title, day) in [("Réunion budget", 10), ("Appel Julie", 11), ("Réunion équipe", 12)] {
            let id = try library.addRecording(transcript: nil)
            var recording = try #require(library.store.recording(id))
            recording.title = title
            recording.createdAt = calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: 23, minute: 30))!
            library.store.update(recording)
        }
        func titles(_ arguments: [String: Any]) throws -> [String] {
            try call("list_recordings", arguments, library).matches(of: /"([^"]+)"/).map { String($0.output.1) }
        }
        #expect(try titles([:]) == ["Réunion équipe", "Appel Julie", "Réunion budget"])
        #expect(try titles(["title": "reunion"]) == ["Réunion équipe", "Réunion budget"])
        #expect(try titles(["from": "2026-12-11", "to": "2026-12-11"]) == ["Appel Julie"])
        #expect(try titles(["limit": 1, "offset": 1]) == ["Appel Julie"])
        #expect(try call("list_recordings", ["limit": 1], library).contains("again with offset 1."))
    }

    @Test("Recherche : sans accents ni casse, mots dans n'importe quel ordre, moment et passage donnés, texte relu")
    func search() throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let transcript = TestTranscripts.make([("S1", "On commence"), ("S2", "Le Préavis de l’équipe finit en août"), ("S1", "Parlons de Air Fox")])
        let id = try library.addRecording(transcript: transcript)
        try library.store.saveReview(Review(
            modelID: "test/model", modelName: "Test", transcriptCreatedAt: transcript.createdAt,
            items: [ReviewItem(level: .correction, segmentID: transcript.segments[2].id, wordRange: 2..<4, original: "Air Fox", replacement: "Earfox", reason: "")]
        ), for: id)

        let found = try call("search_transcripts", ["query": "AOUT preavis"], library)
        #expect(found.contains("id: \(id.uuidString)"))
        // « Préavis » est le 4e mot : 3 × 0,4 s, et 1 s entre les deux tours.
        #expect(found.contains("passage 2 [0:02] Speaker 2: Le Préavis de l’équipe finit en août"))
        #expect(try call("search_transcripts", ["query": "l'équipe"], library).contains("passage 2"))
        #expect(try call("search_transcripts", ["query": "earfox"], library).contains("passage 3"))
        #expect(try call("search_transcripts", ["query": "Air"], library).hasPrefix("No match"))
        #expect(try call("search_transcripts", ["query": "earfox", "recording_id": UUID().uuidString], library, isError: true).contains("No recording"))
    }

    @Test("Recherche : pages sans perte ni doublon, expression à cheval sur deux passages d'un long tour")
    func searchPagination() throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        for _ in 1...3 {
            try library.addRecording(transcript: TestTranscripts.make((1...5).map { ("S1", "budget numéro \($0)") }))
        }
        var passages: [String] = []
        for offset in stride(from: 0, to: 20, by: 4) {
            let text = try call("search_transcripts", ["query": "budget", "limit": 4, "offset": offset], library)
            var id = ""
            for line in text.split(separator: "\n") {
                if let match = line.firstMatch(of: /id: (\S+)$/) { id = String(match.output.1) }
                if let match = line.firstMatch(of: /^  passage (\d+)/) { passages.append("\(id)/\(match.output.1)") }
            }
        }
        #expect(passages.count == 15)
        #expect(Set(passages).count == 15)

        let long = (1...149).map { "mot\($0)" } + ["clause", "résolutoire"] + (1...50).map { "fin\($0)" }
        try library.addRecording(transcript: TestTranscripts.make([("S1", long.joined(separator: " "))]))
        #expect(try call("search_transcripts", ["query": "clause resolutoire"], library).contains("passage 1 [0:59]"))
        // Des mots éparpillés, eux, doivent tous être dans le passage.
        #expect(try call("search_transcripts", ["query": "mot100 résolutoire"], library).hasPrefix("No match"))
    }

    @Test("Recherche : guillemets et ponctuation autour des mots, œ et apostrophes typographiques")
    func searchPunctuation() throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        try library.addRecording(transcript: TestTranscripts.make([("S1", "La clause résolutoire, ma sœur, c'est pour aujourd'hui")]))
        for query in ["\"clause résolutoire\"", "« clause résolutoire » ?", "clause, résolutoire", "soeur", "SŒUR", "aujourd‘hui", "aujourd’hui"] {
            #expect(try call("search_transcripts", ["query": query], library).contains("passage 1"), "\(query)")
        }

        // Un mot se cherche depuis son début, et garde le signe qui en fait partie.
        try library.addRecording(transcript: TestTranscripts.make([
            ("S1", "Le mariage est un acte social"), ("S1", "L'IA écrit du C#"), ("S1", "Deux budgets"), ("S1", "今日会議"),
        ]))
        func passages(_ query: String) throws -> [String] {
            try call("search_transcripts", ["query": query], library).matches(of: /passage (\d+)/).map { String($0.output.1) }
        }
        #expect(try passages("IA") == ["2"])
        #expect(try passages("C#") == ["2"])
        #expect(try passages("budget") == ["3"])
        #expect(try passages("会議") == ["4"])
        #expect(try call("search_transcripts", ["query": "« ? »"], library, isError: true).contains("at least one word"))
    }

    @Test("Enregistrement abîmé : signalé par la liste et par la recherche ; capture en cours : ignorée")
    func unreadableRecordings() throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        try library.addRecording(transcript: TestTranscripts.make([("S1", "Bonjour")]))
        let capture = library.store.rootURL.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: capture, withIntermediateDirectories: true)
        #expect(try !call("list_recordings", [:], library).contains("could not be read"))
        #expect(try call("get_transcript", ["recording_id": capture.lastPathComponent], library, isError: true).contains("No recording has this id"))

        try Data("{".utf8).write(to: capture.appending(path: "recording.json"))
        #expect(try call("list_recordings", [:], library).contains("1 recording(s) could not be read."))
        #expect(try call("search_transcripts", ["query": "bonjour"], library).contains("1 recording(s) could not be read."))
    }

    // MARK: - Sûreté

    @Test("Erreurs claires : identifiant qui n'est pas un UUID, inconnu, pas de transcription, format plus récent, date invalide")
    func errors() throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        #expect(try call("get_transcript", ["recording_id": "../../Rescue"], library, isError: true).contains("must be an id"))
        #expect(try call("get_transcript", [:], library, isError: true).contains("recording_id is required"))
        #expect(try call("get_transcript", ["recording_id": UUID().uuidString], library, isError: true).contains("No recording has this id"))
        let empty = try library.addRecording(transcript: nil)
        #expect(try call("get_transcript", ["recording_id": empty.uuidString], library, isError: true).contains("no transcript yet"))
        #expect(try call("list_recordings", ["from": "hier"], library, isError: true).contains("from must be a date"))
        #expect(try call("list_recordings", ["to": "2026-02-31"], library, isError: true).contains("a date that exists"))
        #expect(try call("search_transcripts", ["query": "a", "recordingId": empty.uuidString], library, isError: true).contains("Unknown argument recordingId"))

        var newer = TestTranscripts.make([("S1", "Bonjour")])
        newer.formatVersion = 2
        let id = try library.addRecording(transcript: newer)
        #expect(try call("get_transcript", ["recording_id": id.uuidString], library, isError: true).contains("Update Earfox"))
        #expect(try call("search_transcripts", ["query": "bonjour"], library).contains("could not be read: \(id.uuidString)"))
    }

    @Test("Aucune écriture : la bibliothèque est identique après des appels à chaque outil")
    func readOnly() throws {
        let library = TestLibrary()
        defer { library.cleanUp() }
        let id = try library.addRecording(transcript: TestTranscripts.make([("S1", "Bonjour")]))
        func snapshot() throws -> [String: Date] {
            var files: [String: Date] = [:]
            for case let url as URL in FileManager.default.enumerator(at: library.root, includingPropertiesForKeys: [.contentModificationDateKey])! {
                files[url.path] = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }
            return files
        }
        let before = try snapshot()
        _ = try call("list_recordings", [:], library)
        _ = try call("search_transcripts", ["query": "bonjour"], library)
        _ = try call("get_transcript", ["recording_id": id.uuidString], library)
        #expect(try snapshot() == before)
    }

    /// Appelle un outil et rend son texte.
    private func call(_ tool: String, _ arguments: [String: Any], _ library: TestLibrary, isError: Bool = false) throws -> String {
        let reply = try MCPProcess.run(library: library.store.rootURL, requests: [
            ["method": "tools/call", "params": ["name": tool, "arguments": arguments]],
        ])[0]
        #expect((reply["isError"] as? Bool ?? false) == isError)
        return MCPProcess.text(reply)
    }
}

/// Lance `earfox-mcp`, lui envoie des requêtes JSON-RPC et rend leurs résultats.
private enum MCPProcess {
    struct InvalidOutput: Error { var line: String }

    static func run(library: URL, handshake: Bool = true, requests: [[String: Any]]) throws -> [[String: Any]] {
        var messages: [[String: Any]] = []
        if handshake {
            messages.append(["id": "init", "method": "initialize", "params": [
                "protocolVersion": "2025-11-25", "capabilities": [String: Any](), "clientInfo": ["name": "tests", "version": "1"],
            ]])
            messages.append(["method": "notifications/initialized"])
        }
        for (index, request) in requests.enumerated() { messages.append(request.merging(["id": index]) { $1 }) }

        let process = Process()
        process.executableURL = Bundle.main.bundleURL.appending(path: "Contents/Helpers/earfox-mcp")
        process.arguments = ["--library", library.path]
        let (input, output) = (Pipe(), Pipe())
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer { process.terminate() }
        for message in messages {
            let data = try JSONSerialization.data(withJSONObject: message.merging(["jsonrpc": "2.0"]) { $1 })
            try input.fileHandleForWriting.write(contentsOf: data + Data("\n".utf8))
        }

        // L'entrée reste ouverte jusqu'à la dernière réponse, comme avec un vrai client.
        var results: [Int: [String: Any]] = [:]
        var buffer = Data()
        while results.count < requests.count {
            let chunk = output.fileHandleForReading.availableData
            guard !chunk.isEmpty else { break }
            buffer += chunk
            while let end = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<end]
                buffer = Data(buffer[buffer.index(after: end)...])
                guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      message["jsonrpc"] as? String == "2.0"
                else { throw InvalidOutput(line: String(decoding: line, as: UTF8.self)) }
                if let id = message["id"] as? Int {
                    results[id] = message["result"] as? [String: Any] ?? ["error": message["error"] ?? "?"]
                }
            }
        }
        try input.fileHandleForWriting.close()
        return try requests.indices.map { try #require(results[$0], "pas de réponse à la requête \($0)") }
    }

    /// Le texte d'un résultat d'outil.
    static func text(_ result: [String: Any]) -> String {
        (result["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
    }
}
