import AVFoundation
import CoreMedia

/// Microphone → owned PCM chunks, for dictation and the meeting's "Ich" source. The caller picks the device (V15).
///
/// Replaces `CaptureInputSequenceProvider` (B25): on macOS 27.3 its `AnalyzerInput`s wrap `CMReadySampleBuffer`s
/// and the deprecated `AnalyzerInput.buffer` traps on those, so samples for spectrum, meter and silence check could
/// not be read from them. Here the samples come straight from capture; `AnalyzerFeed` builds the analyzer's inputs
/// from the same chunks (V41).
final class MicCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    struct CaptureError: Error, CustomStringConvertible {
        let description: String
    }

    /// AVAudioPCMBuffer is not Sendable; the buffer is exclusively owned by the receiver after yield.
    /// `arrival`: host time the chunk reached the capture queue, i.e. about its last frame (`MeetingClock.Stamp.end`).
    struct Chunk: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
        let arrival: UInt64
    }

    /// Ends with `stop()`.
    let buffers: AsyncStream<Chunk>

    private let cont: AsyncStream<Chunk>.Continuation
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "dev.theinemann.trace-mem.mic", qos: .userInitiated)
    /// Only touched on `queue`. A full stream (pump > ~2.5 s behind) drops audio; logged once per capture, not silently.
    private var reportedDrop = false

    init(device: AVCaptureDevice) throws {
        (buffers, cont) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(256))
        super.init()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureAudioDataOutput()
        // Float32 mono whatever the device delivers: spectrum and meter read it directly, the converter resamples.
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsNonInterleaved: true,
            AVNumberOfChannelsKey: 1,
        ]
        output.setSampleBufferDelegate(self, queue: queue)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input) else { throw CaptureError(description: "Mikrofon lässt sich nicht öffnen") }
        session.addInput(input)
        guard session.canAddOutput(output) else { throw CaptureError(description: "Mikrofon liefert kein Audio") }
        session.addOutput(output)
    }

    /// Blocks until capture runs (AVCaptureSession).
    func start() { session.startRunning() }

    /// Stops capture and ends `buffers`. Safe to call more than once.
    func stop() {
        session.stopRunning()
        cont.finish()
    }

    deinit { stop() }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let arrival = HostClock.now
        guard let pcm = Self.pcmBuffer(from: sampleBuffer) else { return }
        if case .dropped = cont.yield(Chunk(buffer: pcm, arrival: arrival)), !reportedDrop {
            reportedDrop = true
            Diag.error("mic: pump > 2.5 s behind, oldest audio chunks dropped")
        }
    }

    /// Owned copy of a linear PCM sample buffer in its own format (float or integer, interleaved or not); nil for an
    /// empty or compressed buffer. V16: `frameLength` is set before copying, else the copy is silence (B2).
    static func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let desc = sampleBuffer.formatDescription,
              desc.audioStreamBasicDescription?.mFormatID == kAudioFormatLinearPCM,
              let format = AVAudioFormat(formatDescription: desc) else { return nil }
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0, let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return nil }
        pcm.frameLength = AVAudioFrameCount(frames)
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(frames),
                                                                  into: pcm.mutableAudioBufferList)
        return status == noErr ? pcm : nil
    }
}
