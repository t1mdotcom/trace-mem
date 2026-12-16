import Foundation

struct HotkeyBinding: Codable, Equatable, Sendable {
    enum Mode: String, Codable, Sendable { case hold, toggle }
    var keyCode: UInt16
    var modifiers: UInt64
    var isModifierKey: Bool
    var mode: Mode

    /// Right ⌥ (kVK_RightOption = 0x3D), hold. Placeholder until user picks one.
    static let `default` = HotkeyBinding(keyCode: 0x3D, modifiers: 0, isModifierKey: true, mode: .hold)
}

struct Settings: Codable, Equatable, Sendable {
    enum Provider: String, Codable, CaseIterable, Sendable { case apple, claude, codex, none }

    var provider: Provider = .apple
    /// Provider for meeting summaries; nil = same as `provider`.
    var summaryProvider: Provider? = nil
    var model: String? = nil
    var hotkey: HotkeyBinding = .default
    var locale: String? = nil
    var cleanupTimeoutMs: Int = 3000
    var inputDeviceUID: String? = nil
    /// Display name of `inputDeviceUID`, so the menu can name it while unplugged.
    var inputDeviceName: String? = nil
    /// Short sound when a recording starts and stops. Off unless the user turns it on.
    var feedbackSounds: Bool = false
    /// System notification when an action fails (the menu bar may be hidden). Off unless the user turns it on;
    /// switching it on asks for the permission (V30).
    var errorNotifications: Bool = false
    /// Keep the last dictations in `history.json` (menu "Letzte Diktate"). Off → nothing stored, file deleted.
    var historyEnabled: Bool = true
    /// How many dictations the history keeps (1…`DictationHistory.maxLimit`); the settings window offers 5, 10, 20, 50.
    var historyLimit: Int = DictationHistory.defaultLimit

    /// `~/Library/Application Support/trace-mem/`, created on first use.
    static let directory: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("trace-mem", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static let url = directory.appendingPathComponent("settings.json")

    struct Loaded: Sendable {
        var settings: Settings
        /// Reason for the status line (V24); nil when the file was fine or missing.
        var warning: String? = nil
        /// File exists but could not be parsed → keep a copy before the first save replaces it.
        var unreadable = false
    }

    /// V24: never writes. Missing or invalid fields fall back one by one; only an unparseable file → all defaults.
    static func load(from url: URL = Settings.url) -> Loaded {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch let e as CocoaError where e.code == .fileReadNoSuchFile { return Loaded(settings: Settings()) }
        catch { return Loaded(settings: Settings(), warning: "Einstellungen nicht lesbar – Standardwerte aktiv", unreadable: true) }

        let issues = DecodingIssues()
        let decoder = JSONDecoder()
        decoder.userInfo[DecodingIssues.key] = issues
        guard let s = try? decoder.decode(Settings.self, from: data) else {
            return Loaded(settings: Settings(), warning: "Einstellungen beschädigt – Standardwerte aktiv", unreadable: true)
        }
        let warning = issues.keys.isEmpty ? nil : "Einstellungen: ungültige Werte ersetzt (\(issues.keys.joined(separator: ", ")))"
        return Loaded(settings: s, warning: warning)
    }

    func save(to url: URL = Settings.url) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: url, options: .atomic)
    }

    /// V24: copies an unreadable file to `settings.json.broken` before the first save replaces it.
    @discardableResult
    static func preserveUnreadable(at url: URL = Settings.url) throws -> URL {
        let backup = url.appendingPathExtension("broken")
        let fm = FileManager.default
        if fm.fileExists(atPath: backup.path) { try fm.removeItem(at: backup) }
        try fm.copyItem(at: url, to: backup)
        return backup
    }
}

/// Keys that were present but invalid while decoding settings (collected via `JSONDecoder.userInfo`).
private final class DecodingIssues: @unchecked Sendable { // touched only during one synchronous decode
    static let key = CodingUserInfoKey(rawValue: "trace-mem.settings.issues")!
    var keys: [String] = []
}

extension Settings {
    /// Field by field (V24): old files without newer keys keep everything they have.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let issues = decoder.userInfo[DecodingIssues.key] as? DecodingIssues
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            guard c.contains(key) else { return fallback }
            do { return try c.decode(T.self, forKey: key) }
            catch { issues?.keys.append(key.stringValue); return fallback }
        }
        func optional<T: Decodable>(_ key: CodingKeys) -> T? {
            do { return try c.decodeIfPresent(T.self, forKey: key) }
            catch { issues?.keys.append(key.stringValue); return nil }
        }
        self.init()
        provider = value(.provider, provider)
        summaryProvider = optional(.summaryProvider)
        model = optional(.model)
        hotkey = value(.hotkey, hotkey)
        locale = optional(.locale)
        cleanupTimeoutMs = value(.cleanupTimeoutMs, cleanupTimeoutMs)
        inputDeviceUID = optional(.inputDeviceUID)
        inputDeviceName = optional(.inputDeviceName)
        feedbackSounds = value(.feedbackSounds, feedbackSounds)
        errorNotifications = value(.errorNotifications, errorNotifications)
        historyEnabled = value(.historyEnabled, historyEnabled)
        let limit = value(.historyLimit, historyLimit)
        if (1...DictationHistory.maxLimit).contains(limit) { historyLimit = limit } else { issues?.keys.append("historyLimit") }
    }
}

extension HotkeyBinding {
    /// keyCode + isModifierKey required, missing modifiers/mode → 0/hold. Invalid → whole binding falls back (reported).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        keyCode = try c.decode(UInt16.self, forKey: .keyCode)
        isModifierKey = try c.decode(Bool.self, forKey: .isModifierKey)
        modifiers = try c.decodeIfPresent(UInt64.self, forKey: .modifiers) ?? 0
        mode = try c.decodeIfPresent(Mode.self, forKey: .mode) ?? .hold
    }
}
