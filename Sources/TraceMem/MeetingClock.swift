import Darwin

// Pure timing logic of a meeting (V10, V31, V32). No AVFoundation; tested with synthetic chunks and gaps.

/// The two meeting sources; `rawValue` is the speaker label in the file.
enum MeetingSource: String, CaseIterable, Sendable {
    case me = "Ich"
    case others = "Andere"
}

/// `mach_absolute_time` ticks ↔ seconds. Same clock as `AudioTimeStamp.mHostTime`.
enum HostClock {
    private static let scale: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom) / 1e9
    }()

    static var now: UInt64 { mach_absolute_time() }

    /// Seconds from `start` to `end` (negative if `end` is earlier).
    static func seconds(from start: UInt64, to end: UInt64) -> Double {
        end >= start ? Double(end - start) * scale : -Double(start - end) * scale
    }

    static func ticks(_ seconds: Double) -> UInt64 { UInt64(max(0, seconds) / scale) }
}

/// Maps one stream's analyzer audio time to meeting time. The analyzer sees contiguous audio; the spans remember
/// when each piece was really captured, so a gap (no buffers) between two pieces does not shift the later one.
struct StreamTimeline: Sendable {
    struct Span: Equatable, Sendable {
        var audio: Double
        var meeting: Double
        var duration: Double
    }

    /// A chunk continuing the last span is merged into it while its real start stays this close to the prediction.
    var drift: Double = 0.25
    private(set) var spans: [Span] = []

    /// Audio `[audio, audio + duration)` of this stream was captured at meeting time `meeting`.
    /// `lateIsLatency`: the stamp is an arrival time (mic), so for contiguous audio a later-than-predicted stamp is
    /// delivery delay (e.g. a main-actor stall), never a pause: only an earlier stamp re-anchors the span.
    mutating func record(audio: Double, meeting: Double, duration: Double, lateIsLatency: Bool = false) {
        if let last = spans.last, abs(audio - (last.audio + last.duration)) < 0.005 {
            let offset = meeting - (last.meeting + last.duration)
            if offset >= -drift, lateIsLatency || offset <= drift {
                spans[spans.count - 1].duration = audio + duration - last.audio
                return
            }
        }
        spans.append(Span(audio: audio, meeting: meeting, duration: duration))
    }

    /// Meeting time of an analyzer audio time; before the first span it extrapolates from it.
    func meetingTime(audio t: Double) -> Double? {
        guard let first = spans.first else { return nil }
        guard t >= first.audio else { return first.meeting + (t - first.audio) }
        var lo = 0, hi = spans.count - 1 // last span with audio ≤ t
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if spans[mid].audio <= t { lo = mid } else { hi = mid - 1 }
        }
        let s = spans[lo]
        return s.meeting + (t - s.audio)
    }
}

/// Host clock of one meeting: when it started and where each source's audio really happened (V31).
struct MeetingClock: Sendable {
    /// Host time the buffer refers to: its first frame (system tap) or its arrival, i.e. its last frame (mic).
    enum Stamp: Sendable {
        case start(UInt64)
        case end(UInt64)
    }

    let origin: UInt64
    private var timelines: [MeetingSource: StreamTimeline] = [:]
    private var nextAudio: [MeetingSource: Double] = [:]

    init(origin: UInt64) { self.origin = origin }

    /// Seconds since the meeting started.
    func seconds(at host: UInt64) -> Double { HostClock.seconds(from: origin, to: host) }

    /// One buffer of `source` went to the analyzer. `audio` = its analyzer start time; nil = right after the previous
    /// one (contiguous input). Returns the analyzer start time used.
    @discardableResult
    mutating func captured(_ source: MeetingSource, audio: Double? = nil, duration: Double, at stamp: Stamp) -> Double {
        let a = audio ?? nextAudio[source] ?? 0
        var latency = false
        let meeting: Double
        switch stamp {
        case .start(let host): meeting = seconds(at: host)
        case .end(let host): meeting = seconds(at: host) - duration; latency = true
        }
        timelines[source, default: StreamTimeline()].record(audio: a, meeting: meeting, duration: duration, lateIsLatency: latency)
        nextAudio[source] = a + duration
        return a
    }

    /// Meeting time of a result at analyzer time `audio`; nil before any audio of that source.
    func meetingTime(_ source: MeetingSource, audio: Double) -> Double? {
        timelines[source]?.meetingTime(audio: audio)
    }
}

/// A source turned silent (nothing heard for `SilenceMonitor.threshold`) or was heard again.
struct SilenceChange: Equatable, Sendable {
    var source: MeetingSource
    var silent: Bool
    /// Nothing heard since the meeting started (system audio: permission likely missing).
    var neverHeard: Bool
}

/// Per source: when audio above the noise floor was last heard. Checked on the host clock, so a source that delivers
/// no buffers at all still turns silent (V32).
struct SilenceMonitor: Sendable {
    /// Peak above this counts as heard (about −80 dBFS; a denied system tap delivers exact zeros).
    static let floor: Float = 1e-4
    var threshold: Double = 30
    private var lastHeard: [MeetingSource: Double] = [:]
    private var reported: Set<MeetingSource> = []

    /// Peak of a buffer captured at meeting time `t`. Returns a change when a silent source is heard again.
    mutating func observe(_ source: MeetingSource, peak: Float, at t: Double) -> SilenceChange? {
        guard peak >= Self.floor else { return nil }
        lastHeard[source] = max(t, lastHeard[source] ?? t)
        guard reported.remove(source) != nil else { return nil }
        return SilenceChange(source: source, silent: false, neverHeard: false)
    }

    /// Sources that just crossed the threshold at meeting time `t` (each reported once until heard again).
    mutating func check(at t: Double) -> [SilenceChange] {
        var changes: [SilenceChange] = []
        for source in MeetingSource.allCases where !reported.contains(source) {
            let since = lastHeard[source] ?? 0
            guard t - since >= threshold else { continue }
            reported.insert(source)
            changes.append(SilenceChange(source: source, silent: true, neverHeard: lastHeard[source] == nil))
        }
        return changes
    }
}
