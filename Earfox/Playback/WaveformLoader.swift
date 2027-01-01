import AVFoundation
import Foundation

/// Calcule la forme d'onde d'un fichier audio ou vidéo, hors du thread principal.
nonisolated enum WaveformLoader {
    /// `count` valeurs entre 0 et 1 (énergie RMS par tranche, normalisée). Vide si le fichier est illisible.
    static func peaks(of url: URL, count: Int) async -> [Float] {
        let task = Task.detached(priority: .utility) {
            (try? await compute(url: url, count: count)) ?? []
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Comme `peaks(of:count:)`, avec un cache `waveform.json` à côté de l'audio.
    /// Le cache est réutilisé tant que l'audio n'a pas changé (même taille, même date de modification).
    @concurrent
    static func cachedPeaks(of url: URL, count: Int) async -> [Float] {
        let cacheURL = url.deletingLastPathComponent().appending(path: "waveform.json")
        let signature = AudioSignature(url: url)
        if let signature,
           let data = try? Data(contentsOf: cacheURL),
           let cache = try? JSONDecoder().decode(WaveformCache.self, from: data),
           cache.matches(signature, count: count) {
            return cache.peaks
        }
        let computed = await peaks(of: url, count: count)
        if let signature, !computed.isEmpty, !Task.isCancelled {
            let cache = WaveformCache(count: count, signature: signature, peaks: computed)
            if let data = try? JSONEncoder().encode(cache) {
                try? data.write(to: cacheURL, options: .atomic)
            }
        }
        return computed
    }

    /// Taille et date de modification de l'audio, pour savoir si le cache est encore valable.
    private struct AudioSignature: Codable, Equatable {
        var size: Int64
        var modified: Double

        init?(url: URL) {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = values.fileSize,
                  let modified = values.contentModificationDate
            else { return nil }
            self.size = Int64(size)
            self.modified = modified.timeIntervalSince1970
        }
    }

    private struct WaveformCache: Codable {
        var version = 1
        var count: Int
        var signature: AudioSignature
        var peaks: [Float]

        func matches(_ other: AudioSignature, count: Int) -> Bool {
            version == 1 && self.count == count && signature == other && peaks.count == count
        }
    }

    private static func compute(url: URL, count: Int) async throws -> [Float] {
        guard count > 0 else { return [] }
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { return [] }
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { return [] }

        // 16 kHz : AVAssetReader lève une exception Objective-C (plantage) sous 8 kHz ;
        // c'est aussi la fréquence déjà utilisée par AudioDecoder pour la transcription.
        let sampleRate = 16_000.0
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: sampleRate,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return [] }
        reader.add(output)
        guard reader.startReading() else { return [] }

        let totalSamples = max(1, Int(duration * sampleRate))
        let samplesPerBin = max(1, totalSamples / count)
        var sums = [Double](repeating: 0, count: count)
        var counts = [Int](repeating: 0, count: count)
        var sampleIndex = 0
        var scratch: [Float] = []

        while let buffer = output.copyNextSampleBuffer() {
            if Task.isCancelled {
                reader.cancelReading()
                throw CancellationError()
            }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            let sampleCount = length / MemoryLayout<Float>.size
            guard sampleCount > 0 else { continue }
            if scratch.count < sampleCount { scratch = [Float](repeating: 0, count: sampleCount) }
            let status = scratch.withUnsafeMutableBytes { raw in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
            }
            guard status == kCMBlockBufferNoErr else { continue }
            for i in 0..<sampleCount {
                let bin = min(count - 1, sampleIndex / samplesPerBin)
                let value = Double(scratch[i])
                sums[bin] += value * value
                counts[bin] += 1
                sampleIndex += 1
            }
        }

        var peaks = (0..<count).map { counts[$0] > 0 ? Float((sums[$0] / Double(counts[$0])).squareRoot()) : 0 }
        let maximum = peaks.max() ?? 0
        guard maximum > 0 else { return peaks }
        // Courbe douce pour que les passages calmes restent visibles.
        for i in peaks.indices {
            peaks[i] = powf(peaks[i] / maximum, 0.7)
        }
        return peaks
    }
}
