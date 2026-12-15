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

    init(settingsUnreadable: Bool) { self.settingsUnreadable = settingsUnreadable }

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

    /// Asks for permission the first time; a denied or failed request is logged, the HUD showed the reason anyway.
    func notifyError(_ message: String) {
        // UNUserNotificationCenter raises an ObjC exception in a process without a bundle (harness, `swift run`).
        guard Bundle.main.bundleIdentifier != nil else { return }
        Task {
            let center = UNUserNotificationCenter.current()
            do {
                guard try await center.requestAuthorization(options: [.alert]) else {
                    Diag.log("notifications not allowed")
                    return
                }
                let content = UNMutableNotificationContent()
                content.title = "trace-mem"
                content.body = message
                try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
            } catch {
                Diag.error("notification: \(error)")
            }
        }
    }

    func logError(_ message: String) { Diag.error(message) }
}
