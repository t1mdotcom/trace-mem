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
    #expect(mid.contains("[00:00:01] Ich: erster\n\n[00:00:03] Andere: zweiter\n")) // V9 incremental, V10 ordered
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
    #expect(text.contains("[00:00:02] Andere: Langer Monolog.\n\n[00:00:14] Ich: Kurze Frage.\n"))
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

// MARK: F13 / V33: local time in the frontmatter, paragraphs per speaker turn

@Test func frontmatterUsesLocalTimeWithOffsetLikeTheFileName() throws {
    let berlin = try #require(TimeZone(identifier: "Europe/Berlin"))
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tm-\(UUID())")
    defer { try? FileManager.default.removeItem(at: dir) }
    let winter = Date(timeIntervalSince1970: 1_800_000_000) // 2027-01-15T08:00:00Z
    let url = TranscriptWriter.defaultURL(for: winter, in: dir, timeZone: berlin)
    #expect(url.lastPathComponent == "2027-01-15_09-00.md")
    var w = try TranscriptWriter(url: url, started: winter, timeZone: berlin)
    #expect(try String(contentsOf: url, encoding: .utf8).hasPrefix("---\nstart: 2027-01-15T09:00:00+01:00\n---\n"))
    try w.finish(summary: nil, ended: winter + 3725)
    #expect(try String(contentsOf: url, encoding: .utf8)
        == "---\nstart: 2027-01-15T09:00:00+01:00\nend: 2027-01-15T10:02:05+01:00\nduration: 01:02:05\n---\n\n")

    let summer = Date(timeIntervalSince1970: 1_815_552_000) // 2027-07-14T08:00:00Z
    let s = try TranscriptWriter(url: TranscriptWriter.defaultURL(for: summer, in: dir, timeZone: berlin), started: summer, timeZone: berlin)
    #expect(s.url.lastPathComponent == "2027-07-14_10-00.md")
    #expect(try String(contentsOf: s.url, encoding: .utf8).contains("start: 2027-07-14T10:00:00+02:00"))
}

@Test func turnsBecomeParagraphsAlsoWhenWrittenIncrementally() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("tm-\(UUID()).md")
    defer { try? FileManager.default.removeItem(at: url) }
    var w = try TranscriptWriter(url: url, started: Date(timeIntervalSince1970: 0))
    w.reorderWindow = 1
    for (t, who, text) in [(1.0, "Ich", "Hallo."), (3, "Ich", "Kurze Frage."), (5, "Andere", "Ja?"), (9, "Ich", "Danke."), (20, "Ich", "Tschüss.")] {
        try w.add(.init(start: t, speaker: who, text: text)) // each add flushes the previous lines one by one
    }
    let expected = "[00:00:01] Ich: Hallo.\n[00:00:03] Ich: Kurze Frage.\n\n[00:00:05] Andere: Ja?\n\n[00:00:09] Ich: Danke.\n"
    #expect(try String(contentsOf: url, encoding: .utf8).hasSuffix("---\n\n" + expected))
    try w.finish(summary: nil, ended: Date(timeIntervalSince1970: 30))
    #expect(try String(contentsOf: url, encoding: .utf8).hasSuffix("---\n\n" + expected + "[00:00:20] Ich: Tschüss.\n"))
}

/// Review #6: a line that arrives after its neighbours were flushed (no hold, beyond the window) sits at the end of
/// the incremental file; the final rewrite puts it in time order (stable for equal starts).
@Test func finishedFileIsSortedByStart() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("tm-\(UUID()).md")
    defer { try? FileManager.default.removeItem(at: url) }
    var w = try TranscriptWriter(url: url, started: Date(timeIntervalSince1970: 0))
    w.reorderWindow = 1
    for (t, text) in [(1.0, "eins"), (20, "zwanzig"), (30, "dreißig"), (5, "fünf spät"), (20, "zwanzig b")] {
        try w.add(.init(start: t, speaker: "Ich", text: text))
    }
    try w.finish(summary: nil, ended: Date(timeIntervalSince1970: 40))
    let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").filter { $0.hasPrefix("[") }
    #expect(lines.map { String($0.split(separator: ": ", maxSplits: 1)[1]) } == ["eins", "fünf spät", "zwanzig", "zwanzig b", "dreißig"])
    #expect(w.written.map(\.start) == [1, 5, 20, 20, 30])
}
