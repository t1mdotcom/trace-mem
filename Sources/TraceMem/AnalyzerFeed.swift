import AVFoundation
import Speech

/// Owned PCM chunks → analyzer inputs on one contiguous timeline: each chunk starts where the previous one ended
/// (sample time at the chunk's rate), so capture gaps are spliced out; `MeetingClock` keeps the real times (V31).
/// The inputs are built here from PCM we own and go to the analyzer unread (V41).
struct AnalyzerFeed {
    private let converter: AnalyzerInputConverter
    private var sampleTime: AVAudioFramePosition = 0

    init(_ converter: AnalyzerInputConverter) { self.converter = converter }

    /// The analyzer inputs for `buffer` and its analyzer start time in seconds. A conversion error is logged and the
    /// chunk skipped; the timeline still advances, so later audio keeps its place.
    mutating func convert(_ buffer: AVAudioPCMBuffer) -> (inputs: [AnalyzerInput], audio: Double) {
        let rate = buffer.format.sampleRate
        let start = sampleTime
        sampleTime += AVAudioFramePosition(buffer.frameLength)
        do {
            return (try converter.convert(buffer, at: AVAudioTime(sampleTime: start, atRate: rate)), Double(start) / rate)
        } catch {
            Diag.error("convert: \(error)")
            return ([], Double(start) / rate)
        }
    }

    /// Audio the converter still holds (resampler tail); call once after the last chunk.
    func flush() -> [AnalyzerInput] {
        do { return try converter.flush() } catch {
            Diag.error("convert flush: \(error)")
            return []
        }
    }
}
