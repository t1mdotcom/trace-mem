import CoreGraphics
import Foundation
import Testing
@testable import TraceMem

// Settings window view model against the real controller and fakes: change → saved → controller reacts (V39),
// vocabulary editing (V40), opening writes nothing. No files, devices or windows touched.

@MainActor private final class FakeSettingsEnvironment: SettingsEnvironment {
    var appVersion = "0.3.0"
    var mics = [MicInfo(uid: "builtin", name: "Eingebautes Mikrofon", isBuiltIn: true),
                MicInfo(uid: "usb", name: "USB-Interface", isBuiltIn: false),
                MicInfo(uid: "virt", name: "Konferenz-Audio", isBuiltIn: false, isVirtual: true)]
    var permissions: [PermissionKind: PermissionState] = [.microphone: .granted, .accessibility: .granted,
                                                          .systemAudio: .notQueryable, .notifications: .notAsked]
    /// Content of the fake vocabulary.txt; nil = no file.
    var vocabularyText: String?
    var vocabularyUnreadable = false
    private(set) var vocabularyWrites: [String] = []
    private(set) var fixed: [PermissionKind] = []
    private var version = 0

    func microphones() -> [MicInfo] { mics }
    func permissionStates() async -> [PermissionKind: PermissionState] { permissions }
    func fixPermission(_ kind: PermissionKind) { fixed.append(kind) }

    func loadVocabularyFile() throws -> VocabularyFile {
        if vocabularyUnreadable { throw CocoaError(.fileReadInapplicableStringEncoding) }
        return VocabularyFile(text: vocabularyText ?? "", modified: vocabularyText == nil ? nil : Date(timeIntervalSince1970: Double(version)))
    }

    func saveVocabularyFile(_ text: String, replacing loaded: VocabularyFile) throws -> VocabularyFile {
        guard (loaded.modified == nil ? nil : loaded.text) == vocabularyText else { throw VocabularyFileError.changedOnDisk }
        vocabularyText = text
        vocabularyWrites.append(text)
        version += 1
        return VocabularyFile(text: text, modified: Date(timeIntervalSince1970: Double(version)))
    }

    /// A text editor saved the file while the window was open.
    func editOutside(_ text: String) {
        vocabularyText = text
        version += 1
    }

    func openVocabularyInEditor() throws {}
    func openMeetingsFolder() throws {}
    func openLog() {}
    func openProjectPage() {}
}

@MainActor private func makeModel(_ h: Harness, _ env: FakeSettingsEnvironment = FakeSettingsEnvironment()) async -> SettingsModel {
    let model = SettingsModel(controller: h.controller, env: env)
    await model.reload()
    return model
}

@MainActor @Test func openingTheWindowWritesNothing() async { // V39, V40
    let h = await Harness()
    let env = FakeSettingsEnvironment()
    env.vocabularyText = "# Kopf\nKubernetes\n"
    let model = await makeModel(h, env)
    // every pane reads its values; bindings write back what they show
    _ = (model.keycaps, model.languageChoices, model.regionChoice, model.speechModel, model.microphoneEntries,
         model.historyLimitChoices, model.vocabulary?.entries, model.permissions)
    model.hotkeyMode = model.hotkeyMode
    model.feedbackSounds = model.feedbackSounds
    model.errorNotifications = model.errorNotifications
    model.locale = model.locale
    model.microphoneUID = model.microphoneUID
    model.provider = model.provider
    model.summaryProvider = model.summaryProvider
    model.model = model.model
    model.cleanupTimeoutSeconds = model.cleanupTimeoutSeconds
    model.historyEnabled = model.historyEnabled
    model.historyLimit = model.historyLimit
    model.sortVocabulary() // already sorted: no change
    await model.reload()
    await h.controller.settle()

    #expect(h.env.saved.isEmpty)
    #expect(env.vocabularyWrites.isEmpty)
    #expect(h.dictation.assetInstalls == 1) // only the launch install, the same language again installs nothing
    #expect(h.env.permissionRequests == 0) // V30
}

@MainActor @Test func modeChangeIsSavedAndTheHotkeyFollowsIt() async {
    let h = await Harness()
    let model = await makeModel(h)
    model.hotkeyMode = .toggle
    #expect(h.env.saved.count == 1 && h.env.saved.last?.hotkey.mode == .toggle)
    #expect(model.hotkeyMode == .toggle)

    h.dictation.stopResult = .success("hallo")
    h.tap.pressOption()
    h.tap.releaseOption()
    await h.controller.settle()
    #expect(h.controller.status.phase == .recording) // toggle: release does not stop
    h.tap.pressOption()
    h.tap.releaseOption()
    await h.controller.settle()
    #expect(h.env.pasted == ["hallo"])
}

@MainActor @Test func hotkeyChangeUsesTheCaptureWindow() async { // V22
    let h = await Harness()
    let model = await makeModel(h)
    model.changeHotkey()
    #expect(h.capture.shows == 1 && !h.tap.isActive)
    h.capture.finish(HotkeyBinding(keyCode: 0x60, modifiers: 0, isModifierKey: false, mode: .hold)) // F5
    model.refresh() // AppDelegate.render does this on every controller change
    #expect(model.keycaps == ["F5"])
    #expect(h.env.saved.last?.hotkey.keyCode == 0x60)
    #expect(h.tap.isActive)
}

@MainActor @Test func notificationSwitchAsksOnceLikeTheMenu() async { // V30
    let h = await Harness()
    let model = await makeModel(h)
    model.errorNotifications = true
    await h.controller.settle()
    #expect(h.env.permissionRequests == 1)
    model.errorNotifications = false
    model.errorNotifications = true
    await h.controller.settle()
    #expect(h.env.permissionRequests == 1) // answered now: no second prompt
    #expect(h.env.saved.count == 3)
}

@MainActor @Test func historyLimitAndSwitchActOnController() async {
    let env = FakeEnvironment()
    env.historyFile = DictationHistory((1...12).map { HistoryEntry(date: Date(), raw: "r\($0)", text: "t\($0)") })
    let h = await Harness(env: env)
    let model = await makeModel(h)
    #expect(model.historyCount == 12)

    model.historyLimit = 5
    #expect(h.env.saved.last?.historyLimit == 5)
    #expect(h.controller.history.entries.map(\.text) == ["t1", "t2", "t3", "t4", "t5"])
    #expect(h.env.historyFile?.entries.count == 5) // file trimmed too
    #expect(model.historyCount == 5)

    h.dictation.stopResult = .success("neu")
    await h.dictate()
    #expect(h.controller.history.entries.count == 5 && h.controller.history.entries.first?.text == "neu")

    model.historyEnabled = false
    #expect(h.env.historyFile == nil && model.historyCount == 0) // V35
}

@MainActor @Test func clearHistoryFromWindow() async {
    let env = FakeEnvironment()
    env.historyFile = DictationHistory([HistoryEntry(date: Date(), raw: "a", text: "a")])
    let h = await Harness(env: env)
    let model = await makeModel(h)
    model.clearHistory()
    #expect(model.historyCount == 0 && h.env.historyFile == nil && h.env.saved.isEmpty)
}

@MainActor @Test func languageChangeInstallsItsModelAndShowsStatus() async {
    let h = await Harness()
    let model = await makeModel(h)
    #expect(model.speechModel == .installed)
    #expect(model.activeLanguage == "Deutsch")

    h.dictation.assetErrors = [FakeError("offline")]
    model.locale = "en-US"
    await h.controller.settle()
    #expect(h.env.saved.last?.locale == "en-US")
    #expect(h.dictation.assetInstalls == 2)
    model.refresh()
    #expect(model.speechModel == .failed("Sprachmodell Englisch: offline"))

    model.installSpeechModel() // "Erneut versuchen"
    #expect(model.speechModel == .installing(nil)) // the old failure is not shown as progress
    await h.controller.settle()
    model.refresh()
    #expect(h.dictation.assetInstalls == 3)
    #expect(model.speechModel == .missing) // fake reports only de-DE as installed
}

@MainActor @Test func microphoneKeepsItsNameWhileUnplugged() async { // V15, O7
    let h = await Harness()
    let env = FakeSettingsEnvironment()
    let model = await makeModel(h, env)
    model.microphoneUID = "usb"
    #expect(h.env.saved.last?.inputDeviceUID == "usb" && h.env.saved.last?.inputDeviceName == "USB-Interface")

    env.mics.removeAll { $0.uid == "usb" }
    await model.reload()
    #expect(model.microphoneEntries.map(\.title) == ["Eingebautes Mikrofon", "USB-Interface (nicht verbunden)", "Konferenz-Audio"])
    #expect(model.microphoneEntries.first { $0.isSelected }?.uid == "usb")

    model.microphoneUID = nil
    #expect(h.env.saved.last?.inputDeviceUID == nil && h.env.saved.last?.inputDeviceName == nil)
}

@MainActor @Test func providerModelAndTimeoutAreSaved() async {
    let h = await Harness()
    let model = await makeModel(h)
    model.provider = .claude
    model.summaryProvider = .codex
    model.model = "  sonnet "
    model.cleanupTimeoutSeconds = 2.5
    #expect(h.env.saved.last?.provider == .claude && h.env.saved.last?.summaryProvider == .codex)
    #expect(h.env.saved.last?.model == "sonnet")
    #expect(h.env.saved.last?.cleanupTimeoutMs == 2500)
    model.model = ""
    #expect(h.env.saved.last?.model == nil) // empty = provider default
    model.cleanupTimeoutSeconds = 0
    #expect(h.env.saved.last?.cleanupTimeoutMs == 1000) // clamped to the window range
    #expect(h.env.saved.count == 6)
}

@MainActor @Test func saveErrorShowsInTheWindowUntilTheNextSave() async { // V24
    let h = await Harness()
    let model = await makeModel(h)
    h.env.saveError = FakeError("Volume schreibgeschützt")
    model.feedbackSounds = true
    #expect(model.saveError == "Einstellungen nicht gespeichert: Volume schreibgeschützt")
    #expect(h.controller.status.notice == model.saveError)
    h.env.saveError = nil
    model.feedbackSounds = false
    #expect(model.saveError == nil)
}

@MainActor @Test func cleanupTrialRunsVocabularyAndProviderWithoutPasting() async {
    let h = await Harness { $0.provider = .apple }
    h.env.vocabulary = Vocabulary(parsing: "TraceMem: trace mem")
    h.env.cleanupResult = { text in (text.uppercased(), nil) }
    let model = await makeModel(h)
    model.cleanupSample = "test mit trace mem"
    await model.runCleanupTrial()
    guard case .done(let trial) = model.cleanupTrial else { Issue.record("no result"); return }
    #expect(trial.input == "test mit TraceMem")
    #expect(trial.output == "TEST MIT TRACEMEM")
    #expect(trial.failure == nil)
    #expect(h.env.pasted.isEmpty && h.indicator.states.isEmpty && h.controller.history.entries.isEmpty)
    #expect(h.controller.status.phase == .idle && h.controller.status.notice == nil)

    h.env.cleanupResult = { text in (text, .timeout) } // V2: raw text + reason
    await model.runCleanupTrial()
    guard case .done(let failed) = model.cleanupTrial else { Issue.record("no result"); return }
    #expect(failed.output == "test mit TraceMem" && failed.failure == .timeout)
}

@MainActor @Test func permissionsReloadUpdatesTheBlocker() async { // V4
    let h = await Harness()
    let env = FakeSettingsEnvironment()
    env.permissions[.microphone] = .denied
    let model = await makeModel(h, env)
    #expect(h.controller.status.blockerReason == "Berechtigung fehlt")
    model.fixPermission(.microphone)
    #expect(env.fixed == [.microphone])
    env.permissions[.microphone] = .granted // granted in System Settings, window back in front
    await model.reload()
    #expect(h.controller.status.blockerReason == nil)
    #expect(model.permissions[.systemAudio] == .notQueryable)
}

// MARK: vocabulary (V40)

@MainActor @Test func vocabularyEditsWriteTheFileAndKeepComments() async {
    let h = await Harness()
    let env = FakeSettingsEnvironment()
    env.vocabularyText = "# Projekt\nKubernetes\n\n# Namen\nOAuth\n"
    let model = await makeModel(h, env)
    #expect(model.vocabulary?.entries.map(\.term) == ["Kubernetes", "OAuth"])

    #expect(model.addVocabularyEntry(term: "Nordlicht", variants: "Nord Licht, Nortlicht") == nil)
    #expect(env.vocabularyText == "# Projekt\nKubernetes\n\n# Namen\nOAuth\nNordlicht: Nord Licht, Nortlicht\n")
    #expect(model.updateVocabularyEntry(at: 0, term: "Kubernetes", variants: "Kuber Netes") == nil)
    model.moveVocabularyEntries(from: [2], to: 0)
    model.removeVocabularyEntries(at: [2])
    #expect(env.vocabularyText == "# Projekt\nNordlicht: Nord Licht, Nortlicht\n\n# Namen\nKubernetes: Kuber Netes\n")
    #expect(env.vocabularyWrites.count == 4)

    // the dictation reads the same file: the controller sees the edit with the next dictation (I.vocabulary)
    h.env.vocabulary = Vocabulary(parsing: env.vocabularyText!)
    h.dictation.stopResult = .success("kuber netes läuft")
    await h.dictate()
    #expect(h.env.pasted == ["Kubernetes läuft"])
}

@MainActor @Test func vocabularyRefusesBrokenEntriesWithoutWriting() async {
    let h = await Harness()
    let env = FakeSettingsEnvironment()
    env.vocabularyText = "OAuth\n"
    let model = await makeModel(h, env)
    #expect(model.addVocabularyEntry(term: "a:b", variants: "") == "Der Begriff darf keinen Doppelpunkt enthalten")
    #expect(model.addVocabularyEntry(term: "oauth", variants: "") == "Begriff steht schon im Wörterbuch")
    #expect(env.vocabularyWrites.isEmpty)
}

@MainActor @Test func missingVocabularyFileStartsFromTheTemplateOnFirstEdit() async {
    let h = await Harness()
    let env = FakeSettingsEnvironment()
    let model = await makeModel(h, env)
    #expect(model.vocabulary?.entries.isEmpty == true && env.vocabularyWrites.isEmpty)
    #expect(model.addVocabularyEntry(term: "Kubernetes", variants: "") == nil)
    #expect(env.vocabularyText == Vocabulary.template + "Kubernetes\n")
}

@MainActor @Test func outsideEditWinsAndIsReloaded() async {
    let h = await Harness()
    let env = FakeSettingsEnvironment()
    env.vocabularyText = "OAuth\n"
    let model = await makeModel(h, env)
    env.editOutside("OAuth\nTypeScript\n")
    #expect(model.addVocabularyEntry(term: "Kubernetes", variants: "") == nil)
    #expect(env.vocabularyText == "OAuth\nTypeScript\n") // nothing overwritten
    #expect(model.vocabulary?.entries.map(\.term) == ["OAuth", "TypeScript"])
    #expect(model.vocabularyMessage?.contains("außerhalb geändert") == true)
    #expect(model.addVocabularyEntry(term: "Kubernetes", variants: "") == nil) // second try works
    #expect(env.vocabularyText == "OAuth\nTypeScript\nKubernetes\n")
    #expect(model.vocabularyMessage == nil)
}

@MainActor @Test func unreadableVocabularyIsNotEditable() async { // V18
    let h = await Harness()
    let env = FakeSettingsEnvironment()
    env.vocabularyUnreadable = true
    let model = await makeModel(h, env)
    #expect(model.vocabulary == nil)
    #expect(model.vocabularyMessage?.hasPrefix("Wörterbuch nicht lesbar") == true)
    #expect(model.addVocabularyEntry(term: "Kubernetes", variants: "") != nil)
    model.sortVocabulary()
    #expect(env.vocabularyWrites.isEmpty)
}
