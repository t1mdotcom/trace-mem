import AVFoundation
import os

/// Spectrum of one meeting source for the meeting panel, computed off the main actor (V34): the input pump only
/// copies the first channel and hands it over without waiting; `SpectrumWorker` runs the FFT; the panel's display
/// link reads paced frames through a lock. Exists only while a meeting runs (V27).
final class MeetingMeter: Sendable {
    struct Block: Sendable {
        let samples: [Float]
        let sampleRate: Double
    }

    private let input: AsyncStream<Block>.Continuation
    private let pacer: OSAllocatedUnfairLock<SpectrumPacer>

    init(bandCount: Int) {
        // a stalled worker drops old audio instead of piling it up; the display shows the newest anyway
        let (stream, input) = AsyncStream<Block>.makeStream(bufferingPolicy: .bufferingNewest(16))
        let pacer = OSAllocatedUnfairLock(initialState: SpectrumPacer(bandCount: bandCount))
        self.input = input
        self.pacer = pacer
        let worker = SpectrumWorker(bandCount: bandCount, pacer: pacer)
        Task.detached(priority: .utility) { await worker.run(stream) } // ends with the stream
    }

    deinit { input.finish() }

    /// Reads the buffer (V1: the transcriber gets it unchanged) and returns at once.
    func ingest(_ buffer: AVAudioPCMBuffer) {
        guard let samples = buffer.firstChannelSamples() else { return }
        input.yield(Block(samples: samples, sampleRate: buffer.format.sampleRate))
    }

    /// Band levels to show at monotonic time `now`; zeros once no audio came for a few hops.
    func levels(at now: Double) -> [Float] { pacer.withLock { $0.levels(at: now) } }

    /// No more audio: the worker ends, no FFT after the meeting.
    func finish() { input.finish() }
}

/// Runs the FFT for one `MeetingMeter`, serially and away from the main actor.
actor SpectrumWorker {
    private let bandCount: Int
    private let pacer: OSAllocatedUnfairLock<SpectrumPacer>
    private var analyzer: SpectrumAnalyzer?

    init(bandCount: Int, pacer: OSAllocatedUnfairLock<SpectrumPacer>) {
        self.bandCount = bandCount
        self.pacer = pacer
    }

    func run(_ blocks: AsyncStream<MeetingMeter.Block>) async {
        for await block in blocks { process(block) }
    }

    private func process(_ block: MeetingMeter.Block) {
        if analyzer?.sampleRate != block.sampleRate {
            let a = SpectrumAnalyzer(bandCount: bandCount, sampleRate: block.sampleRate)
            analyzer = a
            let hop = Double(a.hopSize) / block.sampleRate
            pacer.withLock { $0.hopDuration = hop }
        }
        let pacer = pacer
        block.samples.withUnsafeBufferPointer { samples in
            analyzer!.push(samples) { frame in pacer.withLock { $0.push(frame) } }
        }
    }
}
