import Accelerate
import AVFoundation

extension SpectrumFeed {
    /// Reads the first channel of a PCM buffer (float or 16-bit, interleaved or not). Only reads; the buffer
    /// still goes to the transcriber unchanged (V1, V27).
    func ingest(_ buffer: AVAudioPCMBuffer) {
        let count = Int(buffer.frameLength)
        guard count > 0 else { return }
        let format = buffer.format
        let stride = format.isInterleaved ? Int(format.channelCount) : 1
        if let data = buffer.floatChannelData, stride == 1 {
            ingest(UnsafeBufferPointer(start: data[0], count: count), sampleRate: format.sampleRate)
        } else if let data = buffer.floatChannelData {
            ingest(count: count, sampleRate: format.sampleRate) { out in
                for i in 0..<count { out[i] = data[0][i * stride] }
            }
        } else if let data = buffer.int16ChannelData {
            ingest(count: count, sampleRate: format.sampleRate) { out in
                for i in 0..<count { out[i] = Float(data[0][i * stride]) / 32768 }
            }
        }
    }
}

/// `AnalyzerInput.buffer` is deprecated in macOS 27 without a replacement that exposes samples; reading it
/// through this protocol keeps the one place that needs it explicit. If Apple removes the property the build
/// breaks here: remove this protocol and the `spectrum.ingest` call in `Dictation`'s pump (or move to the new API).
protocol PCMBufferCarrier {
    var buffer: AVAudioPCMBuffer { get }
}

extension AVAudioPCMBuffer {
    /// Largest absolute sample of the first channel (interleaved: of all channels), float or 16-bit; 0 otherwise.
    var firstChannelPeak: Float {
        let count = Int(frameLength)
        guard count > 0 else { return 0 }
        let stride = format.isInterleaved ? Int(format.channelCount) : 1
        if let data = floatChannelData {
            return vDSP.maximumMagnitude(UnsafeBufferPointer(start: data[0], count: count * stride))
        }
        if let data = int16ChannelData {
            var peak: Int16 = 0
            for i in Swift.stride(from: 0, to: count * stride, by: stride) { peak = max(peak, data[0][i] == .min ? .max : abs(data[0][i])) }
            return Float(peak) / 32768
        }
        return 0
    }
}

extension AVAudioPCMBuffer {
    /// Copy of the first channel as float (float or 16-bit, interleaved or not); nil for other formats. Only reads.
    func firstChannelSamples() -> [Float]? {
        let count = Int(frameLength)
        guard count > 0 else { return nil }
        let stride = format.isInterleaved ? Int(format.channelCount) : 1
        if let data = floatChannelData {
            if stride == 1 { return Array(UnsafeBufferPointer(start: data[0], count: count)) }
            return (0..<count).map { data[0][$0 * stride] }
        }
        if let data = int16ChannelData {
            return (0..<count).map { Float(data[0][$0 * stride]) / 32768 }
        }
        return nil
    }
}
