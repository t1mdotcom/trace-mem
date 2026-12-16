import AppKit
import UserNotifications

/// Real side effects for `AppController`: Speech locale lookup, files, cleanup providers, pasteboard, workspace,
/// sounds, notifications, log.
@MainActor
final class SystemEnvironment: AppEnvironment {
    /// settings.json exists but could not be parsed → copy it aside before the first save (V24).
    private var settingsUnreadable: Bool
    /// Quiet system sounds; one instance each so a quick start/stop restarts instead of overlapping.
    private let sounds: [SoundCue: NSSound] = {
        var s: [SoundCue: NSSound] = [:]
        for (cue, name) in [(SoundCue.start, "Tink"), (.stop, "Pop")] {
            guard let sound = NSSound(named: name) else { continue }
            sound.volume = 0.25
            s[cue] = sound
        }
        return s
    }()

    private var notificationPromptShown = false
    /// UNUserNotificationCenter raises an ObjC exception in a process without a bundle (harness, `swift run`).
    private let canNotify = Bundle.main.bundleIdentifier != nil

    init(settingsUnreadable: Bool) { self.settingsUnreadable = settingsUnreadable }

    func resolveLocale(_ preferred: String?) async -> Locale { await Dictation.resolveLocale(preferred) }

    func speechLanguages() async -> SpeechLanguages { await Dictation.speechLanguages() }

    func loadVocabulary() throws -> Vocabulary { try Vocabulary.load() }

    func cleanup(_ text: String, terms: [String], settings: Settings) async -> (text: String, failure: Cleanup.Failure?) {
        await Cleanup.run(text, terms: terms, settings: settings)
    }

    func paste(_ text: String) async -> PasteOutcome { await Injector.paste(text) }

    func copy(_ text: String) { Injector.copy(text) }

    func frontmostAppName() -> String? { Injector.frontmostAppName }

    func loadHistory(limit: Int) throws -> DictationHistory { try HistoryStore.load(limit: limit) }

    func saveHistory(_ history: DictationHistory) throws { try HistoryStore.save(history) }

    func deleteHistory() throws { try HistoryStore.delete() }

    func open(_ url: URL) { NSWorkspace.shared.open(url) }

    /// V24: an unreadable file is kept as `settings.json.broken` before the first save replaces it.
    func save(_ settings: Settings) throws {
        if settingsUnreadable {
            let backup = try Settings.preserveUnreadable()
            Diag.error("settings were unreadable, kept as \(backup.lastPathComponent)")
            settingsUnreadable = false
        }
        try settings.save()
    }

    func play(_ cue: SoundCue) {
        guard let sound = sounds[cue] else { return }
        sound.stop()
        sound.play()
    }

    /// Asks the system each time (no prompt), so a change in System Settings counts without a restart.
    func currentNotificationPermission() async -> NotificationPermission {
        guard canNotify else { return .denied }
        switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
        case .notDetermined: return .undetermined
        case .authorized, .provisional, .ephemeral: return .granted
        default: return .denied
        }
    }

    /// V30: the controller calls this when the user switches the option on; at most one prompt per launch.
    func requestNotificationPermission() {
        guard canNotify, !notificationPromptShown else { return }
        notificationPromptShown = true
        Task {
            do {
                let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
                Diag.log("notifications \(granted ? "allowed" : "not allowed")")
            } catch {
                Diag.error("notification permission: \(error)")
            }
        }
    }

    /// The controller checks the permission right before (V28); a failed delivery is logged, the HUD showed the reason.
    func notifyError(_ message: String) {
        guard canNotify else { return }
        let content = UNMutableNotificationContent()
        content.title = "trace-mem"
        content.body = message
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        Task {
            do { try await UNUserNotificationCenter.current().add(request) }
            catch { Diag.error("notification: \(error)") }
        }
    }

    func logError(_ message: String) { Diag.error(message) }
}
