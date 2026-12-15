import Foundation
import Testing
@testable import TraceMem

@Test func writerOrdersAndFlushesIncrementally() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("tm-\(UUID()).md")
    var w = try TranscriptWriter(url: url, started: Date(timeIntervalSince1970: 0))
    w.reorderWindow = 5
    try w.add(.init(start: 3, speaker: "Andere", text: "zweiter"))
    try w.add(.init(start: 1, speaker: "Ich", text: "erster"))
    try w.add(.init(start: 20, speaker: "Ich", text: "spät")) // pushes 1 and 3 out of the window
    let mid = try String(contentsOf: url, encoding: .utf8)
    #expect(mid.contains("[00:00:01] Ich: erster\n[00:00:03] Andere: zweiter\n")) // V9 incremental, V10 ordered
    #expect(!mid.contains("spät"))

    try w.finish(summary: "Kurz.", ended: Date(timeIntervalSince1970: 65))
    let final = try String(contentsOf: url, encoding: .utf8)
    #expect(final.contains("duration: 00:01:05"))
    #expect(final.contains("[00:00:20] Ich: spät"))
    #expect(final.hasSuffix("## Zusammenfassung\n\nKurz.\n"))
    #expect(w.written.map(\.start) == [1, 3, 20])
}

@Test func stampFormat() {
    #expect(TranscriptWriter.stamp(3725) == "01:02:05")
    #expect(TranscriptWriter.defaultURL(for: Date(timeIntervalSince1970: 0), in: URL(fileURLWithPath: "/x")).lastPathComponent.hasSuffix(".md"))
}

/// B9 / V23: a second meeting in the same minute gets its own file; the first one stays intact.
@Test func sameMinuteMeetingsDoNotOverwrite() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tm-\(UUID())")
    let t = Date(timeIntervalSince1970: 1_800_000_000)
    let first = TranscriptWriter.defaultURL(for: t, in: dir)
    var w = try TranscriptWriter(url: first, started: t)
    try w.add(.init(start: 1, speaker: "Ich", text: "erstes Meeting"))
    try w.finish(summary: nil, ended: t + 20)

    let second = TranscriptWriter.defaultURL(for: t + 30, in: dir)
    #expect(second != first)
    #expect(second.lastPathComponent == first.deletingPathExtension().lastPathComponent + "_2.md")
    _ = try TranscriptWriter(url: second, started: t + 30)
    #expect(try String(contentsOf: first, encoding: .utf8).contains("erstes Meeting"))
    // even a caller passing a taken name must not wipe it
    #expect(throws: (any Error).self) { _ = try TranscriptWriter(url: first, started: t + 40) }
    #expect(try String(contentsOf: first, encoding: .utf8).contains("erstes Meeting"))
}

/// V31: a long turn of "Andere" finalizes only after "Ich" said two things later on. Without the hold the window
/// (10 s by start time) would write Ich's lines first.
@Test func lateFinalizingTurnStaysBeforeLaterLines() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("tm-\(UUID()).md")
    defer { try? FileManager.default.removeItem(at: url) }
    var w = try TranscriptWriter(url: url, started: Date(timeIntervalSince1970: 0))
    try w.hold("Andere", from: 2) // volatile result: Andere talks since 2 s
    try w.add(.init(start: 14, speaker: "Ich", text: "Kurze Frage."))
    try w.add(.init(start: 26, speaker: "Ich", text: "Noch da?"))
    #expect(!(try String(contentsOf: url, encoding: .utf8)).contains("Kurze Frage")) // waits for Andere
    try w.add(.init(start: 2, speaker: "Andere", text: "Langer Monolog."))
    let text = try String(contentsOf: url, encoding: .utf8) // V9: written without finish
    #expect(text.contains("[00:00:02] Andere: Langer Monolog.\n[00:00:14] Ich: Kurze Frage.\n"))
    #expect(w.written.map(\.start) == [2, 14])
}

/// V9 beats order: a turn that never finalizes stops holding back the file after `maxHold`.
@Test func staleHoldDoesNotBlockWriting() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("tm-\(UUID()).md")
    defer { try? FileManager.default.removeItem(at: url) }
    var w = try TranscriptWriter(url: url, started: Date(timeIntervalSince1970: 0))
    try w.hold("Andere", from: 1)
    try w.add(.init(start: 50, speaker: "Ich", text: "eins"))
    #expect(w.written.isEmpty)
    try w.add(.init(start: 130, speaker: "Ich", text: "zwei"))
    #expect(w.written.map(\.start) == [50])
}
