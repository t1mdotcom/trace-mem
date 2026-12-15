import AppKit

/// Real side effects for `AppController`: Speech locale lookup, files, cleanup providers, pasteboard, workspace, log.
@MainActor
final class SystemEnvironment: AppEnvironment {
    /// settings.json exists but could not be parsed → copy it aside before the first save (V24).
    private var settingsUnreadable: Bool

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

    func logError(_ message: String) { Diag.error(message) }
}
