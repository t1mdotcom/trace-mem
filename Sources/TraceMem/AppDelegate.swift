import AppKit
import os
import notify

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let log = Logger(subsystem: "dev.theinemann.trace-mem", category: "app")

    private var statusItem: NSStatusItem!
    private let statusLine = NSMenuItem(title: AppStatus().title, action: nil, keyEquivalent: "")
    private var permissionItems: [Permission: NSMenuItem] = [:]
    var settings: Settings {
        didSet {
            persistSettings()
            if oldValue.hotkey != settings.hotkey { hotkey.matcher = HotkeyMatcher(binding: settings.hotkey) }
        }
    }
    /// settings.json exists but could not be parsed → copy it aside before the first save (V24).
    private var settingsUnreadable: Bool
    private let settingsWarning: String?
    private lazy var hotkey = HotkeyTap(binding: settings.hotkey)
    private let dictation = Dictation()
    private let indicator = IndicatorPanel()
    private var startTask: Task<Void, Never>?
    private let capturePanel = HotkeyCapturePanel()
    private let hotkeyItem = NSMenuItem(title: "", action: #selector(changeHotkey), keyEquivalent: "")
    private let modeItem = NSMenuItem(title: "", action: #selector(toggleMode), keyEquivalent: "")
    private let providerMenu = NSMenu()
    private let summaryMenu = NSMenu()
    private let micMenu = NSMenu()
    private let localeMenu = NSMenu()
    private let meeting = MeetingSession()
    private let meetingItem = NSMenuItem(title: "Meeting aufnehmen", action: #selector(toggleMeeting), keyEquivalent: "")
    private var assetGeneration = 0
    private var assetsInstalling = false

    override init() {
        let loaded = Settings.load() // V24: reading never writes
        settings = loaded.settings
        settingsUnreadable = loaded.unreadable
        settingsWarning = loaded.warning
        super.init()
    }

    private var status = AppStatus() {
        didSet {
            statusLine.title = status.title
            statusItem?.button?.image = NSImage(systemSymbolName: status.symbol, accessibilityDescription: status.title)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: AppState.idle.symbol, accessibilityDescription: "trace-mem")

        // Order (O5): status + action, settings, permissions, files, about.
        let menu = NSMenu()
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        meetingItem.target = self
        menu.addItem(meetingItem)
        menu.addItem(.separator())

        hotkeyItem.target = self
        modeItem.target = self
        menu.addItem(hotkeyItem)
        menu.addItem(modeItem)
        refreshHotkeyItems()
        let localeItem = NSMenuItem(title: "Sprache", action: nil, keyEquivalent: "")
        for (title, id) in [(Self.systemLocaleTitle(), nil), ("Deutsch", "de-DE"), ("English", "en-US")] as [(String, String?)] {
            let it = NSMenuItem(title: title, action: #selector(pickLocale(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = id
            localeMenu.addItem(it)
        }
        localeItem.submenu = localeMenu
        menu.addItem(localeItem)
        refreshLocaleItems()
        let micItem = NSMenuItem(title: "Mikrofon", action: nil, keyEquivalent: "")
        micItem.submenu = micMenu
        menu.addItem(micItem)
        let providerItem = NSMenuItem(title: "Textkorrektur", action: nil, keyEquivalent: "")
        for p in Settings.Provider.allCases {
            let it = NSMenuItem(title: Self.providerTitle(p), action: #selector(pickProvider(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = p.rawValue
            providerMenu.addItem(it)
        }
        providerItem.submenu = providerMenu
        menu.addItem(providerItem)
        let summaryItem = NSMenuItem(title: "Meeting-Zusammenfassung", action: nil, keyEquivalent: "")
        let same = NSMenuItem(title: "Wie Textkorrektur", action: #selector(pickSummaryProvider(_:)), keyEquivalent: "")
        same.target = self
        summaryMenu.addItem(same)
        summaryMenu.addItem(.separator())
        for p in Settings.Provider.allCases {
            let it = NSMenuItem(title: Self.providerTitle(p), action: #selector(pickSummaryProvider(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = p.rawValue
            summaryMenu.addItem(it)
        }
        summaryItem.submenu = summaryMenu
        menu.addItem(summaryItem)
        menu.addItem(actionItem("Wörterbuch bearbeiten…", #selector(editVocabulary)))
        refreshProviderItems()
        menu.addItem(.separator())

        for p in Permission.allCases {
            let item = NSMenuItem(title: p.title, action: #selector(requestPermission(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = p
            permissionItems[p] = item
            menu.addItem(item)
        }
        menu.addItem(.separator())

        menu.addItem(actionItem("Meetings-Ordner öffnen", #selector(openMeetingsFolder)))
        menu.addItem(actionItem("Log öffnen", #selector(openLog)))
        menu.addItem(.separator())
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let versionItem = NSMenuItem(title: "trace-mem \(version)", action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        menu.addItem(versionItem)
        menu.addItem(withTitle: "Beenden", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.delegate = self
        statusItem.menu = menu

        dictation.onUpdate = { [unowned self] text in indicator.update(text: text) }
        dictation.onAssetProgress = { [unowned self] p in
            if p < 1 { status.setBlocker(.model, "Sprachmodell lädt \(Int(p * 100))%") }
        }
        meeting.onWarning = { [unowned self] msg in status.notice = msg } // nil clears
        hotkey.onStart = { [unowned self] in startRecording() }
        hotkey.onStop = { [unowned self] in stopRecording() }
        hotkey.onCancel = { [unowned self] in cancelRecording() }
        hotkey.isRecording = { [unowned self] in status.phase == .recording }
        refreshPermissions()

        // Debug/automation hook: `notifyutil -p dev.theinemann.trace-mem.meeting` toggles meeting mode.
        var token: Int32 = 0
        notify_register_dispatch("dev.theinemann.trace-mem.meeting", &token, .main) { [unowned self] _ in
            Diag.log("notify: toggle meeting (state \(status.title), running \(meeting.isRunning))")
            toggleMeeting()
        }
        Diag.log("launched")
        if let settingsWarning {
            Diag.error("settings: \(settingsWarning)")
            status.notice = settingsWarning
        }

        installAssets()
    }

    /// V24: save errors show up in the status line; an unreadable file is kept as `settings.json.broken`.
    private func persistSettings() {
        do {
            if settingsUnreadable {
                let backup = try Settings.preserveUnreadable()
                Diag.error("settings were unreadable, kept as \(backup.lastPathComponent)")
                settingsUnreadable = false
            }
            try settings.save()
        } catch {
            Diag.error("settings save: \(error)")
            status.notice = "Einstellungen nicht gespeichert: \(error.localizedDescription)"
        }
    }

    /// V6: install the speech model for the current locale; blocks dictation until done or failed.
    private func installAssets() {
        assetGeneration += 1
        let generation = assetGeneration
        assetsInstalling = true
        Task { [unowned self] in
            var reason: String?
            do { try await dictation.ensureAssets(locale: await Dictation.resolveLocale(settings.locale)) }
            catch {
                Diag.error("speech model: \(error)")
                reason = "Sprachmodell: \(error.localizedDescription)"
            }
            guard generation == assetGeneration else { return } // superseded by a locale change
            assetsInstalling = false
            status.setBlocker(.model, reason)
        }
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
        startTask = Task { [unowned self] in
            do { try await dictation.start(locale: await Dictation.resolveLocale(settings.locale), inputDeviceUID: settings.inputDeviceUID) }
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
        Task { [unowned self] in
            await startTask?.value // short press: wait until start finished (V5)
            startTask = nil
            do {
                let raw = try await dictation.stop()
                let vocabulary = loadVocabulary()
                var text = vocabulary.apply(to: raw) // V17: before cleanup, so the V2 fallback is corrected too
                if !text.isEmpty, settings.provider != .none {
                    status.phase = .cleanup
                    indicator.update(text: "Korrigiere…")
                    let r = await Cleanup.run(text, terms: vocabulary.terms, settings: settings)
                    text = r.text
                    if let f = r.failure { status.notice = "Korrektur übersprungen: \(f.description)" }
                }
                indicator.hide()
                if !text.isEmpty { await Injector.paste(text) }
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
        Task { [unowned self] in
            await startTask?.value
            startTask = nil
            await dictation.cancel()
            indicator.hide()
            if status.phase == .transcribing { status.phase = .idle }
        }
    }

    /// V19: report and return to idle; the next hotkey press starts again.
    private func fail(_ message: String) {
        Diag.error("\(message)")
        status.fail(message)
    }

    // MARK: vocabulary (T19)

    /// V18: unreadable file → reason in the status line, dictation continues uncorrected.
    private func loadVocabulary() -> Vocabulary {
        do { return try Vocabulary.load() }
        catch {
            Diag.error("vocabulary: \(error)")
            status.notice = "Wörterbuch: \(error.localizedDescription)"
            return Vocabulary()
        }
    }

    @objc private func editVocabulary() {
        let url = Vocabulary.url
        if !FileManager.default.fileExists(atPath: url.path) {
            do { try Vocabulary.template.write(to: url, atomically: true, encoding: .utf8) }
            catch {
                Diag.error("vocabulary template: \(error)")
                status.notice = "Wörterbuch: \(error.localizedDescription)" // ⊥ blocked (V18)
                return
            }
        }
        NSWorkspace.shared.open(url)
    }

    // MARK: hotkey settings (T12a)

    private func refreshHotkeyItems() {
        hotkeyItem.title = "Hotkey ändern… (aktuell: \(settings.hotkey.displayName))"
        modeItem.title = settings.hotkey.mode == .hold ? "Modus: Halten zum Sprechen" : "Modus: Drücken für Start/Stopp"
    }

    @objc private func changeHotkey() {
        // already open: restarting would report the old capture and re-enable the tap mid-capture
        guard !capturePanel.isCapturing else { capturePanel.present(); return }
        hotkey.stop() // don't trigger recordings while capturing
        capturePanel.show(current: settings.hotkey) { [unowned self] binding in // V22: called on every way out
            if var b = binding {
                b.mode = settings.hotkey.mode
                settings.hotkey = b
                refreshHotkeyItems()
            }
            hotkey.start()
        }
    }

    @objc private func toggleMode() {
        settings.hotkey.mode = settings.hotkey.mode == .hold ? .toggle : .hold
        refreshHotkeyItems()
    }

    // MARK: meeting mode (T15/T16)

    @objc private func toggleMeeting() {
        if meeting.isRunning {
            meetingItem.isEnabled = false
            Task { [unowned self] in
                do {
                    let url = try await meeting.stop(settings: settings)
                    NSWorkspace.shared.open(url)
                    status.notice = nil
                    status.phase = .idle
                } catch { fail("Meeting: \(error.localizedDescription)") }
                meetingItem.title = "Meeting aufnehmen"
                meetingItem.isEnabled = true
            }
        } else {
            guard status.canStart else { retryFailedModelInstall(); return } // V11
            status.notice = nil
            status.phase = .meeting
            meetingItem.title = "Meeting beenden"
            Task { [unowned self] in
                do { try await meeting.start(locale: await Dictation.resolveLocale(settings.locale), inputDeviceUID: settings.inputDeviceUID) }
                catch {
                    fail("Meeting: \(error.localizedDescription)")
                    meetingItem.title = "Meeting aufnehmen"
                }
            }
        }
    }

    // MARK: locale

    /// "System (Englisch)" instead of a raw identifier like `en_US@rg=dezzzz` (O6): names the language
    /// the system choice resolves to.
    private static func systemLocaleTitle(_ current: Locale = .current) -> String {
        let name = current.language.languageCode
            .flatMap { Locale(identifier: "de_DE").localizedString(forLanguageCode: $0.identifier) }
        return "System (\(name ?? current.identifier))"
    }

    private func refreshLocaleItems() {
        for it in localeMenu.items { it.state = (it.representedObject as? String) == settings.locale ? .on : .off }
    }

    @objc private func pickLocale(_ sender: NSMenuItem) {
        settings.locale = sender.representedObject as? String
        refreshLocaleItems()
        installAssets()
    }

    // MARK: microphone (V15)

    private func rebuildMicMenu() {
        micMenu.removeAllItems()
        let auto = NSMenuItem(title: "Automatisch (eingebautes bevorzugt)", action: #selector(pickMic(_:)), keyEquivalent: "")
        auto.target = self
        auto.state = settings.inputDeviceUID == nil ? .on : .off
        micMenu.addItem(auto)
        let entries = MicSelection.menuEntries(devices: MicSelection.available.map(MicSelection.info),
                                               selectedUID: settings.inputDeviceUID, selectedName: settings.inputDeviceName)
        var previousVirtual: Bool?
        for e in entries {
            if e.isVirtual != previousVirtual {
                micMenu.addItem(.separator())
                if e.isVirtual { micMenu.addItem(.sectionHeader(title: "Virtuelle Geräte")) }
                previousVirtual = e.isVirtual
            }
            let it = NSMenuItem(title: e.title, action: #selector(pickMic(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = e.uid
            it.state = e.isSelected ? .on : .off
            micMenu.addItem(it)
        }
    }

    @objc private func pickMic(_ sender: NSMenuItem) {
        let uid = sender.representedObject as? String
        let connectedName = uid.flatMap { u in MicSelection.available.first { $0.uniqueID == u }?.localizedName }
        var s = settings
        // keep the name so a disconnected device can still be shown by name (O7)
        s.inputDeviceName = connectedName ?? (uid != nil && uid == settings.inputDeviceUID ? settings.inputDeviceName : nil)
        s.inputDeviceUID = uid
        settings = s
    }

    // MARK: files

    @objc private func openMeetingsFolder() {
        let dir = TranscriptWriter.defaultDirectory
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            NSWorkspace.shared.open(dir)
        } catch {
            status.notice = "Meetings-Ordner: \(error.localizedDescription)"
        }
    }

    @objc private func openLog() { NSWorkspace.shared.open(Diag.fileURL) }

    private func actionItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    // MARK: cleanup provider (T12)

    private static func providerTitle(_ p: Settings.Provider) -> String {
        switch p {
        case .apple: "Apple Intelligence (on-device)"
        case .claude: "Claude CLI"
        case .codex: "Codex CLI"
        case .none: "Aus (Rohtext)"
        }
    }

    private func refreshProviderItems() {
        for it in providerMenu.items {
            it.state = (it.representedObject as? String) == settings.provider.rawValue ? .on : .off
        }
        for it in summaryMenu.items {
            it.state = (it.representedObject as? String) == settings.summaryProvider?.rawValue ? .on : .off
        }
    }

    @objc private func pickSummaryProvider(_ sender: NSMenuItem) {
        settings.summaryProvider = (sender.representedObject as? String).flatMap(Settings.Provider.init(rawValue:))
        refreshProviderItems()
    }

    @objc private func pickProvider(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let p = Settings.Provider(rawValue: raw) else { return }
        settings.provider = p
        refreshProviderItems()
    }

    // MARK: permissions

    func refreshPermissions() {
        for (p, item) in permissionItems {
            guard let ok = p.granted else { item.state = .off; item.title = p.title; continue }
            item.state = ok ? .on : .off
            item.title = ok ? p.title : "\(p.title) – fehlt, klicken zum Erteilen"
        }
        status.setBlocker(.permission, Permission.allGranted ? nil : "Berechtigung fehlt")
        if Permission.accessibility.granted == true, !hotkey.isActive { hotkey.start() }
    }

    @objc private func requestPermission(_ sender: NSMenuItem) {
        (sender.representedObject as? Permission)?.request()
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) { refreshPermissions(); rebuildMicMenu() }
}
