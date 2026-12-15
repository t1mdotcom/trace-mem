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

    /// Read at launch (no prompt) and after the prompt was answered.
    private(set) var notificationPermission: NotificationPermission = .denied
    private var notificationPromptShown = false
    /// UNUserNotificationCenter raises an ObjC exception in a process without a bundle (harness, `swift run`).
    private let canNotify = Bundle.main.bundleIdentifier != nil

    init(settingsUnreadable: Bool) {
        self.settingsUnreadable = settingsUnreadable
        if canNotify {
            notificationPermission = .undetermined
            Task { await refreshNotificationPermission() }
        }
    }

    func resolveLocale(_ preferred: String?) async -> Locale { await Dictation.resolveLocale(preferred) }

    func loadVocabulary() throws -> Vocabulary { try Vocabulary.load() }

    func cleanup(_ text: String, terms: [String], settings: Settings) async -> (text: String, failure: Cleanup.Failure?) {
        await Cleanup.run(text, terms: terms, settings: settings)
    }

    func paste(_ text: String) async { await Injector.paste(text) }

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

    private func refreshNotificationPermission() async {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        switch status {
        case .notDetermined: notificationPermission = .undetermined
        case .authorized, .provisional, .ephemeral: notificationPermission = .granted
        default: notificationPermission = .denied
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
            await refreshNotificationPermission()
        }
    }

    /// Only called with permission granted (V28); a failed delivery is logged, the HUD showed the reason anyway.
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
