import AVFoundation
import Foundation
import Speech

/// Mic ("Ich") + system audio ("Andere") → two SpeechTranscribers → one chronological Markdown file.
/// V31: every buffer's capture time on the host clock is recorded per source (`MeetingClock`); results are mapped
/// back through it, so gaps in the system tap do not shift later lines.
@MainActor
final class MeetingSession: MeetingRecorder {
    private(set) var isRunning = false
    private(set) var fileURL: URL?
    var onSegment: (TranscriptWriter.Segment) -> Void = { _ in }
    var onSilence: (SilenceChange) -> Void = { _ in }
    var onSummaryProgress: (SummaryProgress) -> Void = { _ in }

    /// Last stopped meeting whose summary is still missing: kept in memory for `summarize` until it succeeds or the
    /// next meeting starts (F10).
    private struct Unsummarized {
        var writer: TranscriptWriter
        var ended: Date
        var languageCode: String?
        /// Modification date after our write; a different one means the user edited the file.
        var modified: Date?
    }
    private var unsummarized: Unsummarized?
    /// Language of the running meeting, for the summary prompt.
    private var languageCode: String?

    /// Equalizer bands per source for the meeting panel (V34: FFT off the main actor, only while recording).
    private let bandCount: Int
    private var meters: [MeetingSource: MeetingMeter] = [:]

    private var writer: TranscriptWriter?
    private var clock = MeetingClock(origin: 0)
    private var silence = SilenceMonitor()
    private var silenceTask: Task<Void, Never>?
    private var micCapture: MicCapture?
    private var systemTap: SystemAudioTap?
    private var analyzers: [SpeechAnalyzer] = []
    private var continuations: [AsyncStream<AnalyzerInput>.Continuation] = []
    private var pumpTasks: [Task<Void, Never>] = []   // never awaited: input sequences don't end on cancel
    private var resultTasks: [Task<Void, Never>] = [] // end when analyzers finish

    typealias Summarize = @Sendable (_ transcript: String, _ languageCode: String?, _ settings: Settings,
                                     _ progress: @escaping @Sendable (SummaryProgress) async -> Void) async
        -> (text: String?, failure: Cleanup.Failure?)
    /// `Cleanup.summarize`; tests pass a fake to drive the summary slot without a model.
    private let summarizeTranscript: Summarize

    init(bandCount: Int, summarize: @escaping Summarize = Cleanup.summarize) {
        self.bandCount = bandCount
        summarizeTranscript = summarize
    }

    func levels(_ source: MeetingSource, at now: Double) -> [Float] { meters[source]?.levels(at: now) ?? [] }

    func start(locale: Locale, inputDeviceUID: String?) async throws {
        guard !isRunning else { return } // V11
        Diag.log("meeting start")
        let started = Date()
        unsummarized = nil
        languageCode = locale.language.languageCode?.identifier
        clock = MeetingClock(origin: HostClock.now)
        silence = SilenceMonitor()
        meters = Dictionary(uniqueKeysWithValues: MeetingSource.allCases.map { ($0, MeetingMeter(bandCount: bandCount)) })
        let url = TranscriptWriter.defaultURL(for: started)
        writer = try TranscriptWriter(url: url, started: started)
        fileURL = url
        do {
            // --- "Ich": microphone
            let micT = Self.makeTranscriber(locale)
            guard let mic = MicSelection.device(preferredUID: inputDeviceUID) else {
                throw NSError(domain: "trace-mem", code: 1, userInfo: [NSLocalizedDescriptionKey: "Kein Mikrofon gefunden"])
            }
            let capture = try MicCapture(device: mic)
            micCapture = capture // teardown stops it if a later step fails
            var micFeed = AnalyzerFeed(try await AnalyzerInputConverter.converter(compatibleWith: [micT]))
            let (micStream, micCont) = AsyncStream<AnalyzerInput>.makeStream()
            continuations.append(micCont)
            pumpTasks.append(Task { [weak self] in
                for await chunk in capture.buffers {
                    if Task.isCancelled { break }
                    let (inputs, audio) = micFeed.convert(chunk.buffer)
                    self?.capturedMic(chunk, audio: audio)
                    for i in inputs { micCont.yield(i) }
                }
                for i in micFeed.flush() { micCont.yield(i) }
                micCont.finish()
            })
            let micA = SpeechAnalyzer(modules: [micT])
            resultTasks.append(resultsTask(micT, source: .me))
            try await micA.start(inputSequence: micStream)
            capture.start()
            analyzers.append(micA)
            Diag.log("meeting: mic running (\(mic.localizedName))")

            // --- "Andere": system audio tap
            let sysT = Self.makeTranscriber(locale)
            let tap = try SystemAudioTap()
            var sysFeed = AnalyzerFeed(try await AnalyzerInputConverter.converter(compatibleWith: [sysT]))
            let (sysStream, sysCont) = AsyncStream<AnalyzerInput>.makeStream()
            continuations.append(sysCont)
            pumpTasks.append(Task { [weak self] in
                for await chunk in tap.buffers {
                    if Task.isCancelled { break }
                    let (inputs, audio) = sysFeed.convert(chunk.buffer)
                    self?.capturedSystem(chunk, audio: audio)
                    for i in inputs { sysCont.yield(i) }
                }
                for i in sysFeed.flush() { sysCont.yield(i) }
                sysCont.finish()
            })
            let sysA = SpeechAnalyzer(modules: [sysT])
            resultTasks.append(resultsTask(sysT, source: .others))
            try await sysA.start(inputSequence: sysStream)
            try tap.start()
            systemTap = tap
            analyzers.append(sysA)
            Diag.log("meeting: system tap running \(tap.format)")

            isRunning = true
            startSilenceChecks()
        } catch {
            await teardown()
            throw error
        }
    }

    /// Finalizes both streams and writes the file without a summary. End time = stop. The transcript stays in
    /// memory for `summarize`.
    func stop() async throws -> URL {
        guard isRunning, fileURL != nil else { throw NSError(domain: "trace-mem", code: 2) }
        Diag.log("meeting stop")
        let ended = Date()
        isRunning = false
        silenceTask?.cancel()
        micCapture?.stop()
        systemTap?.stop()
        continuations.forEach { $0.finish() }
        pumpTasks.forEach { $0.cancel() }
        finishMeters()
        for a in analyzers {
            do { try await a.finalizeAndFinishThroughEndOfInput() } catch { Diag.error("finalize: \(error)") }
        }
        Diag.log("meeting: analyzers finalized")
        for t in resultTasks { await t.value }
        Diag.log("meeting: tasks done")

        var w = writer!
        writer = nil
        await teardown()
        try w.finish(summary: nil, ended: ended)
        keepForSummary(w, ended: ended, languageCode: languageCode)
        return w.url
    }

    /// The stopped meeting's transcript stays here (the slot) until its summary succeeds or the next meeting starts.
    func keepForSummary(_ writer: TranscriptWriter, ended: Date, languageCode: String?) {
        unsummarized = Unsummarized(writer: writer, ended: ended, languageCode: languageCode, modified: Self.modified(writer.url))
    }

    /// Summary of the last stopped meeting in its language (map-reduce for long meetings), progress to the panel;
    /// also the panel's "Wiederholen". Rewrites the file only if nobody changed it since our write. Cancelling the
    /// calling task stops the summary: the file says so and the result offers a retry.
    func summarize(settings: Settings) async throws -> MeetingResult {
        guard let u = unsummarized else {
            throw NSError(domain: "trace-mem", code: 3, userInfo: [NSLocalizedDescriptionKey: "kein Transkript mehr im Speicher"])
        }
        let unchanged = { Self.modified(u.writer.url) == u.modified }
        let changed = NSError(domain: "trace-mem", code: 4, userInfo: [NSLocalizedDescriptionKey: "Datei wurde inzwischen geändert"])
        guard unchanged() else { unsummarized = nil; throw changed }
        let s = await summarizeTranscript(TranscriptWriter.body(u.writer.written), u.languageCode, settings) { [weak self] p in
            await MainActor.run { self?.onSummaryProgress(p) }
        }
        let current = unsummarized?.writer.url == u.writer.url // else a newer meeting owns the slot
        if s.text == nil, s.failure == nil { // no provider or empty transcript: the file is final as it is
            if current { unsummarized = nil }
            return MeetingResult(file: u.writer.url)
        }
        guard unchanged() else { // edited while the summary ran
            if current { unsummarized = nil }
            throw changed
        }
        let note = s.failure.map { "Zusammenfassung übersprungen: \($0.description)" }
        if let f = s.failure { Diag.error("summary skipped: \(f.description)") }
        var w = u.writer
        try w.finish(summary: s.text ?? note.map { "_\($0)_" }, ended: u.ended)
        let retry = s.failure != nil
        if current {
            unsummarized = retry ? Unsummarized(writer: w, ended: u.ended, languageCode: u.languageCode, modified: Self.modified(w.url)) : nil
        }
        return MeetingResult(file: w.url, summaryNote: note, canRetrySummary: retry)
    }

    private static func modified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private func finishMeters() {
        meters.values.forEach { $0.finish() }
        meters = [:]
    }

    private static func makeTranscriber(_ locale: Locale) -> SpeechTranscriber {
        // Same preset as dictation (known to work); finals filtered in resultsTask.
        SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
    }

    // MARK: clock (V31) and silence (V32)

    /// Mic chunks are stamped when they reach the capture queue: host time of the arrival = their last frame.
    private func capturedMic(_ chunk: MicCapture.Chunk, audio: Double) {
        let duration = Double(chunk.buffer.frameLength) / chunk.buffer.format.sampleRate
        clock.captured(.me, audio: audio, duration: duration, at: .end(chunk.arrival))
        meters[.me]?.ingest(chunk.buffer)
        heard(.me, peak: chunk.buffer.firstChannelPeak, audio: audio)
    }

    /// System tap chunks carry the host time of their first frame.
    private func capturedSystem(_ chunk: SystemAudioTap.Chunk, audio: Double) {
        let duration = Double(chunk.buffer.frameLength) / chunk.buffer.format.sampleRate
        clock.captured(.others, audio: audio, duration: duration, at: .start(chunk.hostTime))
        meters[.others]?.ingest(chunk.buffer)
        heard(.others, peak: chunk.buffer.firstChannelPeak, audio: audio)
    }

    private func heard(_ source: MeetingSource, peak: Float, audio: Double) {
        guard let t = clock.meetingTime(source, audio: audio), let change = silence.observe(source, peak: peak, at: t) else { return }
        report(change)
    }

    /// Once per second on the host clock, independent of buffers: a source that delivers nothing turns silent too.
    private func startSilenceChecks() {
        silenceTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, isRunning else { continue }
                for change in silence.check(at: clock.seconds(at: HostClock.now)) { report(change) }
            }
        }
    }

    private func report(_ change: SilenceChange) {
        Diag.log("meeting: \(change.source.rawValue) \(change.silent ? "silent" : "heard again")\(change.neverHeard ? " (never heard)" : "")")
        onSilence(change)
    }

    // MARK: results

    private func resultsTask(_ t: SpeechTranscriber, source: MeetingSource) -> Task<Void, Never> {
        Task { [weak self] in
            do {
                for try await r in t.results {
                    guard let self else { break }
                    let text = String(r.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    let start = clock.meetingTime(source, audio: r.range.start.seconds) ?? 0
                    if r.isFinal {
                        record(TranscriptWriter.Segment(start: start, speaker: source.rawValue, text: text))
                    } else {
                        hold(source, from: text.isEmpty ? nil : start)
                    }
                }
            } catch { Diag.error("\(source.rawValue) results: \(error)") }
            Diag.log("\(source.rawValue) results ended")
        }
    }

    private func record(_ seg: TranscriptWriter.Segment) {
        Diag.log("segment \(seg.speaker) @\(String(format: "%.1f", seg.start))s, \(seg.text.count) chars") // V25: ⊥ text
        do { try writer?.add(seg); onSegment(seg) }
        catch { Diag.error("write: \(error)") }
    }

    /// A volatile result: `source` is mid-turn since `start` (V31: later lines wait for it).
    private func hold(_ source: MeetingSource, from start: TimeInterval?) {
        do { try writer?.hold(source.rawValue, from: start) }
        catch { Diag.error("write: \(error)") }
    }

    private func teardown() async {
        silenceTask?.cancel()
        finishMeters()
        micCapture?.stop()
        systemTap?.stop()
        continuations.forEach { $0.finish() }
        pumpTasks.forEach { $0.cancel() }
        resultTasks.forEach { $0.cancel() }
        micCapture = nil; systemTap = nil; analyzers = []; continuations = []; pumpTasks = []; resultTasks = []
        silenceTask = nil
        isRunning = false
    }
}
