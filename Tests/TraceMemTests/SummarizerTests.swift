import Foundation
import Synchronization
import Testing
@testable import TraceMem

/// Synthetic meeting: numbered lines, no real content.
private func transcript(lines: Int) -> String {
    (0..<lines).map { i in
        String(format: "[%02d:%02d:%02d] %@: Satz Nummer %d über das Projekt und die nächsten Schritte im Team.",
               i / 3600, i / 60 % 60, i % 60, i % 3 == 0 ? "Ich" : "Andere", i)
    }.joined(separator: "\n")
}

/// Records model calls; answers with a short note naming the input's first line.
private final class FakeModel: Sendable {
    let calls = Mutex<[(instructions: String, input: String)]>([])
    let progress = Mutex<[SummaryProgress]>([])
    /// Inputs longer than this throw `tooLong` (the real context window).
    let contextChars: Int

    init(contextChars: Int = .max) { self.contextChars = contextChars }

    func generate(_ instructions: String, _ input: String) throws -> String {
        calls.withLock { $0.append((instructions, input)) }
        if input.count > contextChars { throw Cleanup.Failure.tooLong }
        return "- Notiz zu \(input.prefix(12))"
    }
}

private func run(_ text: String, maxChars: Int, model: FakeModel, language: String? = "de") async throws -> String {
    try await MapReduceSummarizer(maxChars: maxChars, prompts: SummaryPrompts(languageCode: language))
        .run(text, progress: { p in model.progress.withLock { $0.append(p) } }, generate: { try model.generate($0, $1) })
}

@Test func chunksKeepOrderAndLinesAndStayWithinTheLimit() {
    let text = transcript(lines: 300)
    let chunks = TranscriptChunker.chunks(text, maxChars: 2_000)
    #expect(chunks.count > 1)
    #expect(chunks.allSatisfy { $0.count <= 2_000 })
    #expect(chunks.joined(separator: "\n") == text) // nothing lost, nothing reordered, lines whole
}

@Test func chunkBoundaries() {
    let exact = String(repeating: "a", count: 10)
    #expect(TranscriptChunker.chunks(exact, maxChars: 10) == [exact]) // exactly the limit: one chunk
    #expect(TranscriptChunker.chunks("aaaa\nbbbbb", maxChars: 9) == ["aaaa", "bbbbb"]) // one over: split at the line
    #expect(TranscriptChunker.chunks("", maxChars: 5).isEmpty)
    // a single line longer than the limit is cut at spaces, a single long word hard
    #expect(TranscriptChunker.chunks("eins zwei drei vier", maxChars: 10) == ["eins zwei", "drei vier"])
    #expect(TranscriptChunker.chunks("abcdefghijkl", maxChars: 5) == ["abcde", "fghij", "kl"])
}

@Test func shortTranscriptIsOneRequestWithTheFinalPrompt() async throws {
    let model = FakeModel()
    let text = transcript(lines: 10)
    _ = try await run(text, maxChars: 6_000, model: model)
    let calls = model.calls.withLock { $0 }
    #expect(calls.count == 1)
    #expect(calls[0].input == text)
    #expect(calls[0].instructions == SummaryPrompts(languageCode: "de").final(fromParts: false))
    #expect(model.progress.withLock { $0 } == [.whole])
}

/// Almost 1000 lines (the real meeting that failed had 946) with the Apple budget: map in order, then reduce.
@Test func longMeetingIsMappedInOrderThenReduced() async throws {
    let model = FakeModel(contextChars: 6_500)
    let text = transcript(lines: 980)
    let out = try await run(text, maxChars: 6_000, model: model)
    let calls = model.calls.withLock { $0 }
    let chunks = TranscriptChunker.chunks(text, maxChars: 6_000)
    #expect(chunks.count > 10)
    // map: one call per chunk, in transcript order, each with "Teil i von n"
    for (i, chunk) in chunks.enumerated() {
        #expect(calls[i].input == chunk)
        #expect(calls[i].instructions.contains("Teil \(i + 1) von \(chunks.count)"))
    }
    // reduce: the final call gets every partial note in order, labeled
    let final = try #require(calls.last)
    #expect(final.instructions == SummaryPrompts(languageCode: "de").final(fromParts: true))
    #expect(final.input.hasPrefix("### Teil 1\n- Notiz zu [00:00:00]"))
    #expect(final.input.contains("### Teil \(chunks.count)\n"))
    #expect(calls.allSatisfy { $0.input.count <= 6_500 })
    #expect(out.hasPrefix("- Notiz zu"))
    let progress = model.progress.withLock { $0 }
    #expect(progress == (1...chunks.count).map { .part($0, of: chunks.count) } + [.merging])
}

/// Partial notes that together exceed the budget are merged in rounds of ≥ 2 until one final call fits.
@Test func reduceMergesInRoundsWhenNotesAreTooLongTogether() async throws {
    let model = FakeModel()
    let text = transcript(lines: 400)
    _ = try await run(text, maxChars: 200, model: model) // notes ~35 chars each, 5 fit per merge
    let calls = model.calls.withLock { $0 }
    let mergePrompt = SummaryPrompts(languageCode: "de").merge
    #expect(calls.contains { $0.instructions == mergePrompt })
    #expect(calls.last?.instructions == SummaryPrompts(languageCode: "de").final(fromParts: true))
    #expect(calls.allSatisfy { $0.input.count <= 200 })
}

/// The char budget is an estimate; a context overflow splits that piece instead of failing the summary.
@Test func contextOverflowSplitsTheInput() async throws {
    let model = FakeModel(contextChars: 1_500)
    let text = transcript(lines: 40) // ~3400 chars: one request by budget, too long for the model
    _ = try await run(text, maxChars: 6_000, model: model)
    let calls = model.calls.withLock { $0 }
    #expect(calls.first?.input == text) // tried whole first
    // the parts the model accepted cover the whole transcript, in order
    let answeredParts = calls.filter { $0.instructions.contains("Teil ") && $0.input.count <= 1_500 }
    #expect(answeredParts.map(\.input).joined(separator: "\n") == text)
    #expect(calls.last?.instructions == SummaryPrompts(languageCode: "de").final(fromParts: true))
}

@Test func promptsFollowTheMeetingLanguage() {
    #expect(SummaryPrompts(languageCode: "de").final(fromParts: false).contains("Gib auf Deutsch aus"))
    #expect(SummaryPrompts(languageCode: nil).part(1, of: 2).contains("Teil 1 von 2"))
    let en = SummaryPrompts(languageCode: "en")
    #expect(en.final(fromParts: false).contains("Write in English."))
    #expect(!en.final(fromParts: false).contains("Deutsch"))
    #expect(en.label(3) == "Part 3")
    #expect(SummaryPrompts(languageCode: "fr").merge.contains("Write in French."))
}

@Test func emptyAnswersEverywhereAreAFailure() async {
    let gen: @Sendable (String, String) async throws -> String = { _, _ in "  " }
    await #expect(throws: Cleanup.Failure.implausible) {
        try await MapReduceSummarizer(maxChars: 100, prompts: SummaryPrompts(languageCode: "de"))
            .run(transcript(lines: 20), progress: { _ in }, generate: gen)
    }
}

/// Each request has its own timeout, so many parts could run for many minutes: the whole run has a limit too (review #7).
@Test func wholeSummaryStopsAtTheTotalLimit() async {
    let calls = Mutex(0)
    let slow: @Sendable (String, String) async throws -> String = { _, _ in
        calls.withLock { $0 += 1 }
        try await Task.sleep(for: .milliseconds(40)) // each part well within its own timeout
        return "- Notiz"
    }
    let started = ContinuousClock.now
    await #expect(throws: Cleanup.Failure.totalTimeout(minutes: 0)) {
        try await MapReduceSummarizer(maxChars: 200, prompts: SummaryPrompts(languageCode: "de"), totalLimit: .fixed(.milliseconds(150)))
            .run(transcript(lines: 100), progress: { _ in }, generate: slow)
    }
    #expect(ContinuousClock.now - started < .seconds(2))
    #expect(calls.withLock { $0 } < TranscriptChunker.chunks(transcript(lines: 100), maxChars: 200).count)
}

/// "Abbrechen" in the panel and the next meeting cancel the summary task; the running request stops with it.
@Test func cancellingTheTaskStopsTheSummary() async {
    let calls = Mutex(0)
    let slow: @Sendable (String, String) async throws -> String = { _, _ in
        calls.withLock { $0 += 1 }
        try await Task.sleep(for: .seconds(30))
        return "- Notiz"
    }
    let task = Task {
        try await MapReduceSummarizer(maxChars: 200, prompts: SummaryPrompts(languageCode: "de"), totalLimit: .fixed(.seconds(60)))
            .run(transcript(lines: 100), progress: { _ in }, generate: slow)
    }
    while calls.withLock({ $0 }) == 0 { await Task.yield() }
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(calls.withLock { $0 } == 1)
}

/// Review #7 (Darlene): a fixed total limit cut long on-device summaries every time. The limit grows with the parts,
/// up to a cap; a long meeting that needs more than the floor now finishes.
@Test func totalLimitGrowsWithThePartsUpToTheCap() async throws {
    let limit = SummaryTimeLimit(floor: .seconds(600), perPart: .seconds(120), cap: .seconds(3600))
    #expect(limit.limit(parts: 1) == .seconds(600))
    #expect(limit.limit(parts: 20) == .seconds(2400)) // ≈ 2 h meeting on Apple on-device
    #expect(limit.limit(parts: 100) == .seconds(3600))
    #expect(Cleanup.summaryTimeLimit == limit)

    let text = transcript(lines: 100)
    let parts = TranscriptChunker.chunks(text, maxChars: 200).count
    let steady: @Sendable (String, String) async throws -> String = { _, _ in
        try await Task.sleep(for: .milliseconds(10))
        return "- Notiz"
    }
    // floor alone (50 ms) is far below parts × 10 ms; per part 80 ms leaves room for the merges
    let scaled = SummaryTimeLimit(floor: .milliseconds(50), perPart: .milliseconds(80), cap: .seconds(20))
    let out = try await MapReduceSummarizer(maxChars: 200, prompts: SummaryPrompts(languageCode: "de"), totalLimit: scaled)
        .run(text, progress: { _ in }, generate: steady)
    #expect(!out.isEmpty && parts > 5)

    let capped = SummaryTimeLimit(floor: .milliseconds(50), perPart: .milliseconds(80), cap: .milliseconds(60))
    await #expect(throws: Cleanup.Failure.totalTimeout(minutes: 0)) {
        try await MapReduceSummarizer(maxChars: 200, prompts: SummaryPrompts(languageCode: "de"), totalLimit: capped)
            .run(text, progress: { _ in }, generate: steady)
    }
}

@Test func onDeviceTotalTimeoutPointsToTheSettings() {
    #expect(Cleanup.Failure.totalTimeout(minutes: 40).description == "dauerte länger als 40 min")
    #expect(Cleanup.Failure.totalTimeout(minutes: 40, switchProvider: true).description
            == "dauerte länger als 40 min. Für lange Meetings unter Einstellungen → Korrektur Claude oder Codex für die Zusammenfassung wählen")
}
