import Foundation
import Testing
@testable import TraceMem

private func tmpURL() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("trace-mem-\(UUID()).json")
}

@Test func settingsRoundTripAndDefaults() throws {
    let tmp = tmpURL()
    let missing = Settings.load(from: tmp)
    #expect(missing.settings == Settings() && missing.warning == nil && !missing.unreadable)

    var s = Settings()
    s.provider = .codex
    s.hotkey = HotkeyBinding(keyCode: 49, modifiers: 0x80000, isModifierKey: false, mode: .toggle)
    try s.save(to: tmp)
    #expect(Settings.load(from: tmp).settings == s)
}

/// B10 / V24: a file written before a field existed (here: no `cleanupTimeoutMs`) keeps everything else.
@Test func missingFieldKeepsOtherSettings() throws {
    let tmp = tmpURL()
    try #"{"provider":"claude","locale":"de-DE","inputDeviceUID":"usb-1","hotkey":{"keyCode":14,"modifiers":1966080,"isModifierKey":false,"mode":"toggle"}}"#
        .write(to: tmp, atomically: true, encoding: .utf8)
    let l = Settings.load(from: tmp)
    #expect(l.warning == nil)
    #expect(l.settings.provider == .claude)
    #expect(l.settings.locale == "de-DE")
    #expect(l.settings.inputDeviceUID == "usb-1")
    #expect(l.settings.hotkey == HotkeyBinding(keyCode: 14, modifiers: 1966080, isModifierKey: false, mode: .toggle))
    #expect(l.settings.cleanupTimeoutMs == 3000)
    #expect(!l.settings.feedbackSounds && !l.settings.errorNotifications) // added in T30, both default off
    #expect(l.settings.historyEnabled) // added in T35, default on
}

/// Values the user set explicitly survive the default change (sounds and notifications off by default).
@Test func explicitFeedbackSwitchesAreKept() throws {
    let tmp = tmpURL()
    try #"{"provider":"apple","feedbackSounds":true,"errorNotifications":true}"#.write(to: tmp, atomically: true, encoding: .utf8)
    let l = Settings.load(from: tmp)
    #expect(l.settings.feedbackSounds && l.settings.errorNotifications && l.warning == nil)
}

@Test func historySwitchRoundTrips() throws {
    let tmp = tmpURL()
    var s = Settings()
    s.historyEnabled = false
    try s.save(to: tmp)
    #expect(Settings.load(from: tmp).settings.historyEnabled == false)
}

@Test func feedbackSwitchesRoundTrip() throws {
    let tmp = tmpURL()
    var s = Settings()
    s.feedbackSounds = true
    s.errorNotifications = true
    try s.save(to: tmp)
    let l = Settings.load(from: tmp)
    #expect(l.settings == s && l.warning == nil)
}

@Test func invalidFieldFallsBackAloneAndIsReported() throws {
    let tmp = tmpURL()
    try #"{"provider":"gemini","locale":"en-US","cleanupTimeoutMs":"fast","hotkey":{"keyCode":14,"isModifierKey":false}}"#
        .write(to: tmp, atomically: true, encoding: .utf8)
    let l = Settings.load(from: tmp)
    #expect(l.settings.provider == .apple)
    #expect(l.settings.locale == "en-US")
    #expect(l.settings.cleanupTimeoutMs == 3000)
    #expect(l.settings.hotkey == HotkeyBinding(keyCode: 14, modifiers: 0, isModifierKey: false, mode: .hold))
    #expect(l.warning?.contains("provider") == true)
    #expect(l.warning?.contains("cleanupTimeoutMs") == true)
    #expect(!l.unreadable)
}

@Test func unreadableFileIsKeptBeforeFirstSave() throws {
    let tmp = tmpURL()
    try "not json".write(to: tmp, atomically: true, encoding: .utf8)
    let l = Settings.load(from: tmp)
    #expect(l.settings == Settings())
    #expect(l.unreadable && l.warning != nil)

    let backup = try Settings.preserveUnreadable(at: tmp)
    try Settings().save(to: tmp)
    #expect(try String(contentsOf: backup, encoding: .utf8) == "not json")
}

/// Added for the settings window: old files get 20, values outside 1…50 fall back alone and are reported.
@Test func historyLimitDefaultsAndValidates() throws {
    let tmp = tmpURL()
    try #"{"provider":"claude"}"#.write(to: tmp, atomically: true, encoding: .utf8)
    #expect(Settings.load(from: tmp).settings.historyLimit == 20)
    try #"{"provider":"claude","historyLimit":50}"#.write(to: tmp, atomically: true, encoding: .utf8)
    #expect(Settings.load(from: tmp).settings.historyLimit == 50)
    for bad in ["0", "500", "\"viele\""] {
        try #"{"provider":"claude","historyLimit":\#(bad)}"#.write(to: tmp, atomically: true, encoding: .utf8)
        let l = Settings.load(from: tmp)
        #expect(l.settings.historyLimit == 20 && l.settings.provider == .claude)
        #expect(l.warning?.contains("historyLimit") == true)
    }
}
