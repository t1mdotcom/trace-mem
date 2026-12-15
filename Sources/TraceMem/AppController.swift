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

/// Push-to-talk speech recognition (`Dictation`).
@MainActor protocol DictationEngine: AnyObject {
    /// Mic level in dB or nil when not recording.
    var level: Float? { get }
    var onUpdate: (String) -> Void { get set }
    var onAssetProgress: (Double) -> Void { get set }
    func ensureAssets(locale: Locale) async throws
    func start(locale: Locale, inputDeviceUID: String?) async throws
    func stop() async throws -> String
    func cancel() async
}

/// Meeting recording into a Markdown file (`MeetingSession`).
@MainActor protocol MeetingRecorder: AnyObject {
    var isRunning: Bool { get }
    var onWarning: (String?) -> Void { get set }
    func start(locale: Locale, inputDeviceUID: String?) async throws
    func stop(settings: Settings) async throws -> URL
}

/// Floating recording HUD (`IndicatorPanel`).
@MainActor protocol RecordingIndicator: AnyObject {
    func show(status: String, level: @escaping @MainActor () -> Float?)
    func update(text: String)
    func hide()
}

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

/// Stateless side effects: locale lookup, files, cleanup providers, pasteboard, workspace, log.
@MainActor protocol AppEnvironment: AnyObject {
    func resolveLocale(_ preferred: String?) async -> Locale
    func loadVocabulary() throws -> Vocabulary
    func cleanup(_ text: String, terms: [String], settings: Settings) async -> (text: String, failure: Cleanup.Failure?)
    func paste(_ text: String) async
    func open(_ url: URL)
    func save(_ settings: Settings) throws
    func logError(_ message: String)
}

// MARK: controller

/// Flow and state of the app without UI (V26): dictation start/stop, meeting start/stop, status (V19),
/// hotkey matching (V21), capture window lifecycle (V22). `AppDelegate` renders `status` and forwards menu actions.
@MainActor
final class AppController {
    private(set) var status = AppStatus() {
        didSet { onChange() }
    }
    var settings: Settings {
        didSet {
            if oldValue.hotkey != settings.hotkey { matcher = HotkeyMatcher(binding: settings.hotkey) }
            persistSettings()
            onChange()
        }
    }
    /// Meeting file is being finalized (summary can take a while); the menu item is disabled meanwhile.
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
    private let hotkey: HotkeyEventSource
    private let capture: HotkeyCaptureUI
    private let env: AppEnvironment
    private var matcher: HotkeyMatcher
    private var startTask: Task<Void, Never>?
    private var assetGeneration = 0
    private var assetsInstalling = false
    /// Async flows in progress, so `settle()` can wait for them.
    private var work: [Int: Task<Void, Never>] = [:]
    private var workCounter = 0

    init(settings: Settings, dictation: DictationEngine, meeting: MeetingRecorder, indicator: RecordingIndicator,
         hotkey: HotkeyEventSource, capture: HotkeyCaptureUI, env: AppEnvironment) {
        self.settings = settings
        self.dictation = dictation
        self.meeting = meeting
        self.indicator = indicator
        self.hotkey = hotkey
        self.capture = capture
        self.env = env
        matcher = HotkeyMatcher(binding: settings.hotkey)

        dictation.onUpdate = { [indicator] text in indicator.update(text: text) }
        dictation.onAssetProgress = { [unowned self] p in
            if p < 1 { status.setBlocker(.model, "Sprachmodell lädt \(Int(p * 100))%") }
        }
        meeting.onWarning = { [unowned self] msg in status.notice = msg } // nil clears
        hotkey.onEvent = { [unowned self] event in handleHotkey(event) }
    }

    /// App finished launching: show a settings load problem (V24), install the speech model (V6).
    func launch(settingsWarning: String?) {
        if let settingsWarning {
            env.logError("settings: \(settingsWarning)")
            status.notice = settingsWarning
        }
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

    func changeLocale(_ identifier: String?) {
        settings.locale = identifier
        installAssets()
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

    /// V24: save errors show up in the status line.
    private func persistSettings() {
        do { try env.save(settings) }
        catch {
            env.logError("settings save: \(error)")
            status.notice = "Einstellungen nicht gespeichert: \(error.localizedDescription)"
        }
    }

    /// V6: install the speech model for the current locale; blocks dictation until done or failed.
    private func installAssets() {
        assetGeneration += 1
        let generation = assetGeneration
        assetsInstalling = true
        spawn { [unowned self] in
            var reason: String?
            do { try await dictation.ensureAssets(locale: await env.resolveLocale(settings.locale)) }
            catch {
                env.logError("speech model: \(error)")
                reason = "Sprachmodell: \(error.localizedDescription)"
            }
            guard generation == assetGeneration else { return } // superseded by a locale change
            assetsInstalling = false
            status.setBlocker(.model, reason)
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

    // MARK: pipeline (T9): hold → record → release → finalize → inject

    private func startRecording() {
        guard status.canStart, startTask == nil else { retryFailedModelInstall(); return } // V11
        status.notice = nil
        status.phase = .recording
        indicator.show(status: "…", level: { [unowned self] in dictation.level })
        startTask = spawn { [unowned self] in
            do { try await dictation.start(locale: await env.resolveLocale(settings.locale), inputDeviceUID: settings.inputDeviceUID) }
            catch {
                startTask = nil // V19: a failed start must not keep blocking the next one
                fail("Aufnahme: \(error.localizedDescription)")
                indicator.hide()
            }
        }
    }

    private func stopRecording() {
        guard status.phase == .recording else { return }
        status.phase = .transcribing
        spawn { [unowned self] in
            await startTask?.value // short press: wait until start finished (V5)
            startTask = nil
            do {
                let raw = try await dictation.stop()
                let vocabulary = loadVocabulary()
                var text = vocabulary.apply(to: raw) // V17: before cleanup, so the V2 fallback is corrected too
                if !text.isEmpty, settings.provider != .none {
                    status.phase = .cleanup
                    indicator.update(text: "Korrigiere…")
                    let r = await env.cleanup(text, terms: vocabulary.terms, settings: settings)
                    text = r.text
                    if let f = r.failure { status.notice = "Korrektur übersprungen: \(f.description)" }
                }
                indicator.hide()
                if !text.isEmpty { await env.paste(text) }
                if status.phase == .transcribing || status.phase == .cleanup { status.phase = .idle }
            } catch {
                indicator.hide()
                fail("Transkription: \(error.localizedDescription)")
            }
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

    /// V19: report and return to idle; the next hotkey press starts again.
    private func fail(_ message: String) {
        env.logError(message)
        status.fail(message)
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

    // MARK: meeting mode (T15/T16)

    func toggleMeeting() {
        if meeting.isRunning {
            isStoppingMeeting = true
            spawn { [unowned self] in
                do {
                    let url = try await meeting.stop(settings: settings)
                    env.open(url)
                    status.notice = nil
                    status.phase = .idle
                } catch { fail("Meeting: \(error.localizedDescription)") }
                isStoppingMeeting = false
            }
        } else {
            guard status.canStart else { retryFailedModelInstall(); return } // V11
            status.notice = nil
            status.phase = .meeting
            spawn { [unowned self] in
                do { try await meeting.start(locale: await env.resolveLocale(settings.locale), inputDeviceUID: settings.inputDeviceUID) }
                catch { fail("Meeting: \(error.localizedDescription)") }
            }
        }
    }
}
