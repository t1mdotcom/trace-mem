import CoreGraphics
import Foundation

// MARK: ports (V26): everything the flow touches outside pure logic. Fakes implement these in tests.

/// One event from the global key tap, already on the main thread.
struct HotkeyEvent: Equatable, Sendable {
    var type: CGEventType
    var keyCode: UInt16
    var flags: UInt64
    var autorepeat = false
}

/// Push-to-talk speech recognition (`Dictation`). Band levels for the HUD go straight to the panel (`SpectrumFeed`).
@MainActor protocol DictationEngine: AnyObject {
    var onUpdate: (String) -> Void { get set }
    var onAssetProgress: (Double) -> Void { get set }
    func ensureAssets(locale: Locale) async throws
    func start(locale: Locale, inputDeviceUID: String?) async throws
    func stop() async throws -> String
    func cancel() async
}

/// Meeting recording into a Markdown file (`MeetingSession`). Band levels go straight to the meeting panel.
@MainActor protocol MeetingRecorder: AnyObject {
    var isRunning: Bool { get }
    /// A source turned silent or was heard again (V32; checked on the host clock, also without buffers).
    var onSilence: (SilenceChange) -> Void { get set }
    /// A final line of either source was transcribed.
    var onSegment: (TranscriptWriter.Segment) -> Void { get set }
    /// Summary step during `summarize`: whole transcript, part x of n, merging (F10).
    var onSummaryProgress: (SummaryProgress) -> Void { get set }
    func start(locale: Locale, inputDeviceUID: String?) async throws
    /// Finalizes the transcript and writes the file without a summary; the transcript stays in memory.
    func stop() async throws -> URL
    /// Summary of the last stopped meeting, also for "Wiederholen"; rewrites the file unless it changed meanwhile.
    /// Cancelling the calling task stops it: the file says so and the result offers a retry.
    func summarize(settings: Settings) async throws -> MeetingResult
    /// Equalizer bands of `source` at monotonic time `now`; empty while no meeting runs (V27, V34).
    func levels(_ source: MeetingSource, at now: Double) -> [Float]
}

/// Floating recording HUD (`IndicatorPanel`). `show` makes it visible; terminal states hide themselves (V28).
@MainActor protocol RecordingIndicator: AnyObject {
    func show(_ state: IndicatorState)
    /// Live transcript; stays visible through the later states (O3).
    func update(text: String)
    func hide()
}

/// Movable meeting panel (`MeetingPanel`, O11). Visible from meeting start until the result is dismissed.
@MainActor protocol MeetingIndicator: AnyObject {
    /// Stop button.
    var onStop: () -> Void { get set }
    /// "Datei öffnen" button in the done state.
    var onOpen: () -> Void { get set }
    /// "Wiederholen" button in the done state when the summary failed.
    var onRetry: () -> Void { get set }
    /// "Abbrechen" button while summarizing.
    var onCancelSummary: () -> Void { get set }
    func show(_ state: MeetingPanelState)
    func hide()
}

/// Short feedback sounds around a recording (optional, `Settings.feedbackSounds`).
enum SoundCue: Sendable { case start, stop }

/// Global key tap (`HotkeyTap`). Delivers raw events; matching happens in the controller.
@MainActor protocol HotkeyEventSource: AnyObject {
    /// Returns true to swallow the event (V13).
    var onEvent: (HotkeyEvent) -> Bool { get set }
    var isActive: Bool { get }
    @discardableResult func start() -> Bool
    func stop()
}

/// "Hotkey ändern" window (`HotkeyCapturePanel`).
@MainActor protocol HotkeyCaptureUI: AnyObject {
    var isCapturing: Bool { get }
    /// V22: `onResult` runs exactly once, whichever way the capture ends (nil = cancelled).
    func show(current: HotkeyBinding, onResult: @escaping @MainActor (HotkeyBinding?) -> Void)
    func present()
}

/// Stateless side effects: locale lookup, files, cleanup providers, pasteboard, workspace, sounds, notifications, log.
@MainActor protocol AppEnvironment: AnyObject {
    func resolveLocale(_ preferred: String?) async -> Locale
    /// "System" language, region alternative and installed models for the language menu (F8).
    func speechLanguages() async -> SpeechLanguages
    func loadVocabulary() throws -> Vocabulary
    func cleanup(_ text: String, terms: [String], settings: Settings) async -> (text: String, failure: Cleanup.Failure?)
    /// ⌘V into the focused app; `notPasted` leaves the text on the clipboard (V35).
    func paste(_ text: String) async -> PasteOutcome
    func copy(_ text: String)
    /// App that receives the next paste, for the history.
    func frontmostAppName() -> String?
    /// `history.json` (I.history): missing → empty. Keeps the newest `limit` entries.
    func loadHistory(limit: Int) throws -> DictationHistory
    func saveHistory(_ history: DictationHistory) throws
    func deleteHistory() throws
    func open(_ url: URL)
    func save(_ settings: Settings) throws
    func play(_ cue: SoundCue)
    /// Error notifications permission as the system reports it right now (read without prompting, V30), so a
    /// permission changed in System Settings counts without a restart.
    func currentNotificationPermission() async -> NotificationPermission
    /// Shows the system prompt if the user has not answered it yet (V30: only when the user switches the option on,
    /// never at launch or during a failure).
    func requestNotificationPermission()
    /// System notification for a failed action (V28); only called when the option is on and permission granted.
    func notifyError(_ message: String)
    func logError(_ message: String)
}

enum NotificationPermission: Sendable { case undetermined, granted, denied }

/// Result of "Jetzt testen" in the settings window.
struct CleanupTrial: Equatable, Sendable {
    /// Sample after the vocabulary, as the provider received it.
    var input: String
    /// Cleaned text, or `input` when the provider failed (V2).
    var output: String
    var failure: Cleanup.Failure?
    var seconds: Double
}

// MARK: controller

/// Flow and state of the app without UI (V26): dictation start/stop, meeting start/stop, status (V19),
/// hotkey matching (V21), capture window lifecycle (V22). `AppDelegate` renders `status` and forwards menu actions.
@MainActor
final class AppController {
    private(set) var status = AppStatus() {
        didSet { onChange() }
    }
    /// Every assignment from the menu or the settings window lands here. V39: only a real change is saved and acted
    /// on, so re-setting a value (a binding refresh, opening the window) never rewrites settings.json.
    var settings: Settings {
        didSet {
            guard settings != oldValue else { return }
            if oldValue.hotkey != settings.hotkey { matcher = HotkeyMatcher(binding: settings.hotkey) }
            persistSettings()
            if !oldValue.errorNotifications, settings.errorNotifications { askForNotificationPermission() }
            if oldValue.historyEnabled, !settings.historyEnabled { clearHistory() } // V35: off = nothing kept
            if oldValue.historyLimit != settings.historyLimit { applyHistoryLimit() }
            onChange()
        }
    }
    /// Reason the last settings save failed (V24); nil after a successful save. The settings window shows it.
    private(set) var settingsSaveError: String?
    /// Last dictations, newest first (menu "Letzte Diktate"); empty while the history is off.
    private(set) var history = DictationHistory() {
        didSet { onChange() }
    }
    /// Language menu data; nil until looked up after launch.
    private(set) var languages: SpeechLanguages? {
        didSet { onChange() }
    }
    /// Meeting transcript is being finalized; the menu item is disabled meanwhile. The summary runs afterwards in
    /// the background (`summaryTask`) and blocks neither the next meeting nor a dictation.
    private(set) var isStoppingMeeting = false {
        didSet { onChange() }
    }
    /// The meeting menu item ends the meeting (phase set as soon as the start begins).
    var isMeetingActive: Bool { status.phase == .meeting }
    /// Status, settings or meeting state changed → re-render menu and icon.
    var onChange: () -> Void = {}

    private let dictation: DictationEngine
    private let meeting: MeetingRecorder
    private let indicator: RecordingIndicator
    private let meetingPanel: MeetingIndicator
    private var meetingStart: Task<Void, Never>?
    private var meetingLive = MeetingLive()
    /// Finished meeting shown in the panel until the file is opened or the panel closed.
    private var meetingResult: MeetingResult?
    /// Background summary of the last meeting (F10); cancelled by the panel or the next meeting.
    private var summaryTask: Task<Void, Never>?
    /// Bumped whenever a summary is started or superseded, so a cancelled one leaves the panel alone.
    private var summaryGeneration = 0
    private let hotkey: HotkeyEventSource
    private let capture: HotkeyCaptureUI
    private let env: AppEnvironment
    private var matcher: HotkeyMatcher
    private var startTask: Task<Void, Never>?
    private var assetGeneration = 0
    private var assetsInstalling = false {
        didSet { onChange() }
    }
    /// The speech model for the current language is being checked or downloaded (settings window, V6).
    var isInstallingModel: Bool { assetsInstalling }
    /// Download progress 0…1 of that model; nil while only checking or when nothing downloads.
    private(set) var modelProgress: Double?
    /// Language of the model being installed, for the progress text.
    private var installingLanguage = ""
    /// Async flows in progress, so `settle()` can wait for them.
    private var work: [Int: Task<Void, Never>] = [:]
    private var workCounter = 0

    init(settings: Settings, dictation: DictationEngine, meeting: MeetingRecorder, indicator: RecordingIndicator,
         meetingPanel: MeetingIndicator, hotkey: HotkeyEventSource, capture: HotkeyCaptureUI, env: AppEnvironment) {
        self.settings = settings
        self.dictation = dictation
        self.meeting = meeting
        self.indicator = indicator
        self.meetingPanel = meetingPanel
        self.hotkey = hotkey
        self.capture = capture
        self.env = env
        matcher = HotkeyMatcher(binding: settings.hotkey)
        history = DictationHistory(limit: settings.historyLimit)

        dictation.onUpdate = { [indicator] text in indicator.update(text: text) }
        dictation.onAssetProgress = { [unowned self] p in
            guard p < 1 else { return }
            modelProgress = p
            status.setBlocker(.model, "Sprachmodell \(installingLanguage) lädt \(Int(p * 100))%")
        }
        meeting.onSilence = { [unowned self] change in meetingSilence(change) }
        meeting.onSegment = { [unowned self] segment in meetingSegment(segment) }
        meeting.onSummaryProgress = { [unowned self] p in if summaryTask != nil { meetingPanel.show(.summarizing(p)) } }
        meetingPanel.onStop = { [unowned self] in toggleMeeting() }
        meetingPanel.onOpen = { [unowned self] in openMeetingFile() }
        meetingPanel.onRetry = { [unowned self] in retrySummary() }
        meetingPanel.onCancelSummary = { [unowned self] in summaryTask?.cancel() }
        hotkey.onEvent = { [unowned self] event in handleHotkey(event) }
    }

    /// App finished launching: show a settings load problem (V24), load the history, install the speech model (V6).
    func launch(settingsWarning: String?) {
        if let settingsWarning {
            env.logError("settings: \(settingsWarning)")
            status.notice = settingsWarning
        }
        loadHistory()
        installAssets()
    }

    /// Permission state from the system (V4). The tap needs Accessibility; it starts once that is granted, but not
    /// while the capture window is open (V22: the capture callback restarts it).
    func permissionsChanged(allGranted: Bool, accessibilityGranted: Bool) {
        status.setBlocker(.permission, allGranted ? nil : "Berechtigung fehlt")
        if accessibilityGranted, !hotkey.isActive, !capture.isCapturing { hotkey.start() }
    }

    /// Transient problem from a menu action; shown in the status line, never blocks (V19).
    func showNotice(_ notice: String) { status.notice = notice }

    /// Menu "Sprache" and the settings window; the same language again changes nothing (V39).
    func changeLocale(_ identifier: String?) {
        guard identifier != settings.locale else { return }
        settings.locale = identifier
        installAssets()
    }

    /// Settings window "Modell laden" / "Erneut versuchen": installs the model of the current language (V6).
    func installSpeechModel() {
        guard !assetsInstalling else { return }
        installAssets()
    }

    /// Menu "Mikrofon" and the settings window (V15). `connectedName` = name of the device if plugged in; a chosen
    /// device keeps its saved name while unplugged, so it can still be listed as "(nicht verbunden)" (O7).
    func selectMicrophone(uid: String?, connectedName: String?) {
        var s = settings
        s.inputDeviceName = connectedName ?? (uid != nil && uid == settings.inputDeviceUID ? settings.inputDeviceName : nil)
        s.inputDeviceUID = uid
        settings = s
    }

    /// Settings window "Jetzt testen": the sample through vocabulary and the current cleanup provider, like a
    /// dictation but without paste, HUD or status change. Only text reaches a CLI provider (V1).
    func tryCleanup(_ sample: String) async -> CleanupTrial {
        let vocabulary = loadVocabulary()
        let input = vocabulary.apply(to: sample)
        let clock = ContinuousClock()
        let start = clock.now
        let r = await env.cleanup(input, terms: vocabulary.terms, settings: settings)
        let elapsed = start.duration(to: clock.now).components
        return CleanupTrial(input: input, output: r.text, failure: r.failure,
                            seconds: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
    }

    /// Waits until every async flow started so far, and those it starts, has finished.
    func settle() async {
        while let task = work.values.first { await task.value }
    }

    @discardableResult
    private func spawn(_ body: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        workCounter += 1
        let id = workCounter
        let task = Task {
            await body()
            work[id] = nil
        }
        work[id] = task
        return task
    }

    /// V24: save errors show up in the status line and in the settings window.
    private func persistSettings() {
        do {
            try env.save(settings)
            settingsSaveError = nil
        } catch {
            env.logError("settings save: \(error)")
            settingsSaveError = "Einstellungen nicht gespeichert: \(error.localizedDescription)"
            status.notice = settingsSaveError
        }
    }

    /// V6: install the speech model for the current locale; blocks dictation until done or failed. The reason names
    /// the language (F8), so a model for the wrong language is visible in the menu and on the HUD.
    private func installAssets() {
        assetGeneration += 1
        let generation = assetGeneration
        assetsInstalling = true
        modelProgress = nil
        spawn { [unowned self] in
            var reason: String?
            let locale = await env.resolveLocale(settings.locale)
            installingLanguage = SpeechLanguage.name(locale)
            do { try await dictation.ensureAssets(locale: locale) }
            catch {
                env.logError("speech model: \(error)")
                reason = "Sprachmodell \(SpeechLanguage.name(locale)): \(error.localizedDescription)"
            }
            guard generation == assetGeneration else { return } // superseded by a locale change
            modelProgress = nil
            assetsInstalling = false
            status.setBlocker(.model, reason)
            await refreshLanguages()
        }
    }

    /// F8: "System" without any preferred language that has speech recognition says so; the menu shows the rest.
    private func refreshLanguages() async {
        let found = await env.speechLanguages()
        languages = found
        if settings.locale == nil, let wanted = found.unsupportedPreferred {
            status.notice = "Keine Spracherkennung für \(wanted) – \(SpeechLanguage.name(found.system)) aktiv"
        }
    }

    // MARK: hotkey (V21): the matcher decides toggle start/stop from the real recording state

    private func handleHotkey(_ e: HotkeyEvent) -> Bool {
        let r = matcher.handle(type: e.type, keyCode: e.keyCode, flags: e.flags, autorepeat: e.autorepeat,
                               isRecording: status.phase == .recording)
        switch r.action {
        case .start: startRecording()
        case .stop: stopRecording()
        case .cancel: cancelRecording()
        case .none: break
        }
        return r.consume
    }

    /// V19: a failed model install is retried by the next hotkey press or meeting start, not only after a restart.
    private func retryFailedModelInstall() {
        if status.phase == .idle, status.blockers[.model] != nil, !assetsInstalling { installAssets() }
    }

    // MARK: pipeline (T9): hold → record → release → finalize → inject. HUD: listening → transcribing → cleanup →
    // pasted | empty | failed (V28)

    private func startRecording() {
        guard status.canStart, startTask == nil else { // V11
            if status.phase == .idle, startTask == nil, let reason = status.blockerReason {
                indicator.show(.blocked(reason)) // V28: a press is never answered with nothing
            }
            retryFailedModelInstall()
            return
        }
        status.notice = nil
        status.phase = .recording
        indicator.show(.listening)
        if settings.feedbackSounds { env.play(.start) }
        startTask = spawn { [unowned self] in
            do { try await dictation.start(locale: await env.resolveLocale(settings.locale), inputDeviceUID: settings.inputDeviceUID) }
            catch {
                startTask = nil // V19: a failed start must not keep blocking the next one
                fail("Aufnahme: \(error.localizedDescription)")
            }
        }
    }

    private func stopRecording() {
        guard status.phase == .recording else { return }
        status.phase = .transcribing
        indicator.show(.transcribing)
        if settings.feedbackSounds { env.play(.stop) }
        spawn { [unowned self] in
            await startTask?.value // short press: wait until start finished (V5)
            startTask = nil
            guard status.phase == .transcribing else { return } // the start failed and already reported why
            do {
                let raw = try await dictation.stop()
                let vocabulary = loadVocabulary()
                var text = vocabulary.apply(to: raw) // V17: before cleanup, so the V2 fallback is corrected too
                if !text.isEmpty, settings.provider != .none {
                    status.phase = .cleanup
                    indicator.show(.cleanup)
                    let r = await env.cleanup(text, terms: vocabulary.terms, settings: settings)
                    text = r.text
                    if let f = r.failure { status.notice = "Korrektur übersprungen: \(f.description)" }
                }
                if text.isEmpty {
                    indicator.show(.empty)
                } else {
                    let app = env.frontmostAppName()
                    let outcome = await env.paste(text)
                    remember(HistoryEntry(date: Date(), raw: raw, text: text, app: app, pasted: outcome == .pasted))
                    indicator.update(text: text)
                    switch outcome {
                    case .pasted: indicator.show(.pasted(note: status.notice)) // notice: cleanup skipped | vocabulary
                    case .notPasted(let reason): notPasted(reason, inHistory: settings.historyEnabled)
                    }
                }
                if status.phase == .transcribing || status.phase == .cleanup { status.phase = .idle }
            } catch {
                fail("Transkription: \(error.localizedDescription)")
            }
        }
    }

    /// V35: no target for ⌘V → the text is on the clipboard (and in the history); HUD and status line say so.
    private func notPasted(_ reason: String, inHistory: Bool) {
        env.logError("paste skipped: \(reason)") // V25: reason only
        status.notice = "Nicht eingefügt: \(reason)"
        indicator.show(.notPasted("\(reason) – Text liegt in der Zwischenablage\(inHistory ? " und im Verlauf" : "")"))
    }

    // MARK: history (I.history, V35): local only, bounded, never logged

    private func loadHistory() {
        guard settings.historyEnabled else {
            deleteHistoryFile() // switched off in settings.json while the app was closed
            return
        }
        do { history = try env.loadHistory(limit: settings.historyLimit) }
        catch {
            env.logError("history load: \(error.localizedDescription)")
            status.notice = "Verlauf nicht lesbar (\(error.localizedDescription)) – neu begonnen"
        }
    }

    private func remember(_ entry: HistoryEntry) {
        guard settings.historyEnabled else { return }
        history.add(entry)
        saveHistory()
    }

    private func saveHistory() {
        do { try env.saveHistory(history) }
        catch {
            env.logError("history save: \(error.localizedDescription)")
            status.notice = "Verlauf nicht gespeichert: \(error.localizedDescription)"
        }
    }

    /// Settings window "Anzahl": a smaller limit drops the oldest entries from memory and file right away.
    private func applyHistoryLimit() {
        let before = history.entries.count
        history.setLimit(settings.historyLimit)
        if settings.historyEnabled, history.entries.count != before { saveHistory() }
    }

    /// Menu "Verlauf löschen" and switching the history off.
    func clearHistory() {
        history.clear()
        deleteHistoryFile()
    }

    private func deleteHistoryFile() {
        do { try env.deleteHistory() }
        catch {
            env.logError("history delete: \(error.localizedDescription)")
            status.notice = "Verlauf nicht gelöscht: \(error.localizedDescription)"
        }
    }

    /// Menu "Kopieren" / "Rohtext kopieren".
    func copyHistoryEntry(_ id: HistoryEntry.ID, raw: Bool = false) {
        guard let entry = history.entry(id) else { return }
        env.copy(raw ? entry.raw : entry.text)
    }

    /// Menu "Erneut einfügen": into whatever app has the focus now. Not while a dictation runs (its HUD and paste).
    func pasteHistoryEntry(_ id: HistoryEntry.ID) {
        guard let entry = history.entry(id), status.phase == .idle || status.phase == .meeting else { return }
        spawn { [unowned self] in
            let outcome = await env.paste(entry.text)
            switch outcome {
            case .pasted: indicator.show(.pasted(note: nil))
            case .notPasted(let reason): notPasted(reason, inHistory: false)
            }
            indicator.update(text: entry.text)
        }
    }

    /// V20: the modifier-only hotkey was part of a key combo (⌥L = @) → discard the recording, ⊥ inject.
    private func cancelRecording() {
        guard status.phase == .recording else { return }
        status.phase = .transcribing
        spawn { [unowned self] in
            await startTask?.value
            startTask = nil
            await dictation.cancel()
            indicator.hide()
            if status.phase == .transcribing { status.phase = .idle }
        }
    }

    /// V19: report and return to idle; the next hotkey press starts again. V28: also on the HUD and, if wanted and
    /// allowed, as a notification, because the menu bar may be hidden. Never prompts for permission here (V30).
    private func fail(_ message: String) {
        env.logError(message)
        status.fail(message)
        indicator.show(.failed(message))
        if settings.errorNotifications { notifyIfAllowed(message) }
    }

    /// V30: switched on in the menu, the one moment we may prompt, and only if the user never answered.
    private func askForNotificationPermission() {
        spawn { [unowned self] in
            guard await env.currentNotificationPermission() == .undetermined, settings.errorNotifications else { return }
            env.requestNotificationPermission()
        }
    }

    /// V28: checks the permission right before posting; never prompts (V30).
    private func notifyIfAllowed(_ message: String) {
        spawn { [unowned self] in
            if await env.currentNotificationPermission() == .granted { env.notifyError(message) }
        }
    }

    /// V18: unreadable file → reason in the status line, dictation continues uncorrected.
    private func loadVocabulary() -> Vocabulary {
        do { return try env.loadVocabulary() }
        catch {
            env.logError("vocabulary: \(error)")
            status.notice = "Wörterbuch: \(error.localizedDescription)"
            return Vocabulary()
        }
    }

    // MARK: hotkey capture (V22)

    func changeHotkey() {
        // already open: restarting would report the old capture and re-enable the tap mid-capture
        guard !capture.isCapturing else { capture.present(); return }
        hotkey.stop() // don't trigger recordings while capturing
        matcher.reset() // key-up events are missed while the tap is off
        capture.show(current: settings.hotkey) { [unowned self] binding in // V22: called on every way out
            if var b = binding {
                b.mode = settings.hotkey.mode
                settings.hotkey = b
            }
            hotkey.start()
        }
    }

    // MARK: meeting mode (T15/T16) and panel (O11): starting → recording → finishing → (summarizing) → done

    /// V32: nothing ever heard from a source → likely a missing permission or a muted input; say so in the status
    /// line until the source is heard. The panel shows every silent source.
    static func silenceNotice(_ source: MeetingSource) -> String {
        switch source {
        case .me: "Mikrofon stumm – Eingang prüfen"
        case .others: "Systemaudio stumm – Freigabe in Systemeinstellungen prüfen"
        }
    }

    private func meetingSilence(_ change: SilenceChange) {
        guard status.phase == .meeting else { return }
        let notice = Self.silenceNotice(change.source)
        if change.silent, change.neverHeard {
            status.notice = notice
        } else if !change.silent, status.notice == notice {
            status.notice = nil
        }
        meetingLive.silent[change.source] = change.silent ? change.neverHeard : nil
        showMeetingLive()
    }

    private func meetingSegment(_ segment: TranscriptWriter.Segment) {
        guard status.phase == .meeting, let source = MeetingSource(rawValue: segment.speaker) else { return }
        meetingLive.lines[source, default: 0] += 1
        showMeetingLive()
    }

    /// Recording updates only while recording: not during the start, not after stop was pressed.
    private func showMeetingLive() {
        guard status.phase == .meeting, meetingStart == nil, !isStoppingMeeting else { return }
        meetingPanel.show(.recording(meetingLive))
    }

    /// Menu item, panel stop button and the notify hook. A stop during the start waits for the start.
    func toggleMeeting() {
        guard !isStoppingMeeting else { return }
        if status.phase == .meeting { stopMeeting() } else { startMeeting() }
    }

    /// Panel button: open the finished file and dismiss the panel.
    func openMeetingFile() {
        guard let result = meetingResult else { return }
        env.open(result.file)
        meetingPanel.hide()
        meetingResult = nil
    }

    /// Panel button after a failed or cancelled summary (model still loading, timeout, CLI error): try again with
    /// the current provider, in the background like the first run.
    func retrySummary() {
        guard let previous = meetingResult, previous.canRetrySummary, summaryTask == nil, status.phase != .meeting else { return }
        summarize(file: previous.file)
    }

    /// Runs the summary in the background and shows the result in the panel. A thrown error (file changed
    /// meanwhile) keeps the file, says why in the panel and the status line, and leaves a dictation alone.
    private func summarize(file: URL) {
        summaryGeneration += 1
        let generation = summaryGeneration
        summaryTask = spawn { [unowned self] in
            let result: MeetingResult
            do { result = try await meeting.summarize(settings: settings) }
            catch {
                let reason = "Zusammenfassung nicht geschrieben: \(error.localizedDescription)"
                env.logError(reason)
                if generation == summaryGeneration { status.notice = reason }
                result = MeetingResult(file: file, summaryNote: reason)
            }
            guard generation == summaryGeneration else { return } // superseded by a new meeting: the panel is its
            summaryTask = nil
            meetingResult = result
            meetingPanel.show(.done(result))
        }
    }

    private func startMeeting() {
        guard status.canStart else { retryFailedModelInstall(); return } // V11
        if let summaryTask { // the file already holds the transcript; it notes the cancelled summary
            summaryTask.cancel()
            self.summaryTask = nil
            summaryGeneration += 1
        }
        status.notice = nil
        status.phase = .meeting
        meetingLive = MeetingLive()
        meetingResult = nil
        meetingPanel.show(.starting)
        meetingStart = spawn { [unowned self] in
            do {
                try await meeting.start(locale: await env.resolveLocale(settings.locale), inputDeviceUID: settings.inputDeviceUID)
                meetingStart = nil
                if !isStoppingMeeting { showMeetingLive() }
            } catch {
                meetingStart = nil
                meetingPanel.hide()
                fail("Meeting: \(error.localizedDescription)")
            }
        }
    }

    /// The transcript is final once `stop` returns: meeting and dictation are free again while the summary runs.
    private func stopMeeting() {
        isStoppingMeeting = true
        meetingPanel.show(.finishing)
        spawn { [unowned self] in
            await meetingStart?.value
            defer { isStoppingMeeting = false }
            guard status.phase == .meeting, meeting.isRunning else { return } // the start failed and said why
            do {
                let file = try await meeting.stop()
                status.notice = nil
                status.phase = .idle
                meetingResult = MeetingResult(file: file)
                summarize(file: file)
            } catch {
                meetingPanel.hide()
                fail("Meeting: \(error.localizedDescription)")
            }
        }
    }
}
