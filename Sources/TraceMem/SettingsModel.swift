import Foundation
import Observation

// MARK: port of the settings window (V26): system lookups the controller does not need. Fakes implement it in tests.

enum PermissionKind: CaseIterable, Sendable { case microphone, accessibility, systemAudio, notifications }

enum PermissionState: Equatable, Sendable {
    case granted, denied
    /// The system has not asked yet (prompt appears on first use or switch-on).
    case notAsked
    /// No API to read it (system audio capture): silence at meeting start is the only sign (V32).
    case notQueryable
}

/// Side effects of the settings window that are not flow logic: device and permission lookups, the vocabulary file,
/// opening places. `SystemEnvironment` implements it.
@MainActor protocol SettingsEnvironment: AnyObject {
    var appVersion: String { get }
    func microphones() -> [MicInfo]
    /// Read without prompting.
    func permissionStates() async -> [PermissionKind: PermissionState]
    /// System prompt where one may appear (never for notifications, V30), otherwise the System Settings pane.
    func fixPermission(_ kind: PermissionKind)
    /// Missing file → empty text, `modified` nil. Unreadable → throws (V18).
    func loadVocabularyFile() throws -> VocabularyFile
    /// Writes `text` only if the file is still as `loaded` (else `changedOnDisk`); returns the new state.
    func saveVocabularyFile(_ text: String, replacing loaded: VocabularyFile) throws -> VocabularyFile
    /// Creates the file from the template if missing, then opens it in the default editor.
    func openVocabularyInEditor() throws
    func openMeetingsFolder() throws
    func openLog()
    func openProjectPage()
}

enum SpeechModelState: Equatable, Sendable {
    /// Languages not looked up yet (right after launch).
    case unknown
    case installed
    /// Being checked (nil) or downloaded (0…1).
    case installing(Double?)
    case missing
    case failed(String)
}

enum CleanupTrialState: Equatable, Sendable {
    case idle, running
    case done(CleanupTrial)
}

// MARK: view model

/// What the settings window shows and changes (O5). Every change goes through `AppController.settings` (same save
/// path as the menu: V24 errors, V39 only real changes) or a controller action, so the controller reacts as it does
/// for the menu. Creating the model and `reload()` read only (V39, V40). AppKit-free, tested.
@MainActor @Observable
final class SettingsModel {
    static let historyLimitChoices = [5, 10, 20, 50]
    /// Cleanup timeout range in the window (ms); CLI providers get at least 15 s anyway (I.cleanup).
    static let timeoutRange = 1_000...60_000
    static let defaultSample = "ähm also das ist ein kurzer Test Komma ob die Korrektur funktioniert Punkt neuer Absatz danke"

    @ObservationIgnored private let controller: AppController
    @ObservationIgnored private let env: SettingsEnvironment

    private(set) var settings: Settings
    private(set) var languages: SpeechLanguages?
    private(set) var modelBlocker: String?
    private(set) var isInstallingModel = false
    private(set) var modelProgress: Double?
    private(set) var historyCount = 0
    /// Last settings save failure (V24), shown on top of every pane.
    private(set) var saveError: String?
    private(set) var microphones: [MicInfo] = []
    private(set) var permissions: [PermissionKind: PermissionState] = [:]
    /// nil while `vocabulary.txt` is unreadable: the list is not editable then, so nothing overwrites the file (V18).
    private(set) var vocabulary: VocabularyDocument?
    /// Unreadable file, failed save or outside change; shown above the list.
    private(set) var vocabularyMessage: String?
    @ObservationIgnored private var vocabularyFile: VocabularyFile?
    var cleanupSample = SettingsModel.defaultSample
    private(set) var cleanupTrial: CleanupTrialState = .idle
    /// Problem opening a folder from the "Über" pane.
    private(set) var openError: String?

    init(controller: AppController, env: SettingsEnvironment) {
        self.controller = controller
        self.env = env
        settings = controller.settings
        refresh()
    }

    var appVersion: String { env.appVersion }

    /// Copies the controller state (after a menu action, a status change or a change made here). Never writes.
    func refresh() {
        assign(\.settings, controller.settings)
        assign(\.languages, controller.languages)
        assign(\.modelBlocker, controller.status.blockers[.model])
        assign(\.isInstallingModel, controller.isInstallingModel)
        assign(\.modelProgress, controller.modelProgress)
        assign(\.historyCount, controller.history.entries.count)
        assign(\.saveError, controller.settingsSaveError)
    }

    /// Window shown or back in front (e.g. from System Settings): devices, permissions, vocabulary file. Reads only.
    func reload() async {
        assign(\.microphones, env.microphones())
        loadVocabulary()
        let states = await env.permissionStates()
        assign(\.permissions, states)
        let accessibility = states[.accessibility] == .granted
        controller.permissionsChanged(allGranted: states[.microphone] == .granted && accessibility,
                                      accessibilityGranted: accessibility)
        refresh()
    }

    /// @Observable notifies on every set; unchanged values must not re-render the panes.
    private func assign<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<SettingsModel, T>, _ value: T) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }

    private func change(_ edit: (inout Settings) -> Void) {
        var s = controller.settings
        edit(&s)
        controller.settings = s // saves only if different (V39)
        refresh()
    }

    // MARK: Allgemein

    var keycaps: [String] { settings.hotkey.keycaps }

    /// Opens the existing capture window (V22).
    func changeHotkey() { controller.changeHotkey() }

    var hotkeyMode: HotkeyBinding.Mode {
        get { settings.hotkey.mode }
        set { change { $0.hotkey.mode = newValue } }
    }

    var feedbackSounds: Bool {
        get { settings.feedbackSounds }
        set { change { $0.feedbackSounds = newValue } }
    }

    /// Switching on asks for the permission if never answered (V30, in the controller).
    var errorNotifications: Bool {
        get { settings.errorNotifications }
        set { change { $0.errorNotifications = newValue } }
    }

    // MARK: Sprache und Mikrofon

    var languageChoices: [LanguageChoice] { SpeechLanguage.choices(languages: languages, locale: settings.locale) }
    var regionChoice: LanguageChoice? { SpeechLanguage.regionChoice(languages: languages, locale: settings.locale) }

    var locale: String? {
        get { settings.locale }
        set {
            controller.changeLocale(newValue)
            refresh()
        }
    }

    /// Name of the language dictation uses now.
    var activeLanguage: String? {
        if let id = settings.locale { return SpeechLanguage.name(Locale(identifier: id)) }
        return languages.map { SpeechLanguage.name($0.system) }
    }

    var speechModel: SpeechModelState {
        if isInstallingModel { return .installing(modelProgress) }
        if let modelBlocker { return .failed(modelBlocker) }
        guard let languages else { return .unknown }
        let locale = settings.locale.map(Locale.init(identifier:)) ?? languages.system
        return languages.isInstalled(locale) ? .installed : .missing
    }

    func installSpeechModel() {
        controller.installSpeechModel()
        refresh()
    }

    /// Physical devices, a chosen but unplugged one as "(nicht verbunden)", virtual ones last (O7).
    var microphoneEntries: [MicMenuEntry] {
        MicSelection.menuEntries(devices: microphones, selectedUID: settings.inputDeviceUID, selectedName: settings.inputDeviceName)
    }

    /// nil = automatic (V15).
    var microphoneUID: String? {
        get { settings.inputDeviceUID }
        set {
            controller.selectMicrophone(uid: newValue, connectedName: microphones.first { $0.uid == newValue }?.name)
            refresh()
        }
    }

    // MARK: Korrektur und Zusammenfassung

    var provider: Settings.Provider {
        get { settings.provider }
        set { change { $0.provider = newValue } }
    }

    /// nil = same as `provider`.
    var summaryProvider: Settings.Provider? {
        get { settings.summaryProvider }
        set { change { $0.summaryProvider = newValue } }
    }

    /// CLI model name; empty = provider default.
    var model: String {
        get { settings.model ?? "" }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            change { $0.model = trimmed.isEmpty ? nil : trimmed }
        }
    }

    var cleanupTimeoutSeconds: Double {
        get { Double(settings.cleanupTimeoutMs) / 1000 }
        set {
            let ms = Int((newValue * 1000).rounded())
            change { $0.cleanupTimeoutMs = min(max(ms, Self.timeoutRange.lowerBound), Self.timeoutRange.upperBound) }
        }
    }

    /// "Jetzt testen": sample → vocabulary → provider, nothing pasted.
    func runCleanupTrial() async {
        guard cleanupTrial != .running else { return }
        cleanupTrial = .running
        cleanupTrial = .done(await controller.tryCleanup(cleanupSample))
    }

    // MARK: Wörterbuch (V40)

    private func loadVocabulary() {
        do {
            let file = try env.loadVocabularyFile()
            vocabularyFile = file
            assign(\.vocabulary, file.modified == nil ? .newFile : VocabularyDocument(parsing: file.text))
            assign(\.vocabularyMessage, nil)
        } catch {
            vocabularyFile = nil
            assign(\.vocabulary, nil)
            assign(\.vocabularyMessage, "Wörterbuch nicht lesbar: \(error.localizedDescription). Die Datei bleibt unverändert.")
        }
    }

    /// Applies `edit` and writes the file at once; an outside change since reading wins (reload, nothing written).
    private func editVocabulary(_ edit: (inout VocabularyDocument) -> Void) {
        guard var doc = vocabulary, let file = vocabularyFile else { return }
        edit(&doc)
        guard doc != vocabulary else { return }
        do {
            vocabularyFile = try env.saveVocabularyFile(doc.text, replacing: file)
            vocabulary = doc
            vocabularyMessage = nil
        } catch VocabularyFileError.changedOnDisk {
            loadVocabulary()
            vocabularyMessage = "vocabulary.txt wurde außerhalb geändert und neu geladen. Bitte die Änderung wiederholen."
        } catch {
            vocabularyMessage = "Wörterbuch nicht gespeichert: \(error.localizedDescription)"
        }
    }

    /// Returns the reason when the entry cannot be written (empty, colon, duplicate …); nil = done.
    func addVocabularyEntry(term: String, variants: String) -> String? {
        guard let doc = vocabulary else { return vocabularyMessage }
        switch doc.validated(term: term, variants: variants) {
        case .failure(let e): return e.description
        case .success(let entry):
            editVocabulary { $0.add(entry) }
            return nil
        }
    }

    func updateVocabularyEntry(at index: Int, term: String, variants: String) -> String? {
        guard let doc = vocabulary, doc.entries.indices.contains(index) else { return vocabularyMessage }
        switch doc.validated(term: term, variants: variants, except: index) {
        case .failure(let e): return e.description
        case .success(let entry):
            editVocabulary { $0.replace(at: index, with: entry) }
            return nil
        }
    }

    func removeVocabularyEntries(at offsets: IndexSet) { editVocabulary { $0.remove(atOffsets: offsets) } }

    func moveVocabularyEntries(from source: IndexSet, to destination: Int) {
        editVocabulary { $0.move(fromOffsets: source, toOffset: destination) }
    }

    func sortVocabulary() { editVocabulary { $0.sortAlphabetically() } }

    func openVocabularyInEditor() {
        do { try env.openVocabularyInEditor() }
        catch { vocabularyMessage = "Wörterbuch: \(error.localizedDescription)" }
    }

    // MARK: Verlauf

    var historyEnabled: Bool {
        get { settings.historyEnabled }
        set { change { $0.historyEnabled = newValue } }
    }

    var historyLimit: Int {
        get { settings.historyLimit }
        set { change { $0.historyLimit = newValue } }
    }

    /// The fixed choices plus a value set by hand in settings.json.
    var historyLimitChoices: [Int] { Set(Self.historyLimitChoices + [settings.historyLimit]).sorted() }

    func clearHistory() {
        controller.clearHistory()
        refresh()
    }

    // MARK: Berechtigungen und Über

    func fixPermission(_ kind: PermissionKind) { env.fixPermission(kind) }

    func openMeetingsFolder() {
        do {
            try env.openMeetingsFolder()
            openError = nil
        } catch {
            openError = "Meetings-Ordner: \(error.localizedDescription)"
        }
    }

    func openLog() { env.openLog() }

    func openProjectPage() { env.openProjectPage() }
}

extension Settings.Provider {
    /// German UI name (settings window).
    var title: String {
        switch self {
        case .apple: "Apple Intelligence (on-device)"
        case .claude: "Claude CLI"
        case .codex: "Codex CLI"
        case .none: "Aus (Rohtext)"
        }
    }

    var usesCLI: Bool { self == .claude || self == .codex }
}
