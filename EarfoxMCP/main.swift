import Foundation
import MCP

// `earfox-mcp` : serveur MCP en lecture seule sur la bibliothèque d'Earfox, pour n'importe quel client MCP.
// Transport stdio : seuls les messages MCP vont sur la sortie standard, le reste sur la sortie d'erreur.
// Aucun accès réseau, aucune écriture, aucune lecture du Trousseau.

let usage = """
earfox-mcp: read-only MCP server (stdio) for your Earfox recordings and transcripts.

Usage: earfox-mcp [--library <folder>]

  --library <folder>  Library to read. Default: $EARFOX_LIBRARY, else
                      ~/Library/Application Support/Earfox/Library
  --version           Print the version.
  --help              Print this help.
"""

let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
var libraryPath = ProcessInfo.processInfo.environment["EARFOX_LIBRARY"] ?? ""

var arguments = CommandLine.arguments.dropFirst()
while let argument = arguments.popFirst() {
    switch argument {
    case "--library":
        guard let path = arguments.popFirst(), !path.isEmpty else { fail("--library needs a folder.", status: 2) }
        libraryPath = path
    case "--version":
        print(version)
        exit(0)
    case "--help", "-h":
        print(usage)
        exit(0)
    default:
        fail("Unknown argument: \(argument)\n\n\(usage)", status: 2)
    }
}

let root = libraryPath.isEmpty
    ? URL.applicationSupportDirectory.appending(path: "Earfox/Library", directoryHint: .isDirectory)
    : URL(filePath: (libraryPath as NSString).expandingTildeInPath, directoryHint: .isDirectory)

let server = Server(name: "earfox", version: version)
await TranscriptTools(library: LibraryReader(rootURL: root)).register(on: server)
do {
    try await server.start(transport: StdioTransport())
    // Rend la main quand le client ferme l'entrée standard.
    try await server.waitUntilFinished()
} catch {
    fail("\(error)", status: 1)
}

func fail(_ message: String, status: Int32) -> Never {
    FileHandle.standardError.write(Data("earfox-mcp: \(message)\n".utf8))
    exit(status)
}
