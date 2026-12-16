import Foundation
import Synchronization
import Testing
@testable import TraceMem

// The summary slot of the real `MeetingSession` (review #7): no mic, tap or model; the summary is a fake, the
// meeting files live in a temp folder.

@MainActor private func stoppedMeeting(_ name: String, in dir: URL) throws -> TranscriptWriter {
    var w = try TranscriptWriter(url: dir.appendingPathComponent("\(name).md"), started: Date(timeIntervalSince1970: 0))
    try w.add(.init(start: 1, speaker: "Ich", text: "Meeting \(name)"))
    try w.finish(summary: nil, ended: Date(timeIntervalSince1970: 60))
    return w
}

/// A summary still running when the next meeting starts and stops: cancelling it writes the note into its own file
/// only, and the newer meeting keeps its slot ("current"), so its summary runs on its own transcript.
@MainActor @Test func cancelledOldSummaryLeavesTheNewMeetingsSlotAlone() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tm-session-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let entered = Mutex(false)
    let session = MeetingSession(bandCount: 4) { transcript, _, _, _ in
        guard transcript.contains("Meeting A") else { return ("- Zusammenfassung B", nil) }
        let first = entered.withLock { e in defer { e = true }; return !e }
        guard first else { return ("- Zusammenfassung A", nil) } // A again: the slot was not kept for B
        while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        return (nil, .cancelled) // what Cleanup.summarize reports for a cancelled task
    }
    var settings = Settings()
    settings.provider = .apple

    let a = try stoppedMeeting("A", in: dir)
    session.keepForSummary(a, ended: Date(timeIntervalSince1970: 60), languageCode: "de")
    let runA = Task { try await session.summarize(settings: settings) }
    while !entered.withLock({ $0 }) { await Task.yield() }

    // meeting B starts (slot emptied) and stops (slot = B) while A's summary still runs
    let b = try stoppedMeeting("B", in: dir)
    session.keepForSummary(b, ended: Date(timeIntervalSince1970: 60), languageCode: "de")
    runA.cancel() // B's start cancels the old summary

    let resultA = try await runA.value
    #expect(resultA.file == a.url)
    #expect(resultA.summaryNote == "Zusammenfassung übersprungen: abgebrochen" && resultA.canRetrySummary)
    #expect(try String(contentsOf: a.url, encoding: .utf8).contains("_Zusammenfassung übersprungen: abgebrochen_"))
    #expect(try !String(contentsOf: b.url, encoding: .utf8).contains("Zusammenfassung")) // B untouched so far

    let resultB = try await session.summarize(settings: settings) // B's slot survived A's end
    #expect(resultB.file == b.url && resultB.summaryNote == nil && !resultB.canRetrySummary)
    #expect(try String(contentsOf: b.url, encoding: .utf8).contains("- Zusammenfassung B"))
    #expect(try !String(contentsOf: a.url, encoding: .utf8).contains("Zusammenfassung B"))
    await #expect(throws: (any Error).self) { try await session.summarize(settings: settings) } // B done: slot empty
}
