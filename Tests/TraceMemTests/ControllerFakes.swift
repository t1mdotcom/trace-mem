import CoreGraphics
import Foundation
import Testing
@testable import TraceMem

// V26: fakes for the controller flow tests (AppControllerTests, SettingsModelTests). No microphone, Speech,
// pasteboard, tap or window; no files touched.

struct FakeError: LocalizedError {
    var errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

@MainActor final class FakeDictation: DictationEngine {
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

@MainActor final class FakeMeeting: MeetingRecorder {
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

@MainActor final class FakeMeetingPanel: MeetingIndicator {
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

@MainActor final class FakeIndicator: RecordingIndicator {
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

@MainActor final class FakeTap: HotkeyEventSource {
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

@MainActor final class FakeCapture: HotkeyCaptureUI {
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

@MainActor final class FakeEnvironment: AppEnvironment {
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
    func loadHistory(limit: Int) throws -> DictationHistory {
        if let historyLoadError { throw historyLoadError }
        return DictationHistory(historyFile?.entries ?? [], limit: limit)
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

@MainActor struct Harness {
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

