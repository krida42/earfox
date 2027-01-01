import Foundation

/// Écrit un fichier CAF mono 16 bits au fur et à mesure, lisible même si l'app plante en cours de route.
///
/// L'en-tête est écrit d'emblée avec une taille de données « inconnue » (-1), que le format CAF prévoit
/// précisément pour les enregistrements en cours : les données vont alors jusqu'à la fin du fichier.
/// Chaque bloc est écrit directement dans le fichier (pas de tampon en mémoire) : après un plantage, tout ce qui
/// a été écrit est sur le disque. `finish()` inscrit la taille réelle.
nonisolated final class CAFWriter {
    /// En-tête de fichier (8) + bloc 'desc' (12 + 32) + en-tête du bloc 'data' (12) + compteur d'éditions (4).
    static let headerSize = 68
    /// Position de la taille du bloc 'data' dans l'en-tête.
    static let dataSizeOffset: UInt64 = 56
    static let bytesPerFrame = 2

    /// L'en-tête n'est pas celui d'une capture Earfox : le fichier ne sera jamais finalisé.
    nonisolated struct DamagedHeader: Error, Equatable {
        let fileName: String
    }

    let url: URL
    let sampleRate: Double
    private let handle: FileHandle
    private(set) var frameCount = 0
    private var isClosed = false

    init(url: URL, sampleRate: Double) throws {
        self.url = url
        self.sampleRate = sampleRate
        guard FileManager.default.createFile(atPath: url.path, contents: Self.header(sampleRate: sampleRate, dataSize: -1)) else {
            throw RecordingError.writeFailed(String(localized: "impossible de créer \(url.lastPathComponent)"))
        }
        handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
    }

    deinit {
        if !isClosed { try? handle.close() }
    }

    /// Ajoute des échantillons (little-endian, comme l'en-tête l'annonce).
    func append(_ samples: UnsafeBufferPointer<Int16>) throws {
        guard !samples.isEmpty, let base = samples.baseAddress else { return }
        let data = Data(bytes: base, count: samples.count * Self.bytesPerFrame)
        try handle.write(contentsOf: data)
        frameCount += samples.count
    }

    /// Inscrit la taille réelle des données et ferme le fichier.
    func finish() throws {
        guard !isClosed else { return }
        isClosed = true
        defer { try? handle.close() }
        try handle.seek(toOffset: Self.dataSizeOffset)
        try handle.write(contentsOf: Self.bigEndian(Int64(4 + frameCount * Self.bytesPerFrame)))
        try handle.synchronize()
    }

    /// Ferme sans toucher à l'en-tête (abandon).
    func close() {
        guard !isClosed else { return }
        isClosed = true
        try? handle.close()
    }

    // MARK: - Réparation après un plantage

    /// Réécrit la taille des données d'après la longueur du fichier, après avoir retiré un éventuel
    /// échantillon coupé en deux. Renvoie le nombre d'échantillons. Lève `DamagedHeader`, sans rien changer, si le
    /// fichier n'est pas un CAF écrit par `CAFWriter`.
    @discardableResult
    static func repair(url: URL) throws -> Int {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let header = try handle.read(upToCount: headerSize) ?? Data()
        guard header.count == headerSize,
              header.prefix(4) == Data("caff".utf8),
              header[header.startIndex + 52..<header.startIndex + 56] == Data("data".utf8)
        else {
            throw DamagedHeader(fileName: url.lastPathComponent)
        }
        let length = Int(try handle.seekToEnd())
        let dataBytes = max(0, length - headerSize)
        let whole = dataBytes - dataBytes % bytesPerFrame
        if whole != dataBytes {
            try handle.truncate(atOffset: UInt64(headerSize + whole))
        }
        try handle.seek(toOffset: dataSizeOffset)
        try handle.write(contentsOf: bigEndian(Int64(4 + whole)))
        return whole / bytesPerFrame
    }

    // MARK: - Format

    /// En-tête CAF : 'caff', bloc 'desc' (PCM linéaire 16 bits entier little-endian, mono) puis début du bloc 'data'.
    static func header(sampleRate: Double, dataSize: Int64) -> Data {
        var data = Data()
        data.append(contentsOf: Array("caff".utf8))
        data.append(bigEndian(UInt16(1)))           // version
        data.append(bigEndian(UInt16(0)))           // drapeaux
        data.append(contentsOf: Array("desc".utf8))
        data.append(bigEndian(Int64(32)))
        data.append(bigEndian(sampleRate.bitPattern))
        data.append(contentsOf: Array("lpcm".utf8))
        data.append(bigEndian(UInt32(2)))           // kCAFLinearPCMFormatFlagIsLittleEndian, entiers
        data.append(bigEndian(UInt32(bytesPerFrame)))  // octets par paquet
        data.append(bigEndian(UInt32(1)))           // échantillons par paquet
        data.append(bigEndian(UInt32(1)))           // canaux
        data.append(bigEndian(UInt32(16)))          // bits par canal
        data.append(contentsOf: Array("data".utf8))
        data.append(bigEndian(dataSize))
        data.append(bigEndian(UInt32(0)))           // compteur d'éditions
        return data
    }

    private static func bigEndian<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}
