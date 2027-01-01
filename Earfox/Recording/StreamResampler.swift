import AVFoundation
import Foundation

/// Rééchantillonne un flux mono Float32 bloc par bloc (AVAudioConverter), en gardant l'état du filtre d'un bloc
/// à l'autre. À la même fréquence, recopie simplement. Non thread-safe : un seul appelant à la fois.
nonisolated final class StreamResampler {
    let inputRate: Double
    let outputRate: Double
    private let converter: AVAudioConverter?
    private let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private var inputBuffer: AVAudioPCMBuffer
    private var outputBuffer: AVAudioPCMBuffer

    init(inputRate: Double, outputRate: Double) throws {
        guard inputRate > 0, outputRate > 0,
              let inputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputRate, channels: 1, interleaved: false),
              let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: outputRate, channels: 1, interleaved: false)
        else {
            throw RecordingError.writeFailed(String(localized: "fréquence d'échantillonnage invalide (\(inputRate) Hz)"))
        }
        self.inputRate = inputRate
        self.outputRate = outputRate
        self.inputFormat = inputFormat
        self.outputFormat = outputFormat
        if abs(inputRate - outputRate) < 0.000_001 {
            converter = nil
        } else {
            guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
                throw RecordingError.writeFailed(String(localized: "conversion \(Int(inputRate)) Hz → \(Int(outputRate)) Hz impossible"))
            }
            converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            self.converter = converter
        }
        inputBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: 4096)!
        outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 4096)!
    }

    var isPassthrough: Bool { converter == nil }

    /// Convertit `samples` et passe le résultat à `output` (éventuellement en plusieurs morceaux, ou pas du tout :
    /// le convertisseur garde quelques échantillons pour le bloc suivant).
    func process(_ samples: UnsafeBufferPointer<Float>, output: (UnsafeBufferPointer<Float>) throws -> Void) throws {
        guard !samples.isEmpty else { return }
        guard let converter else {
            try output(samples)
            return
        }
        let count = samples.count
        if inputBuffer.frameCapacity < AVAudioFrameCount(count) {
            inputBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(count))!
        }
        inputBuffer.floatChannelData![0].update(from: samples.baseAddress!, count: count)
        inputBuffer.frameLength = AVAudioFrameCount(count)
        let needed = AVAudioFrameCount(Double(count) * outputRate / inputRate) + 1024
        if outputBuffer.frameCapacity < needed {
            outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: needed)!
        }
        var supplied = false
        let source = inputBuffer
        try run(converter, output: output) { outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return source
        }
    }

    /// Fin du flux : rend les derniers échantillons gardés par le filtre. Le rééchantillonneur repart ensuite à zéro.
    func finish(output: (UnsafeBufferPointer<Float>) throws -> Void) throws {
        guard let converter else { return }
        try run(converter, output: output) { outStatus in
            outStatus.pointee = .endOfStream
            return nil
        }
        converter.reset()
    }

    private func run(
        _ converter: AVAudioConverter,
        output: (UnsafeBufferPointer<Float>) throws -> Void,
        input: (UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer?
    ) throws {
        while true {
            outputBuffer.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: outputBuffer, error: &error) { _, outStatus in input(outStatus) }
            if status == .error {
                throw RecordingError.writeFailed(error?.localizedDescription ?? "AVAudioConverter")
            }
            let produced = Int(outputBuffer.frameLength)
            if produced > 0 {
                try output(UnsafeBufferPointer(start: outputBuffer.floatChannelData![0], count: produced))
            }
            // .haveData : tampon de sortie plein, il en reste peut-être. Sinon (.inputRanDry, .endOfStream) : fini.
            if status != .haveData || produced == 0 { return }
        }
    }
}
