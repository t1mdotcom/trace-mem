import CoreGraphics
import Foundation
import Testing
@testable import TraceMem

// V26: flow tests against fakes. No microphone, Speech, pasteboard, tap or window; no files touched.

private struct FakeError: LocalizedError {
    var errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

@MainActor private final class FakeDictation: DictationEngine {
    var onUpdate: (String) -> Void = { _ in }
    var onAssetProgress: (Double) -> Void = { _ in }
    var assetErrors: [Error] = []
    var startErrors: [Error] = []
    var stopResult: Result<String, Error> = .success("")
    var starts = 0, stops = 0, cancels = 0, assetInstalls = 0
    /// Holds `start` until `releaseStart()` (a short press released while the mic opens, V5).
    var holdStart = false
    private var startEntered = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []

    func ensureAssets(locale: Locale) async throws {
        assetInstalls += 1
        if !assetErrors.isEmpty { throw assetErrors.removeFirst() }
    }

    func start(locale: Locale, inputDeviceUID: String?) async throws {
        starts += 1
        startEntered = true
        enteredWaiters.forEach { $0.resume() }
        enteredWaiters = []
        if holdStart { await withCheckedContinuation { startWaiters.append($0) } }
        if !startErrors.isEmpty { throw startErrors.removeFirst() }
    }

    func waitUntilStartEntered() async {
        if startEntered { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func releaseStart() {
        holdStart = false
        startWaiters.forEach { $0.resume() }
        startWaiters = []
    }

    func stop() async throws -> String {
        stops += 1
        return try stopResult.get()
    }

    func cancel() async { cancels += 1 }
}

@MainActor private final class FakeMeeting: MeetingRecorder {
    private(set) var isRunning = false
    var onSilence: (SilenceChange) -> Void = { _ in }
    var onSegment: (TranscriptWriter.Segment) -> Void = { _ in }
    var onSummaryProgress: (SummaryProgress) -> Void = { _ in }
    var startError: Error?
    var stopError: Error?
    /// Steps each `summarize` reports (a summary provider is set), e.g. [.part(1, of: 2), .part(2, of: 2), .merging].
    var summarySteps: [SummaryProgress] = []
    /// Note of the first `summarize` (nil = summary written).
    var summaryNote: String?
    /// Notes of later `summarize` calls ("Wiederholen"; nil entry = summary works now).
    var retryNotes: [String?] = []
    var summaryError: Error?
    /// Holds `summarize` after its steps until `releaseSummary()` or until its task is cancelled.
    var holdSummary = false
    private(set) var summaries = 0
    private(set) var cancelledSummaries = 0
    var starts = 0, stops = 0
    let file = URL(fileURLWithPath: "/tmp/meeting.md")
    /// Holds `start` until `releaseStart()` (stop pressed while mic and tap still open).
    var holdStart = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    func start(locale: Locale, inputDeviceUID: String?) async throws {
        starts += 1
        if holdStart { await withCheckedContinuation { startWaiters.append($0) } }
        if let startError { throw startError }
        isRunning = true
    }

    func releaseStart() {
        holdStart = false
        startWaiters.forEach { $0.resume() }
        startWaiters = []
    }

    func stop() async throws -> URL {
        stops += 1
        isRunning = false
        if let stopError { throw stopError }
        return file
    }

    func summarize(settings: Settings) async throws -> MeetingResult {
        summaries += 1
        let first = summaries == 1
        if let summaryError { throw summaryError }
        summarySteps.forEach(onSummaryProgress)
        while holdSummary, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        if Task.isCancelled {
            cancelledSummaries += 1
            return MeetingResult(file: file, summaryNote: "Zusammenfassung übersprungen: abgebrochen", canRetrySummary: true)
        }
        let note = first ? summaryNote : (retryNotes.isEmpty ? nil : retryNotes.removeFirst())
        return MeetingResult(file: file, summaryNote: note, canRetrySummary: note != nil)
    }

    func releaseSummary() { holdSummary = false }

    func levels(_ source: MeetingSource, at now: Double) -> [Float] { [] }

    func segment(_ source: MeetingSource, at start: Double) {
        onSegment(TranscriptWriter.Segment(start: start, speaker: source.rawValue, text: "…"))
    }
}

@MainActor private final class FakeMeetingPanel: MeetingIndicator {
    var onStop: () -> Void = {}
    var onOpen: () -> Void = {}
    var onRetry: () -> Void = {}
    var onCancelSummary: () -> Void = {}
    /// nil = hidden.
    private(set) var state: MeetingPanelState?
    private(set) var states: [MeetingPanelState] = []
    func show(_ state: MeetingPanelState) { self.state = state; states.append(state) }
    func hide() { state = nil }
}

@MainActor private final class FakeIndicator: RecordingIndicator {
    /// nil = hidden. The real panel hides terminal states after a moment; the fake keeps them for inspection.
    private(set) var state: IndicatorState?
    private(set) var states: [IndicatorState] = []
    private(set) var texts: [String] = []
    /// Shown while a flow still runs (not hidden, not a lingering terminal state).
    var active: Bool { state.map { $0.linger == nil } ?? false }
    func show(_ state: IndicatorState) { self.state = state; states.append(state) }
    func update(text: String) { texts.append(text) }
    func hide() { state = nil }
}

@MainActor private final class FakeTap: HotkeyEventSource {
    var onEvent: (HotkeyEvent) -> Bool = { _ in false }
    private(set) var isActive = false
    private(set) var starts = 0, stops = 0

    func start() -> Bool { starts += 1; isActive = true; return true }
    func stop() { stops += 1; isActive = false }

    /// Delivers the event only while the tap runs, like the real CGEvent tap.
    @discardableResult
    func send(_ type: CGEventType, _ keyCode: UInt16, flags: CGEventFlags = []) -> Bool {
        guard isActive else { return false }
        return onEvent(HotkeyEvent(type: type, keyCode: keyCode, flags: flags.rawValue))
    }

    /// Right ⌥ (default binding) down and up.
    func pressOption() { send(.flagsChanged, 0x3D, flags: .maskAlternate) }
    func releaseOption() { send(.flagsChanged, 0x3D) }
}

@MainActor private final class FakeCapture: HotkeyCaptureUI {
    private var onResult: (@MainActor (HotkeyBinding?) -> Void)?
    private(set) var shows = 0, presents = 0
    var isCapturing: Bool { onResult != nil }

    func show(current: HotkeyBinding, onResult: @escaping @MainActor (HotkeyBinding?) -> Void) {
        shows += 1
        self.onResult = onResult
    }

    func present() { presents += 1 }

    /// Ends the capture like the panel does: captured key, Esc, Abbrechen or close button (nil).
    func finish(_ binding: HotkeyBinding?) {
        let callback = onResult
        onResult = nil
        callback?(binding)
    }
}

@MainActor private final class FakeEnvironment: AppEnvironment {
    var vocabulary = Vocabulary()
    var vocabularyError: Error?
    var cleanupResult: ((String) -> (text: String, failure: Cleanup.Failure?))?
    var saveError: Error?
    private(set) var played: [SoundCue] = []
    private(set) var notified: [String] = []
    /// What System Settings currently says; tests change it to simulate the user flipping it outside the app.
    var systemPermission: NotificationPermission = .undetermined
    /// What the user answers when the system prompt appears.
    var permissionAnswer: NotificationPermission = .granted
    private(set) var permissionRequests = 0
    private(set) var pasted: [String] = []
    /// Next paste outcomes (default: pasted).
    var pasteOutcomes: [PasteOutcome] = []
    private(set) var copied: [String] = []
    var frontmostApp: String? = "Notizen"
    /// Contents of the fake `history.json`; nil = no file.
    var historyFile: DictationHistory?
    var historyLoadError: Error?
    var historySaveError: Error?
    private(set) var historyDeletes = 0
    private(set) var opened: [URL] = []
    private(set) var saved: [Settings] = []
    private(set) var errors: [String] = []

    func resolveLocale(_ preferred: String?) async -> Locale { Locale(identifier: preferred ?? languages.system.identifier) }
    var languages = SpeechLanguages(system: Locale(identifier: "de-DE"), installed: ["de-DE"])
    func speechLanguages() async -> SpeechLanguages { languages }

    func loadVocabulary() throws -> Vocabulary {
        if let vocabularyError { throw vocabularyError }
        return vocabulary
    }

    func cleanup(_ text: String, terms: [String], settings: Settings) async -> (text: String, failure: Cleanup.Failure?) {
        cleanupResult?(text) ?? (text, nil)
    }

    func paste(_ text: String) async -> PasteOutcome {
        let outcome = pasteOutcomes.isEmpty ? .pasted : pasteOutcomes.removeFirst()
        if outcome == .pasted { pasted.append(text) } else { copied.append(text) }
        return outcome
    }
    func copy(_ text: String) { copied.append(text) }
    func frontmostAppName() -> String? { frontmostApp }
    func loadHistory() throws -> DictationHistory {
        if let historyLoadError { throw historyLoadError }
        return historyFile ?? DictationHistory()
    }
    func saveHistory(_ history: DictationHistory) throws {
        if let historySaveError { throw historySaveError }
        historyFile = history
    }
    func deleteHistory() throws {
        historyDeletes += 1
        historyFile = nil
    }
    func open(_ url: URL) { opened.append(url) }

    func save(_ settings: Settings) throws {
        if let saveError { throw saveError }
        saved.append(settings)
    }
    func play(_ cue: SoundCue) { played.append(cue) }
    func currentNotificationPermission() async -> NotificationPermission { systemPermission }
    func requestNotificationPermission() {
        permissionRequests += 1
        systemPermission = permissionAnswer
    }
    func notifyError(_ message: String) { notified.append(message) }
    func logError(_ message: String) { errors.append(message) }
}

@MainActor private struct Harness {
    let dictation = FakeDictation()
    let meeting = FakeMeeting()
    let indicator = FakeIndicator()
    let meetingPanel = FakeMeetingPanel()
    let tap = FakeTap()
    let capture = FakeCapture()
    let env: FakeEnvironment
    let controller: AppController

    /// Launched app with the speech model installed and, by default, all permissions: ready to dictate.
    /// `env` can be prepared before launch (e.g. an existing history file).
    init(accessibility: Bool = true, env: FakeEnvironment = FakeEnvironment(),
         _ configure: (inout Settings) -> Void = { _ in }) async {
        self.env = env
        var settings = Settings()
        settings.provider = .none
        configure(&settings)
        controller = AppController(settings: settings, dictation: dictation, meeting: meeting, indicator: indicator,
                                   meetingPanel: meetingPanel, hotkey: tap, capture: capture, env: env)
        controller.permissionsChanged(allGranted: accessibility, accessibilityGranted: accessibility)
        controller.launch(settingsWarning: nil)
        await controller.settle()
    }

    /// One complete hold-to-talk press.
    func dictate() async {
        tap.pressOption()
        await controller.settle()
        tap.releaseOption()
        await controller.settle()
    }
}

// MARK: dictation flow

@MainActor @Test func holdPressPastesCorrectedText() async {
    let h = await Harness()
    h.env.vocabulary = Vocabulary(parsing: "TraceMem: trace mem")
    h.dictation.stopResult = .success("hallo trace mem")

    h.tap.pressOption()
    #expect(h.controller.status.phase == .recording)
    #expect(h.indicator.active)
    await h.controller.settle()
    h.tap.releaseOption()
    await h.controller.settle()

    #expect(h.env.pasted == ["hallo TraceMem"]) // V17
    #expect(h.controller.status.phase == .idle)
    #expect(!h.indicator.active)
    #expect(h.indicator.states == [.listening, .transcribing, .pasted(note: nil)]) // V28
    #expect(h.indicator.texts.last == "hallo TraceMem") // the pasted text stays readable while "Eingefügt" lingers
}

@MainActor @Test func cleanupFailurePastesCorrectedRawAndNamesReason() async { // V2
    let h = await Harness { $0.provider = .apple }
    h.dictation.stopResult = .success("ähm hallo")
    h.env.cleanupResult = { raw in (raw, .timeout) }

    await h.dictate()

    #expect(h.env.pasted == ["ähm hallo"])
    #expect(h.indicator.states == [.listening, .transcribing, .cleanup, .pasted(note: "Korrektur übersprungen: Timeout")])
    #expect(h.controller.status.phase == .idle)
    #expect(h.controller.status.notice == "Korrektur übersprungen: Timeout")
}

@MainActor @Test func shortPressWaitsForStartAndStillPastes() async { // V5
    let h = await Harness()
    h.dictation.holdStart = true
    h.dictation.stopResult = .success("kurz")

    h.tap.pressOption()
    await h.dictation.waitUntilStartEntered()
    h.tap.releaseOption() // released while the mic is still opening
    #expect(h.controller.status.phase == .transcribing)
    h.dictation.releaseStart()
    await h.controller.settle()

    #expect(h.dictation.stops == 1)
    #expect(h.env.pasted == ["kurz"])
    #expect(h.controller.status.phase == .idle)
}

@MainActor @Test func shortPressWithFailedStartShowsOnlyTheFailure() async { // V28
    let h = await Harness()
    h.dictation.holdStart = true
    h.dictation.startErrors = [FakeError("Mikrofon belegt")]

    h.tap.pressOption()
    await h.dictation.waitUntilStartEntered()
    h.tap.releaseOption()
    h.dictation.releaseStart()
    await h.controller.settle()

    #expect(h.indicator.states == [.listening, .transcribing, .failed("Aufnahme: Mikrofon belegt")])
    #expect(h.dictation.stops == 0)
    #expect(h.controller.status.phase == .idle)
}

@MainActor @Test func keyComboCancelsWithoutPaste() async { // V20
    let h = await Harness()
    h.dictation.stopResult = .success("versehentlich")

    h.tap.pressOption()
    await h.controller.settle()
    h.tap.send(.keyDown, 0x25, flags: .maskAlternate) // ⌥L = @
    h.tap.releaseOption()
    await h.controller.settle()

    #expect(h.dictation.cancels == 1)
    #expect(h.dictation.stops == 0)
    #expect(h.env.pasted.isEmpty)
    #expect(h.controller.status.phase == .idle)
    #expect(h.indicator.state == nil) // ⌥L typed an @: no lingering HUD
    #expect(!h.indicator.states.contains(.transcribing))
}

@MainActor @Test func emptyTranscriptPastesNothing() async {
    let h = await Harness()
    await h.dictate()
    #expect(h.dictation.stops == 1)
    #expect(h.env.pasted.isEmpty)
    #expect(h.controller.status.phase == .idle)
    #expect(h.indicator.states == [.listening, .transcribing, .empty])
}

// MARK: F1 / B4 / V19: an error returns to ready

@MainActor @Test func failedStartLeavesHotkeyWorking() async {
    let h = await Harness()
    h.dictation.startErrors = [FakeError("Mikrofon antwortet nicht")]

    h.tap.pressOption()
    await h.controller.settle()
    #expect(h.controller.status.phase == .idle)
    #expect(h.controller.status.title == "Bereit – Aufnahme: Mikrofon antwortet nicht")
    #expect(h.indicator.state == .failed("Aufnahme: Mikrofon antwortet nicht")) // V28: not only in the menu
    #expect(h.env.notified.isEmpty && h.env.permissionRequests == 0) // V28: no prompt on top of a failure
    h.tap.releaseOption() // release after the failed start must not stop anything
    await h.controller.settle()
    #expect(h.dictation.stops == 0)

    h.dictation.stopResult = .success("zweiter Versuch")
    await h.dictate()
    #expect(h.dictation.starts == 2)
    #expect(h.env.pasted == ["zweiter Versuch"])
    #expect(h.controller.status.notice == nil) // the next start clears the old reason
}

@MainActor @Test func failedTranscriptionLeavesHotkeyAndMeetingWorking() async {
    let h = await Harness()
    h.dictation.stopResult = .failure(FakeError("Analyse abgebrochen"))

    await h.dictate()
    #expect(h.controller.status.phase == .idle)
    #expect(h.controller.status.notice == "Transkription: Analyse abgebrochen")
    #expect(h.env.errors.contains("Transkription: Analyse abgebrochen"))

    h.controller.toggleMeeting()
    await h.controller.settle()
    #expect(h.meeting.starts == 1)
    #expect(h.controller.status.phase == .meeting)
}

@MainActor @Test func failedModelInstallIsRetriedByNextPress() async {
    let h = await Harness()
    h.dictation.assetErrors = [FakeError("offline")]
    h.controller.changeLocale("en-US")
    await h.controller.settle()
    #expect(h.controller.status.title == "Blockiert – Sprachmodell Englisch: offline") // F8: names the language

    h.tap.pressOption()
    #expect(h.indicator.state == .blocked("Sprachmodell Englisch: offline")) // V28: the press is answered on the HUD
    await h.controller.settle()
    #expect(h.dictation.starts == 0)
    #expect(h.dictation.assetInstalls == 3) // launch, locale change, retry
    #expect(h.controller.status.canStart)

    h.tap.releaseOption()
    await h.dictate()
    #expect(h.dictation.starts == 1)
}

@MainActor @Test func failedModelInstallIsRetriedByMeetingStart() async {
    let h = await Harness()
    h.dictation.assetErrors = [FakeError("offline")]
    h.controller.changeLocale("en-US")
    await h.controller.settle()

    h.controller.toggleMeeting() // rejected while blocked, but retries the install
    await h.controller.settle()
    #expect(h.meeting.starts == 0)
    #expect(h.dictation.assetInstalls == 3) // launch, locale change, retry
    #expect(h.controller.status.canStart)

    h.controller.toggleMeeting()
    await h.controller.settle()
    #expect(h.meeting.starts == 1)
}

@MainActor @Test func unreadableVocabularyDoesNotBlock() async { // V18
    let h = await Harness()
    h.env.vocabularyError = FakeError("kaputt")
    h.dictation.stopResult = .success("text")

    await h.dictate()
    #expect(h.env.pasted == ["text"])
    #expect(h.controller.status.phase == .idle)
    #expect(h.controller.status.notice == "Wörterbuch: kaputt")
}

// MARK: V11: meeting and dictation exclude each other

@MainActor @Test func meetingDoesNotStartDuringDictation() async {
    let h = await Harness()
    h.tap.pressOption()
    await h.controller.settle()

    h.controller.toggleMeeting()
    await h.controller.settle()
    #expect(h.meeting.starts == 0)
    #expect(h.controller.status.phase == .recording)
    #expect(!h.controller.isMeetingActive)
}

@MainActor @Test func hotkeyIsIgnoredDuringMeetingAndWorksAfterIt() async {
    let h = await Harness()
    h.controller.toggleMeeting()
    #expect(h.controller.isMeetingActive) // menu says "Meeting beenden" right away
    await h.controller.settle()

    await h.dictate()
    #expect(h.dictation.starts == 0)
    #expect(h.controller.status.phase == .meeting)

    h.controller.toggleMeeting()
    #expect(h.controller.isStoppingMeeting)
    await h.controller.settle()
    #expect(!h.controller.isStoppingMeeting)
    #expect(h.env.opened.isEmpty) // the panel offers the file instead of opening it unasked
    #expect(h.controller.status.phase == .idle)

    h.dictation.stopResult = .success("nach dem Meeting")
    await h.dictate()
    #expect(h.env.pasted == ["nach dem Meeting"])
}

@MainActor @Test func failedMeetingStartReturnsToReady() async { // V19
    let h = await Harness()
    h.meeting.startError = FakeError("Kein Mikrofon gefunden")

    h.controller.toggleMeeting()
    await h.controller.settle()
    #expect(!h.controller.isMeetingActive)
    #expect(h.controller.status.title == "Bereit – Meeting: Kein Mikrofon gefunden")
    #expect(h.meetingPanel.states == [.starting])
    #expect(h.meetingPanel.state == nil) // the HUD shows the reason (V28), the panel goes away
    #expect(h.indicator.state == .failed("Meeting: Kein Mikrofon gefunden"))

    await h.dictate()
    #expect(h.dictation.starts == 1)
}

/// V32: nothing ever heard from the system tap → reason in the status line until audio arrives; a source that was
/// heard before and then pauses is no permission problem.
@MainActor @Test func silentSystemAudioShowsNoticeUntilHeard() async {
    let h = await Harness()
    h.controller.toggleMeeting()
    await h.controller.settle()

    h.meeting.onSilence(SilenceChange(source: .me, silent: true, neverHeard: false))
    #expect(h.controller.status.title == "Meeting läuft…")
    h.meeting.onSilence(SilenceChange(source: .others, silent: true, neverHeard: true))
    #expect(h.controller.status.title == "Meeting läuft… – Systemaudio stumm – Freigabe in Systemeinstellungen prüfen")
    h.meeting.onSilence(SilenceChange(source: .me, silent: false, neverHeard: false)) // other source: notice stays
    #expect(h.controller.status.notice != nil)
    h.meeting.onSilence(SilenceChange(source: .others, silent: false, neverHeard: false))
    #expect(h.controller.status.title == "Meeting läuft…")
    #expect(h.meetingPanel.state == .recording(MeetingLive())) // hint gone once both are heard
}

// MARK: meeting panel (O11)

@MainActor @Test func meetingPanelFollowsStartSegmentsStopAndSummary() async {
    let h = await Harness()
    h.meeting.summarySteps = [.whole]
    h.meeting.summaryNote = "Zusammenfassung übersprungen: Timeout"
    h.controller.toggleMeeting()
    #expect(h.meetingPanel.state == .starting)
    await h.controller.settle()
    #expect(h.meetingPanel.state == .recording(MeetingLive()))

    h.meeting.segment(.me, at: 1)
    h.meeting.segment(.others, at: 4)
    h.meeting.segment(.me, at: 9)
    h.meeting.onSilence(SilenceChange(source: .others, silent: true, neverHeard: false))
    #expect(h.meetingPanel.state == .recording(MeetingLive(silent: [.others: false], lines: [.me: 2, .others: 1])))
    #expect(h.meetingPanel.state?.message == "Andere: seit 30 s still")

    h.meetingPanel.onStop() // stop button
    #expect(h.meetingPanel.state == .finishing)
    #expect(h.controller.isStoppingMeeting)
    await h.controller.settle()
    let result = MeetingResult(file: h.meeting.file, summaryNote: "Zusammenfassung übersprungen: Timeout", canRetrySummary: true)
    #expect(Array(h.meetingPanel.states.suffix(3)) == [.finishing, .summarizing(.whole), .done(result)])
    #expect(h.controller.status.phase == .idle)
    #expect(h.env.opened.isEmpty)

    h.meeting.segment(.me, at: 12) // a late callback after the end changes nothing
    #expect(h.meetingPanel.state == .done(result))
    h.meetingPanel.onOpen()
    #expect(h.env.opened == [h.meeting.file])
    #expect(h.meetingPanel.state == nil)
}

@MainActor @Test func stopDuringMeetingStartWaitsForTheStart() async {
    let h = await Harness()
    h.meeting.holdStart = true
    h.controller.toggleMeeting()
    await Task.yield()
    h.meetingPanel.onStop() // mic and tap still opening
    #expect(h.meetingPanel.state == .finishing)
    h.controller.toggleMeeting() // ⊥ second stop while stopping
    h.meeting.releaseStart()
    await h.controller.settle()
    #expect(h.meeting.starts == 1)
    #expect(h.meeting.stops == 1)
    #expect(h.meetingPanel.state == .done(MeetingResult(file: h.meeting.file)))
    #expect(!h.meetingPanel.states.contains { if case .recording = $0 { true } else { false } })
    #expect(h.controller.status.phase == .idle)
}

@MainActor @Test func failedMeetingStopHidesPanelAndShowsReason() async {
    let h = await Harness()
    h.meeting.stopError = FakeError("Datei nicht beschreibbar")
    h.controller.toggleMeeting()
    await h.controller.settle()
    h.controller.toggleMeeting()
    await h.controller.settle()
    #expect(h.meetingPanel.state == nil)
    #expect(h.indicator.state == .failed("Meeting: Datei nicht beschreibbar"))
    #expect(h.controller.status.phase == .idle)
    #expect(!h.controller.isStoppingMeeting)
}

// MARK: F4 / B6 / V21: toggle mode follows the app state

@MainActor @Test func toggleAfterRejectedStartNeedsOnePress() async {
    let h = await Harness { $0.hotkey.mode = .toggle }
    h.controller.permissionsChanged(allGranted: false, accessibilityGranted: true)

    h.tap.pressOption() // rejected: permission missing
    h.tap.releaseOption()
    await h.controller.settle()
    #expect(h.dictation.starts == 0)

    h.controller.permissionsChanged(allGranted: true, accessibilityGranted: true)
    h.tap.pressOption() // one press starts
    h.tap.releaseOption()
    await h.controller.settle()
    #expect(h.dictation.starts == 1)
    #expect(h.controller.status.phase == .recording)

    h.dictation.stopResult = .success("umschalten")
    h.tap.pressOption() // next press stops
    h.tap.releaseOption()
    await h.controller.settle()
    #expect(h.env.pasted == ["umschalten"])
}

@MainActor @Test func toggleAfterMeetingNeedsOnePress() async {
    let h = await Harness { $0.hotkey.mode = .toggle }
    h.controller.toggleMeeting()
    await h.controller.settle()
    h.tap.pressOption() // ignored during the meeting (V11)
    h.tap.releaseOption()
    h.controller.toggleMeeting()
    await h.controller.settle()

    h.tap.pressOption()
    h.tap.releaseOption()
    await h.controller.settle()
    #expect(h.dictation.starts == 1)
    #expect(h.controller.status.phase == .recording)
}

@MainActor @Test func toggleAfterFailedStartNeedsOnePress() async {
    let h = await Harness { $0.hotkey.mode = .toggle }
    h.dictation.startErrors = [FakeError("Mikrofon belegt")]
    h.tap.pressOption()
    h.tap.releaseOption()
    await h.controller.settle()
    #expect(h.controller.status.phase == .idle)

    h.tap.pressOption()
    h.tap.releaseOption()
    await h.controller.settle()
    #expect(h.dictation.starts == 2)
    #expect(h.controller.status.phase == .recording)
}

// MARK: F2 / B7 / V22: capture window lifecycle

@MainActor @Test func cancelledCaptureReenablesHotkey() async {
    let h = await Harness()
    h.controller.changeHotkey()
    #expect(!h.tap.isActive) // no recordings while capturing
    #expect(h.capture.isCapturing)

    h.capture.finish(nil) // close button, Esc or Abbrechen
    #expect(h.tap.isActive)
    #expect(h.controller.settings.hotkey == .default)
    #expect(h.env.saved.isEmpty)

    await h.dictate()
    #expect(h.dictation.starts == 1)
}

@MainActor @Test func capturedBindingIsSavedAndUsedRightAway() async {
    let h = await Harness { $0.hotkey.mode = .toggle }
    let f13 = HotkeyBinding(keyCode: 0x69, modifiers: 0, isModifierKey: false, mode: .hold)

    h.controller.changeHotkey()
    h.capture.finish(f13)

    #expect(h.tap.isActive)
    #expect(h.controller.settings.hotkey == HotkeyBinding(keyCode: 0x69, modifiers: 0, isModifierKey: false, mode: .toggle))
    #expect(h.env.saved.last?.hotkey == h.controller.settings.hotkey)

    h.tap.pressOption() // old binding no longer starts
    await h.controller.settle()
    #expect(h.dictation.starts == 0)
    #expect(h.tap.send(.keyDown, 0x69)) // new binding matches and is swallowed (V13)
    await h.controller.settle()
    #expect(h.dictation.starts == 1)
}

/// Opening the status menu refreshes permissions; that must not re-enable the tap mid-capture (V22).
@MainActor @Test func permissionRefreshDuringCaptureKeepsTapOff() async {
    let h = await Harness()
    h.controller.changeHotkey()
    h.controller.permissionsChanged(allGranted: true, accessibilityGranted: true)
    #expect(!h.tap.isActive)

    h.capture.finish(nil)
    #expect(h.tap.isActive)
    #expect(h.tap.starts == 2) // launch, end of capture
}

@MainActor @Test func reopeningCaptureBringsWindowForward() async {
    let h = await Harness()
    h.controller.changeHotkey()
    h.controller.changeHotkey()

    #expect(h.capture.shows == 1)
    #expect(h.capture.presents == 1)
    #expect(h.tap.stops == 1)
    #expect(!h.tap.isActive)
}

@MainActor @Test func releaseMissedDuringCaptureDoesNotSwallowNextPress() async {
    let h = await Harness()
    h.dictation.startErrors = [FakeError("Mikrofon belegt")]
    h.tap.pressOption() // start fails, key still down
    await h.controller.settle()
    h.controller.changeHotkey()
    h.tap.releaseOption() // key-up while the tap is off: never seen
    h.capture.finish(nil)

    h.tap.pressOption()
    await h.controller.settle()
    #expect(h.dictation.starts == 2)
    #expect(h.controller.status.phase == .recording)
}

// MARK: settings and permissions

@MainActor @Test func settingsSaveFailureIsShown() async { // V24
    let h = await Harness()
    h.env.saveError = FakeError("Volume schreibgeschützt")
    h.controller.settings.provider = .claude
    #expect(h.controller.status.notice == "Einstellungen nicht gespeichert: Volume schreibgeschützt")
}

@MainActor @Test func settingsWarningAtLaunchIsShown() async { // V24
    let h = await Harness()
    h.controller.launch(settingsWarning: "Einstellungen beschädigt – Standardwerte aktiv")
    #expect(h.controller.status.title == "Bereit – Einstellungen beschädigt – Standardwerte aktiv")
    await h.controller.settle()
}

@MainActor @Test func tapStartsOnceAccessibilityIsGranted() async { // V4
    let h = await Harness(accessibility: false)
    #expect(h.tap.starts == 0)
    #expect(h.controller.status.title == "Blockiert – Berechtigung fehlt")

    h.controller.permissionsChanged(allGranted: true, accessibilityGranted: true)
    h.controller.permissionsChanged(allGranted: true, accessibilityGranted: true)
    #expect(h.tap.starts == 1)
    #expect(h.controller.status.canStart)
}

// MARK: V28: feedback without the menu (HUD, sounds, notifications)

@MainActor @Test func failedTranscriptionShowsReasonOnHUD() async {
    let h = await Harness { $0.errorNotifications = true }
    h.env.systemPermission = .granted
    h.dictation.stopResult = .failure(FakeError("Analyse abgebrochen"))
    await h.dictate()
    #expect(h.indicator.states == [.listening, .transcribing, .failed("Transkription: Analyse abgebrochen")])
    #expect(h.env.notified == ["Transkription: Analyse abgebrochen"])
}

@MainActor @Test func unreadableVocabularyIsNamedOnPastedHUD() async { // V18
    let h = await Harness()
    h.env.vocabularyError = FakeError("kaputt")
    h.dictation.stopResult = .success("text")
    await h.dictate()
    #expect(h.indicator.state == .pasted(note: "Wörterbuch: kaputt"))
    #expect(h.env.notified.isEmpty) // pasted anyway: no failure notification
}

@MainActor @Test func notificationsCanBeTurnedOff() async {
    let h = await Harness { $0.errorNotifications = false }
    h.env.systemPermission = .granted
    h.dictation.startErrors = [FakeError("weg")]
    h.tap.pressOption()
    await h.controller.settle()
    #expect(h.indicator.state == .failed("Aufnahme: weg"))
    #expect(h.env.notified.isEmpty)
}

/// V30: with the option on but permission never asked (e.g. set in settings.json), nothing prompts: not at launch,
/// not with a failure, not after a paste or a meeting. The HUD alone shows the error.
@MainActor @Test func notificationPermissionIsNeverAskedOutsideTheMenuSwitch() async {
    let h = await Harness { $0.errorNotifications = true }
    #expect(h.env.permissionRequests == 0) // not at launch

    h.dictation.startErrors = [FakeError("weg")]
    h.tap.pressOption()
    await h.controller.settle()
    h.tap.releaseOption()
    await h.controller.settle()
    #expect(h.indicator.state == .failed("Aufnahme: weg"))

    h.dictation.stopResult = .success("hallo")
    await h.dictate()
    h.controller.toggleMeeting()
    await h.controller.settle()
    h.controller.toggleMeeting()
    await h.controller.settle()

    #expect(h.env.permissionRequests == 0)
    #expect(h.env.notified.isEmpty)
}

@MainActor @Test func switchingNotificationsOnAsksOnceThenNotifies() async {
    let h = await Harness { $0.errorNotifications = false }
    h.controller.settings.errorNotifications = true // menu toggle
    await h.controller.settle()
    #expect(h.env.permissionRequests == 1)

    h.dictation.stopResult = .failure(FakeError("Analyse abgebrochen"))
    await h.dictate()
    #expect(h.env.notified == ["Transkription: Analyse abgebrochen"])

    h.controller.settings.errorNotifications = false
    h.controller.settings.errorNotifications = true
    await h.controller.settle()
    #expect(h.env.permissionRequests == 1) // answered: never asked again
}

@MainActor @Test func deniedNotificationsLeaveErrorsOnHUD() async {
    let h = await Harness { $0.errorNotifications = false }
    h.env.permissionAnswer = .denied
    h.controller.settings.errorNotifications = true
    await h.controller.settle()

    h.dictation.stopResult = .failure(FakeError("kaputt"))
    await h.dictate()
    #expect(h.indicator.state == .failed("Transkription: kaputt"))
    #expect(h.env.notified.isEmpty)
}

/// Review #5: "Nicht erlauben" at the prompt, later allowed in System Settings while the app runs → notifications
/// work without a restart, and switching the option off and on again reads the new state instead of prompting.
/// Revoking it in System Settings stops them again. The controller must read the permission each time, not cache it.
@MainActor @Test func permissionChangedInSystemSettingsCountsWithoutRestart() async {
    let h = await Harness { $0.errorNotifications = false }
    h.env.permissionAnswer = .denied
    h.controller.settings.errorNotifications = true
    await h.controller.settle()
    #expect(h.env.permissionRequests == 1)

    h.env.systemPermission = .granted // user allows it in System Settings
    h.dictation.stopResult = .failure(FakeError("eins"))
    await h.dictate()
    #expect(h.env.notified == ["Transkription: eins"])

    h.controller.settings.errorNotifications = false
    h.controller.settings.errorNotifications = true
    await h.controller.settle()
    #expect(h.env.permissionRequests == 1) // granted now: no second prompt

    h.env.systemPermission = .denied // revoked in System Settings
    h.dictation.stopResult = .failure(FakeError("zwei"))
    await h.dictate()
    #expect(h.env.notified == ["Transkription: eins"])
    #expect(h.indicator.state == .failed("Transkription: zwei"))
}

@MainActor @Test func soundsAreOffByDefaultAndMarkStartAndStopWhenOn() async {
    let byDefault = await Harness()
    await byDefault.dictate()
    #expect(byDefault.env.played.isEmpty)

    let on = await Harness { $0.feedbackSounds = true }
    await on.dictate()
    #expect(on.env.played == [.start, .stop])
}

@MainActor @Test func nextPressDuringLingerStartsAFreshRecording() async {
    let h = await Harness()
    h.dictation.stopResult = .success("eins")
    await h.dictate()
    #expect(h.indicator.state == .pasted(note: nil))
    h.tap.pressOption()
    #expect(h.indicator.state == .listening)
    #expect(h.controller.status.phase == .recording)
    await h.controller.settle() // the started recording finishes before the controller goes away
}

@MainActor @Test func hotkeyDuringMeetingLeavesHUDAlone() async { // V11
    let h = await Harness()
    h.controller.toggleMeeting()
    await h.controller.settle()
    h.tap.pressOption()
    await h.controller.settle()
    #expect(h.indicator.states.isEmpty)
}

// MARK: history "Letzte Diktate" (F6, V35)

@MainActor @Test func dictationIsKeptInHistoryWithRawTextAndApp() async {
    let h = await Harness { $0.provider = .apple }
    h.env.vocabulary = Vocabulary(parsing: "TraceMem: trace mem")
    h.env.cleanupResult = { text in (text + ".", nil) }
    h.dictation.stopResult = .success("hallo trace mem")
    await h.dictate()

    let e = h.controller.history.entries.first
    #expect(e?.raw == "hallo trace mem") // before vocabulary and cleanup
    #expect(e?.text == "hallo TraceMem.")
    #expect(e?.app == "Notizen")
    #expect(e?.pasted == true)
    #expect(h.env.historyFile == h.controller.history) // saved right away
}

@MainActor @Test func historyKeepsTheNewest20() async {
    let h = await Harness()
    for i in 1...22 {
        h.dictation.stopResult = .success("diktat \(i)")
        await h.dictate()
    }
    #expect(h.controller.history.entries.count == 20)
    #expect(h.controller.history.entries.first?.text == "diktat 22")
    #expect(h.controller.history.entries.last?.text == "diktat 3")
}

@MainActor @Test func historyIsLoadedAtLaunch() async {
    var file = DictationHistory()
    file.add(HistoryEntry(date: Date(), raw: "alt", text: "Alt."))
    let env = FakeEnvironment()
    env.historyFile = file
    let h = await Harness(env: env)
    #expect(h.controller.history == file)
}

@MainActor @Test func unreadableHistoryStartsEmptyAndSaysSo() async {
    let env = FakeEnvironment()
    env.historyLoadError = HistoryStore.Failure.unreadable
    let h = await Harness(env: env)
    #expect(h.controller.history.entries.isEmpty)
    #expect(h.controller.status.notice == "Verlauf nicht lesbar (Datei beschädigt) – neu begonnen")
}

@MainActor @Test func historyOffStoresNothingAndDeletesTheFile() async {
    var file = DictationHistory()
    file.add(HistoryEntry(date: Date(), raw: "alt", text: "Alt."))
    let env = FakeEnvironment()
    env.historyFile = file
    let h = await Harness(env: env) { $0.historyEnabled = false }
    #expect(h.env.historyFile == nil) // left over from before it was switched off
    #expect(h.controller.history.entries.isEmpty)

    h.dictation.stopResult = .success("geheim")
    await h.dictate()
    #expect(h.env.pasted == ["geheim"])
    #expect(h.controller.history.entries.isEmpty)
    #expect(h.env.historyFile == nil)
}

@MainActor @Test func switchingHistoryOffClearsItAndClearDeletes() async {
    let h = await Harness()
    h.dictation.stopResult = .success("eins")
    await h.dictate()
    #expect(h.env.historyFile != nil)

    h.controller.clearHistory() // menu "Verlauf löschen"
    #expect(h.controller.history.entries.isEmpty)
    #expect(h.env.historyFile == nil)

    await h.dictate()
    h.controller.settings.historyEnabled = false // menu switch
    #expect(h.controller.history.entries.isEmpty)
    #expect(h.env.historyFile == nil)
    #expect(h.env.saved.last?.historyEnabled == false)
}

@MainActor @Test func historySaveFailureIsShownButPasteHappens() async {
    let h = await Harness()
    h.env.historySaveError = FakeError("Volume voll")
    h.dictation.stopResult = .success("text")
    await h.dictate()
    #expect(h.env.pasted == ["text"])
    #expect(h.controller.status.notice == "Verlauf nicht gespeichert: Volume voll")
    #expect(h.indicator.state == .pasted(note: "Verlauf nicht gespeichert: Volume voll"))
}

@MainActor @Test func failedPasteLeavesTextOnClipboardAndInHistory() async {
    let h = await Harness()
    h.env.pasteOutcomes = [.notPasted("Kein Textfeld aktiv")]
    h.dictation.stopResult = .success("wichtig")
    await h.dictate()

    #expect(h.env.pasted.isEmpty)
    #expect(h.env.copied == ["wichtig"])
    #expect(h.indicator.state == .notPasted("Kein Textfeld aktiv – Text liegt in der Zwischenablage und im Verlauf"))
    #expect(h.controller.history.entries.first?.pasted == false)
    #expect(h.controller.status.notice == "Nicht eingefügt: Kein Textfeld aktiv")
    #expect(h.controller.status.phase == .idle)
    #expect(h.env.errors == ["paste skipped: Kein Textfeld aktiv"]) // V25: no text in the log
}

@MainActor @Test func failedPasteWithHistoryOffNamesOnlyTheClipboard() async {
    let h = await Harness { $0.historyEnabled = false }
    h.env.pasteOutcomes = [.notPasted("App reagiert nicht")]
    h.dictation.stopResult = .success("wichtig")
    await h.dictate()
    #expect(h.indicator.state == .notPasted("App reagiert nicht – Text liegt in der Zwischenablage"))
}

@MainActor @Test func historyEntryCanBeCopiedAndPastedAgain() async {
    let h = await Harness { $0.provider = .apple }
    h.env.cleanupResult = { _ in ("Hallo.", nil) }
    h.dictation.stopResult = .success("ähm hallo")
    await h.dictate()
    let id = h.controller.history.entries[0].id

    h.controller.copyHistoryEntry(id)
    h.controller.copyHistoryEntry(id, raw: true)
    #expect(h.env.copied == ["Hallo.", "ähm hallo"])

    h.controller.pasteHistoryEntry(id)
    await h.controller.settle()
    #expect(h.env.pasted == ["Hallo.", "Hallo."])
    #expect(h.indicator.state == .pasted(note: nil))
    #expect(h.controller.history.entries.count == 1) // pasting again adds no entry

    h.env.pasteOutcomes = [.notPasted("Kein Textfeld aktiv")]
    h.controller.pasteHistoryEntry(id)
    await h.controller.settle()
    #expect(h.indicator.state == .notPasted("Kein Textfeld aktiv – Text liegt in der Zwischenablage"))
}

@MainActor @Test func historyPasteWaitsUntilNoDictationRuns() async {
    let h = await Harness()
    h.dictation.stopResult = .success("eins")
    await h.dictate()
    let id = h.controller.history.entries[0].id
    h.tap.pressOption()
    h.controller.pasteHistoryEntry(id) // recording: ignored
    await h.controller.settle()
    #expect(h.env.pasted == ["eins"])
    h.tap.releaseOption()
    await h.controller.settle()
}

// MARK: language (F8)

@MainActor @Test func modelDownloadNamesTheLanguage() async {
    let h = await Harness()
    h.dictation.onAssetProgress(0.4)
    #expect(h.controller.status.title == "Blockiert – Sprachmodell Deutsch lädt 40%")
    h.tap.pressOption()
    #expect(h.indicator.state == .blocked("Sprachmodell Deutsch lädt 40%"))
    h.tap.releaseOption()
    await h.controller.settle()
}

@MainActor @Test func languagesAreLookedUpForTheMenu() async {
    let env = FakeEnvironment()
    let region = RegionSuggestion(regionName: "Deutschland", locale: Locale(identifier: "de-DE"))
    env.languages = SpeechLanguages(system: Locale(identifier: "en-US"), regionSuggestion: region, installed: ["en-US"])
    let h = await Harness(env: env)
    #expect(h.controller.languages?.system == Locale(identifier: "en-US"))
    #expect(h.controller.languages?.regionSuggestion == region)
    #expect(h.controller.status.notice == nil)

    h.controller.changeLocale("de-DE") // menu "Region Deutschland: Deutsch verwenden" sets it explicitly
    await h.controller.settle()
    #expect(h.controller.settings.locale == "de-DE")
    #expect(h.env.saved.last?.locale == "de-DE")
}

@MainActor @Test func systemLanguageWithoutSpeechModelSaysWhichIsUsed() async {
    let env = FakeEnvironment()
    env.languages = SpeechLanguages(system: Locale(identifier: "de-DE"), unsupportedPreferred: "Klingonisch")
    let h = await Harness(env: env)
    #expect(h.controller.status.notice == "Keine Spracherkennung für Klingonisch – Deutsch aktiv")

    let explicit = await Harness(env: env) { $0.locale = "en-US" } // an explicit choice needs no hint
    #expect(explicit.controller.status.notice == nil)
}

// MARK: long summaries (F10)

@MainActor @Test func longSummaryReportsEachPartToThePanel() async {
    let h = await Harness()
    h.meeting.summarySteps = [.part(1, of: 3), .part(2, of: 3), .part(3, of: 3), .merging]
    h.controller.toggleMeeting()
    await h.controller.settle()
    h.controller.toggleMeeting()
    await h.controller.settle()
    #expect(Array(h.meetingPanel.states.suffix(6)) == [
        .finishing, .summarizing(.part(1, of: 3)), .summarizing(.part(2, of: 3)), .summarizing(.part(3, of: 3)),
        .summarizing(.merging), .done(MeetingResult(file: h.meeting.file)),
    ])
    #expect(MeetingPanelState.summarizing(.part(2, of: 3)).message == "Zusammenfassung: Teil 2 von 3…")
}

@MainActor @Test func failedSummaryCanBeRetriedFromThePanel() async {
    let h = await Harness()
    h.meeting.summaryNote = "Zusammenfassung übersprungen: Apple-Intelligence-Modell lädt noch"
    h.controller.toggleMeeting()
    await h.controller.settle()
    h.controller.toggleMeeting()
    await h.controller.settle()
    let failed = MeetingResult(file: h.meeting.file, summaryNote: h.meeting.summaryNote, canRetrySummary: true)
    #expect(h.meetingPanel.state == .done(failed))

    h.meeting.summarySteps = [.whole]
    h.meeting.retryNotes = [nil] // model ready now
    h.meetingPanel.onRetry()
    h.meetingPanel.onRetry() // ⊥ second run
    await h.controller.settle()
    #expect(h.meeting.summaries == 2)
    #expect(Array(h.meetingPanel.states.suffix(2)) == [.summarizing(.whole), .done(MeetingResult(file: h.meeting.file))])

    h.meetingPanel.onRetry() // nothing left to retry
    await h.controller.settle()
    #expect(h.meeting.summaries == 2)
}

// MARK: background summary (review #7): the next meeting and dictation never wait for it

@MainActor @Test func dictationWorksWhileTheSummaryRuns() async {
    let h = await Harness()
    h.meeting.summarySteps = [.part(1, of: 4)]
    h.meeting.holdSummary = true
    h.controller.toggleMeeting()
    await h.controller.settle()
    h.controller.toggleMeeting()
    while h.meetingPanel.state != .summarizing(.part(1, of: 4)) { await Task.yield() }

    #expect(h.controller.status.phase == .idle)
    #expect(!h.controller.isStoppingMeeting) // menu item enabled
    h.dictation.stopResult = .success("während der Zusammenfassung")
    h.tap.pressOption()
    #expect(h.controller.status.phase == .recording)
    #expect(h.meetingPanel.state == .summarizing(.part(1, of: 4))) // the panel keeps the summary

    h.meeting.releaseSummary()
    h.tap.releaseOption()
    await h.controller.settle()
    #expect(h.env.pasted == ["während der Zusammenfassung"])
    #expect(h.meetingPanel.state == .done(MeetingResult(file: h.meeting.file)))
}

@MainActor @Test func nextMeetingStartsAtOnceAndCancelsTheSummary() async {
    let h = await Harness()
    h.meeting.summarySteps = [.whole]
    h.meeting.holdSummary = true
    h.controller.toggleMeeting()
    await h.controller.settle()
    h.controller.toggleMeeting()
    while h.meetingPanel.state != .summarizing(.whole) { await Task.yield() }

    h.controller.toggleMeeting() // back-to-back meeting
    #expect(h.controller.status.phase == .meeting)
    #expect(h.meetingPanel.state == .starting)
    h.meeting.releaseSummary() // a summary that was not cancelled would finish now
    await h.controller.settle()
    #expect(h.meeting.starts == 2)
    #expect(h.meeting.cancelledSummaries == 1)
    #expect(h.meetingPanel.state == .recording(MeetingLive())) // the cancelled summary leaves the new meeting's panel alone
    #expect(!h.meetingPanel.states.contains { if case .done = $0 { true } else { false } })
}

@MainActor @Test func cancelledSummaryOffersRetry() async {
    let h = await Harness()
    h.meeting.summarySteps = [.part(2, of: 9)]
    h.meeting.holdSummary = true
    h.controller.toggleMeeting()
    await h.controller.settle()
    h.controller.toggleMeeting()
    while h.meetingPanel.state != .summarizing(.part(2, of: 9)) { await Task.yield() }

    h.meetingPanel.onCancelSummary()
    await h.controller.settle()
    let cancelled = MeetingResult(file: h.meeting.file, summaryNote: "Zusammenfassung übersprungen: abgebrochen", canRetrySummary: true)
    #expect(h.meetingPanel.state == .done(cancelled))

    h.meeting.holdSummary = false
    h.meeting.retryNotes = [nil]
    h.meetingPanel.onRetry()
    await h.controller.settle()
    #expect(h.meeting.summaries == 2)
    #expect(h.meetingPanel.state == .done(MeetingResult(file: h.meeting.file)))
}

@MainActor @Test func retryOnAChangedFileKeepsItAndSaysWhy() async {
    let h = await Harness()
    h.meeting.summaryNote = "Zusammenfassung übersprungen: Timeout"
    h.controller.toggleMeeting()
    await h.controller.settle()
    h.controller.toggleMeeting()
    await h.controller.settle()

    h.meeting.summaryError = FakeError("Datei wurde inzwischen geändert")
    h.tap.pressOption() // a dictation runs meanwhile and must not be touched
    h.meetingPanel.onRetry()
    await h.controller.settle()
    let reason = "Zusammenfassung nicht geschrieben: Datei wurde inzwischen geändert"
    #expect(h.meetingPanel.state == .done(MeetingResult(file: h.meeting.file, summaryNote: reason)))
    #expect(h.controller.status.notice == reason)
    #expect(h.controller.status.phase == .recording)
    h.tap.releaseOption()
    await h.controller.settle()
}
