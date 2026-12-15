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
