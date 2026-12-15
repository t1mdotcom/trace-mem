import Foundation
import Testing
@testable import TraceMem

// V31/V32: meeting times from the host clock, synthetic buffers with gaps. No audio hardware.

private let origin: UInt64 = 5_000_000_000
private func host(_ seconds: Double) -> UInt64 { origin + HostClock.ticks(seconds) }

/// System tap: 1 s of audio at 0.6 s, nothing while nobody talks, the next sentence at 5.0 s. The analyzer gets the
/// two pieces back to back, so its second result starts at audio time 1.0 s.
private func clockWithTapGap() -> MeetingClock {
    var clock = MeetingClock(origin: origin)
    var audio = 0.0
    for i in 0..<10 { audio += 0.1; clock.captured(.others, audio: audio - 0.1, duration: 0.1, at: .start(host(0.6 + 0.1 * Double(i)))) }
    for i in 0..<10 { audio += 0.1; clock.captured(.others, audio: audio - 0.1, duration: 0.1, at: .start(host(5.0 + 0.1 * Double(i)))) }
    // mic: continuous 100 ms buffers, stamped on arrival (= their last frame), no bufferStartTime
    for i in 0..<80 { clock.captured(.me, duration: 0.1, at: .end(host(0.1 * Double(i + 1)))) }
    return clock
}

@Test func tapGapDoesNotShiftLaterResults() throws {
    let clock = clockWithTapGap()
    #expect(abs(try #require(clock.meetingTime(.others, audio: 0.2)) - 0.8) < 0.001)
    // counted samples would say 1.0 s; the sentence was really spoken at 5.0 s
    #expect(abs(try #require(clock.meetingTime(.others, audio: 1.0)) - 5.0) < 0.001)
    #expect(abs(try #require(clock.meetingTime(.others, audio: 1.35)) - 5.35) < 0.001)
    #expect(abs(try #require(clock.meetingTime(.me, audio: 3.0)) - 3.0) < 0.001)
    #expect(clock.meetingTime(.others, audio: 0) != nil)
    #expect(MeetingClock(origin: origin).meetingTime(.me, audio: 1) == nil)
}

@Test func linesAcrossTheGapStayInSpokenOrder() throws { // V10
    let clock = clockWithTapGap()
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("tm-\(UUID()).md")
    defer { try? FileManager.default.removeItem(at: url) }
    var w = try TranscriptWriter(url: url, started: Date(timeIntervalSince1970: 0))
    func add(_ source: MeetingSource, audio: Double, _ text: String) throws {
        try w.add(.init(start: try #require(clock.meetingTime(source, audio: audio)), speaker: source.rawValue, text: text))
    }
    try add(.others, audio: 0.0, "Hallo zusammen.")
    try add(.me, audio: 3.0, "Hallo, ich bin da.")
    try add(.others, audio: 1.0, "Dann fangen wir an.")
    try w.finish(summary: nil, ended: Date(timeIntervalSince1970: 8))
    let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").filter { $0.hasPrefix("[") }
    #expect(lines == ["[00:00:01] Andere: Hallo zusammen.", "[00:00:03] Ich: Hallo, ich bin da.", "[00:00:05] Andere: Dann fangen wir an."])
}

@Test func micBufferStartTimesMapToCaptureTime() throws {
    var clock = MeetingClock(origin: origin)
    // capture session clock far from zero; buffers arrive 100 ms apart, each right after its last frame
    for i in 0..<30 {
        clock.captured(.me, audio: 12_345 + 0.1 * Double(i), duration: 0.1, at: .end(host(0.1 * Double(i + 1))))
    }
    #expect(abs(try #require(clock.meetingTime(.me, audio: 12_345 + 2.05)) - 2.05) < 0.001)
}

@Test func timelineMergesJitterButSplitsAtGaps() {
    var t = StreamTimeline()
    for i in 0..<50 { t.record(audio: 0.1 * Double(i), meeting: 0.1 * Double(i) + (i % 2 == 0 ? 0.02 : -0.02), duration: 0.1) }
    #expect(t.spans.count == 1)
    t.record(audio: 5.0, meeting: 9.0, duration: 0.1) // 4 s without buffers
    #expect(t.spans.count == 2)
    #expect(t.meetingTime(audio: 5.05).map { abs($0 - 9.05) < 0.001 } == true)
    #expect(t.meetingTime(audio: 2.0).map { abs($0 - 2.0) < 0.021 } == true) // off by at most the first chunk's jitter
}

// MARK: silence (V32)

@Test func silenceIsReportedWithoutAnyBuffers() {
    var m = SilenceMonitor()
    #expect(m.check(at: 29.5).isEmpty)
    #expect(m.check(at: 30) == [
        SilenceChange(source: .me, silent: true, neverHeard: true),
        SilenceChange(source: .others, silent: true, neverHeard: true),
    ])
    #expect(m.check(at: 31).isEmpty) // once
}

@Test func zerosDoNotCountAsHeardAndHearingClearsSilence() {
    var m = SilenceMonitor()
    #expect(m.observe(.others, peak: 0, at: 5) == nil) // denied system tap: exact zeros
    #expect(m.observe(.me, peak: 0.2, at: 10) == nil)
    #expect(m.check(at: 30) == [SilenceChange(source: .others, silent: true, neverHeard: true)])
    #expect(m.check(at: 40) == [SilenceChange(source: .me, silent: true, neverHeard: false)])
    #expect(m.observe(.others, peak: 0.05, at: 41) == SilenceChange(source: .others, silent: false, neverHeard: false))
    #expect(m.observe(.others, peak: 0.05, at: 42) == nil)
    #expect(m.check(at: 71).isEmpty)
    #expect(m.check(at: 72) == [SilenceChange(source: .others, silent: true, neverHeard: false)])
}

/// Review #6: a main-actor stall delays one mic buffer, the rest arrive as a burst. The mic audio has no gap, so the
/// late arrival is latency: later lines must keep their real time. A stamp earlier than predicted re-anchors.
@Test func micStallDoesNotShiftLaterLines() throws {
    var clock = MeetingClock(origin: origin)
    var arrival: [Double] = (0..<60).map { 0.1 * Double($0 + 1) }
    for i in 20..<30 { arrival[i] = 3.0 + 0.001 * Double(i - 20) } // stalled 1 s, then a burst
    for t in arrival { clock.captured(.me, duration: 0.1, at: .end(host(t))) }
    #expect(abs(try #require(clock.meetingTime(.me, audio: 2.5)) - 2.5) < 0.001)
    #expect(abs(try #require(clock.meetingTime(.me, audio: 5.0)) - 5.0) < 0.001)

    var late = MeetingClock(origin: origin) // first buffer 0.5 s late: anchored too late, then corrected downwards
    late.captured(.me, duration: 0.1, at: .end(host(0.6)))
    for i in 1..<30 { late.captured(.me, duration: 0.1, at: .end(host(0.1 * Double(i + 1)))) }
    #expect(abs(try #require(late.meetingTime(.me, audio: 2.0)) - 2.0) < 0.001)
}
