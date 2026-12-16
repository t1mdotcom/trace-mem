import AVFoundation
import CoreMedia
import Speech
import Testing
@testable import TraceMem

/// Capture-style sample buffer holding a copy of `pcm`.
private func sampleBuffer(_ pcm: AVAudioPCMBuffer) throws -> CMSampleBuffer {
    var sb: CMSampleBuffer?
    let created = CMAudioSampleBufferCreateWithPacketDescriptions(
        allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
        formatDescription: pcm.format.formatDescription, sampleCount: CMItemCount(pcm.frameLength),
        presentationTimeStamp: .zero, packetDescriptions: nil, sampleBufferOut: &sb)
    #expect(created == noErr)
    let buffer = try #require(sb)
    #expect(CMSampleBufferSetDataBufferFromAudioBufferList(buffer, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                           flags: 0, bufferList: pcm.audioBufferList) == noErr)
    return buffer
}

private func sine(_ format: AVAudioFormat, frames: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    pcm.frameLength = frames
    let channels = Int(format.channelCount)
    for i in 0..<Int(frames) {
        let v = sin(Float(i) * 0.05) * 0.8
        for c in 0..<channels {
            if let f = pcm.floatChannelData { f[format.isInterleaved ? 0 : c][format.isInterleaved ? i * channels + c : i] = v }
            if let s = pcm.int16ChannelData { s[0][i * channels + c] = Int16(v * 32767) }
        }
    }
    return pcm
}

// V16 for the mic (B25): the copy out of a capture sample buffer keeps every sample, whatever layout arrives.
@Test(arguments: [
    AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false)!,
    AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44100, channels: 2, interleaved: false)!,
    AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 2, interleaved: true)!,
])
func micSampleBufferCopyPreservesSamples(format: AVAudioFormat) throws {
    let source = try sine(format, frames: 480)
    let copy = try #require(MicCapture.pcmBuffer(from: try sampleBuffer(source)))
    #expect(copy.format == format)
    #expect(copy.frameLength == 480)
    #expect(copy.firstChannelPeak > 0.7) // not silence (B2)
    #expect(copy.firstChannelSamples() == source.firstChannelSamples())
}

// V31, V41: the feed builds the analyzer's inputs itself on one contiguous timeline; capture gaps are spliced out.
@Test func analyzerFeedKeepsChunksContiguous() throws {
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false)!
    let analyzerFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    var feed = AnalyzerFeed(AnalyzerInputConverter(analyzerFormat: analyzerFormat))
    var starts: [Double] = []
    var inputs: [AnalyzerInput] = []
    for _ in 0..<3 {
        let (converted, audio) = feed.convert(try sine(format, frames: 4800)) // 0.1 s each
        starts.append(audio)
        inputs += converted
    }
    inputs += feed.flush()

    #expect(starts == [0, 0.1, 0.2])
    #expect(inputs.allSatisfy { $0.bufferFormat == analyzerFormat })
    let total = inputs.reduce(0) { $0 + $1.bufferDuration.seconds }
    #expect(abs(total - 0.3) < 0.002)
    let stamped = inputs.compactMap { $0.bufferStartTime?.seconds }
    #expect(stamped.first == 0)
    #expect(stamped == stamped.sorted())
}

private let audioTests = ProcessInfo.processInfo.environment["TRACE_MEM_AUDIO_TESTS"] == "1"

// Real microphone, opt-in (TRACE_MEM_AUDIO_TESTS=1, needs mic permission for the terminal): capture honors the
// Float32 mono settings, delivers sound (room noise is never exact zeros), stamps arrivals in order and ends its
// stream on stop.
@Test(.enabled(if: audioTests))
func realMicCaptureDeliversFloatMonoChunks() async throws {
    let mic = try #require(MicSelection.device(preferredUID: nil))
    let capture = try MicCapture(device: mic)
    capture.start()
    var chunks: [MicCapture.Chunk] = []
    for await chunk in capture.buffers {
        chunks.append(chunk)
        if chunks.count == 50 { capture.stop() } // ~0.5 s: the first buffers after start can be exact zeros
    }
    #expect(chunks.count >= 50)
    #expect(chunks.allSatisfy { $0.buffer.frameLength > 0 && $0.buffer.format.commonFormat == .pcmFormatFloat32 })
    #expect(chunks.allSatisfy { $0.buffer.format.channelCount == 1 })
    #expect(chunks.contains { $0.buffer.firstChannelPeak > 0 })
    #expect(chunks.map(\.arrival) == chunks.map(\.arrival).sorted())
}

// Real microphone, opt-in: the dictation path that trapped on macOS 27.3 (B25) records and finalizes.
// Needs the de-DE model besides mic permission.
@MainActor
@Test(.enabled(if: audioTests))
func realMicDictationRecordsAndStops() async throws {
    let dictation = Dictation(spectrum: SpectrumFeed(bandCount: 36))
    try await dictation.start(locale: Locale(identifier: "de-DE"), inputDeviceUID: nil)
    #expect(dictation.state == .recording)
    try await Task.sleep(for: .seconds(1))
    _ = try await dictation.stop()
    #expect(dictation.state == .idle)
}

// Opt-in, needs the de-DE model: speech in mic-sized chunks through `AnalyzerFeed` is recognized, i.e. the analyzer
// accepts the inputs the feed builds and their timeline.
@Test(.enabled(if: audioTests))
func analyzerFeedInputsAreRecognized() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("speech.aiff")
    let say = try Process.run(URL(fileURLWithPath: "/usr/bin/say"), arguments: ["-v", "Anna", "-o", url.path, "Das ist ein Test."])
    say.waitUntilExit()
    let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)

    let transcriber = SpeechTranscriber(locale: Locale(identifier: "de-DE"), preset: .progressiveTranscription)
    var feed = AnalyzerFeed(try await AnalyzerInputConverter.converter(compatibleWith: [transcriber]))
    let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream()
    let analyzer = SpeechAnalyzer(modules: [transcriber])
    let text = Task {
        var s = ""
        for try await r in transcriber.results where r.isFinal { s += String(r.text.characters) }
        return s
    }
    try await analyzer.start(inputSequence: stream)
    let chunkFrames = AVAudioFrameCount(file.processingFormat.sampleRate / 100) // 10 ms, like the mic
    while file.framePosition < file.length {
        let chunk = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunkFrames))
        try file.read(into: chunk)
        for input in feed.convert(chunk).inputs { cont.yield(input) }
    }
    for input in feed.flush() { cont.yield(input) }
    cont.finish()
    try await analyzer.finalizeAndFinishThroughEndOfInput()
    #expect(try await text.value.lowercased().contains("test"))
}
