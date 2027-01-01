import AVFoundation
import Foundation

/// Décode n'importe quel fichier audio ou vidéo en échantillons Float mono à 16 kHz,
/// le format attendu par Whisper et la diarisation locale.
nonisolated enum AudioDecoder {
    static let sampleRate: Double = 16_000

    /// Toutes les pistes audio du fichier sont mixées en une seule.
    static func decodeMono16k(url: URL) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let tracks: [AVAssetTrack]
        do {
            tracks = try await asset.loadTracks(withMediaType: .audio)
        } catch {
            throw TranscriptionError.audioUnreadable(error.localizedDescription)
        }
        guard !tracks.isEmpty else {
            throw TranscriptionError.audioUnreadable(String(localized: "le fichier ne contient pas de piste audio."))
        }
        let duration = (try? await asset.load(.duration).seconds) ?? 0

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw TranscriptionError.audioUnreadable(error.localizedDescription)
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw TranscriptionError.audioUnreadable(String(localized: "format audio non pris en charge."))
        }
        reader.add(output)
        guard reader.startReading() else {
            throw TranscriptionError.audioUnreadable(reader.error?.localizedDescription ?? "AVAssetReader")
        }

        var samples: [Float] = []
        if duration.isFinite, duration > 0 {
            samples.reserveCapacity(Int(duration * sampleRate) + Int(sampleRate))
        }

        while let buffer = output.copyNextSampleBuffer() {
            if Task.isCancelled {
                reader.cancelReading()
                throw CancellationError()
            }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            let count = length / MemoryLayout<Float>.size
            guard count > 0 else { continue }
            let start = samples.count
            samples.append(contentsOf: repeatElement(0, count: count))
            let status = samples.withUnsafeMutableBufferPointer { pointer in
                CMBlockBufferCopyDataBytes(
                    block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size,
                    destination: pointer.baseAddress! + start
                )
            }
            if status != kCMBlockBufferNoErr {
                samples.removeLast(count)
            }
        }

        if reader.status == .failed {
            throw TranscriptionError.audioUnreadable(reader.error?.localizedDescription ?? "AVAssetReader")
        }
        return samples
    }
}
