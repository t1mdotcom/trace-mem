import AppKit
import os
import notify

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let log = Logger(subsystem: "dev.theinemann.trace-mem", category: "app")

    private var statusItem: NSStatusItem!
    private let statusLine = NSMenuItem(title: AppStatus().title, action: nil, keyEquivalent: "")
    private var permissionItems: [Permission: NSMenuItem] = [:]
    /// Menu actions read and change the controller's settings; the controller persists them (V24).
    private var settings: Settings {
        get { controller.settings }
        set { controller.settings = newValue }
    }
    private let settingsWarning: String?
    private let meeting: MeetingSession
    private let controller: AppController
    private let hotkeyItem = NSMenuItem(title: "", action: #selector(changeHotkey), keyEquivalent: "")
    private let modeItem = NSMenuItem(title: "", action: #selector(toggleMode), keyEquivalent: "")
    private let providerMenu = NSMenu()
    private let summaryMenu = NSMenu()
    private let micMenu = NSMenu()
    private let localeMenu = NSMenu()
    private let historyMenu = NSMenu()
    private struct LocaleMenuKey: Equatable {
        var languages: SpeechLanguages?
        var locale: String?
    }
    private var renderedLocaleMenu: LocaleMenuKey?
    private let meetingItem = NSMenuItem(title: "Meeting aufnehmen", action: #selector(toggleMeeting), keyEquivalent: "")
    private let soundsItem = NSMenuItem(title: "Töne bei Start und Stopp", action: #selector(toggleSounds), keyEquivalent: "")
    private let notificationsItem = NSMenuItem(title: "Mitteilung bei Fehlern", action: #selector(toggleNotifications), keyEquivalent: "")

    override init() {
        let loaded = Settings.load() // V24: reading never writes
        settingsWarning = loaded.warning
        let meeting = MeetingSession(bandCount: MeetingPanel.bandCount)
        self.meeting = meeting
        let spectrum = SpectrumFeed(bandCount: IndicatorPanel.bandCount)
        // band levels bypass the controller (V27, V34): straight from the recorders to the panels
        let meetingPanel = MeetingPanel(levels: { [meeting] source, now in meeting.levels(source, at: now) })
        controller = AppController(settings: loaded.settings, dictation: Dictation(spectrum: spectrum), meeting: meeting,
                                   indicator: IndicatorPanel(spectrum: spectrum), meetingPanel: meetingPanel,
                                   hotkey: HotkeyTap(), capture: HotkeyCapturePanel(),
                                   env: SystemEnvironment(settingsUnreadable: loaded.unreadable))
        super.init()
    }

    /// Status line, icon and every settings-dependent item; runs whenever the controller changes.
    private func render() {
        let status = controller.status
        statusLine.title = status.title
        statusItem?.button?.image = NSImage(systemSymbolName: status.symbol, accessibilityDescription: status.title)
        meetingItem.title = controller.isMeetingActive ? "Meeting beenden" : "Meeting aufnehmen"
        meetingItem.isEnabled = !controller.isStoppingMeeting
        refreshHotkeyItems()
        refreshLocaleItems()
        refreshProviderItems()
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
        let historyItem = NSMenuItem(title: "Letzte Diktate", action: nil, keyEquivalent: "")
        historyItem.submenu = historyMenu
        menu.addItem(historyItem)
        menu.addItem(.separator())

        hotkeyItem.target = self
        modeItem.target = self
        menu.addItem(hotkeyItem)
        menu.addItem(modeItem)
        refreshHotkeyItems()
        let localeItem = NSMenuItem(title: "Sprache", action: nil, keyEquivalent: "")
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
        soundsItem.target = self
        notificationsItem.target = self
        menu.addItem(soundsItem)
        menu.addItem(notificationsItem)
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

        controller.onChange = { [unowned self] in render() }
        refreshPermissions()

        // Debug/automation hook: `notifyutil -p dev.theinemann.trace-mem.meeting` toggles meeting mode.
        var token: Int32 = 0
        notify_register_dispatch("dev.theinemann.trace-mem.meeting", &token, .main) { [unowned self] _ in
            Diag.log("notify: toggle meeting (state \(controller.status.title), running \(meeting.isRunning))")
            controller.toggleMeeting()
        }
        Diag.log("launched")
        controller.launch(settingsWarning: settingsWarning)
    }

    // MARK: vocabulary (T19)

    @objc private func editVocabulary() {
        let url = Vocabulary.url
        if !FileManager.default.fileExists(atPath: url.path) {
            do { try Vocabulary.template.write(to: url, atomically: true, encoding: .utf8) }
            catch {
                Diag.error("vocabulary template: \(error)")
                controller.showNotice("Wörterbuch: \(error.localizedDescription)") // ⊥ blocked (V18)
                return
            }
        }
        NSWorkspace.shared.open(url)
    }

    // MARK: hotkey settings (T12a)

    private func refreshHotkeyItems() {
        hotkeyItem.title = "Hotkey ändern… (aktuell: \(settings.hotkey.displayName))"
        modeItem.title = settings.hotkey.mode == .hold ? "Modus: Halten zum Sprechen" : "Modus: Drücken für Start/Stopp"
        soundsItem.state = settings.feedbackSounds ? .on : .off
        notificationsItem.state = settings.errorNotifications ? .on : .off
    }

    @objc private func changeHotkey() { controller.changeHotkey() }

    @objc private func toggleMode() {
        settings.hotkey.mode = settings.hotkey.mode == .hold ? .toggle : .hold
    }

    // MARK: feedback (V28)

    @objc private func toggleSounds() { settings.feedbackSounds.toggle() }

    @objc private func toggleNotifications() { settings.errorNotifications.toggle() }

    // MARK: meeting mode (T15/T16)

    @objc private func toggleMeeting() { controller.toggleMeeting() }

    // MARK: locale

    /// "System (Englisch)" names the language "System" resolves to (O6, F8), never a raw identifier. Each entry says
    /// when its speech model is not installed yet. With "System" chosen and a region language that differs (English
    /// macOS in Germany), an extra entry sets that language explicitly; the region alone never switches it.
    private func refreshLocaleItems() {
        let languages = controller.languages
        // render() runs on every status change (e.g. each model download tick): rebuild only when the input changed
        let key = LocaleMenuKey(languages: languages, locale: settings.locale)
        guard key != renderedLocaleMenu else { return }
        renderedLocaleMenu = key
        func suffix(_ id: String) -> String {
            guard let languages, !languages.isInstalled(Locale(identifier: id)) else { return "" }
            return " – Modell nicht installiert"
        }
        localeMenu.removeAllItems()
        let system = languages.map { "System (\(SpeechLanguage.name($0.system)))" + suffix(SpeechLanguage.id($0.system)) } ?? "System"
        var entries: [(String, String?)] = [(system, nil), ("Deutsch" + suffix("de-DE"), "de-DE"), ("English" + suffix("en-US"), "en-US")]
        if let custom = settings.locale, !["de-DE", "en-US"].contains(custom) { // e.g. set via the region entry
            entries.append((SpeechLanguage.name(Locale(identifier: custom)) + suffix(custom), custom))
        }
        for (title, id) in entries {
            let it = NSMenuItem(title: title, action: #selector(pickLocale(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = id
            it.state = id == settings.locale ? .on : .off
            localeMenu.addItem(it)
        }
        if settings.locale == nil, let region = languages?.regionSuggestion {
            localeMenu.addItem(.separator())
            let id = SpeechLanguage.id(region.locale)
            let it = NSMenuItem(title: "Region \(region.regionName): \(SpeechLanguage.name(region.locale)) verwenden",
                                action: #selector(pickLocale(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = id
            localeMenu.addItem(it)
        }
    }

    @objc private func pickLocale(_ sender: NSMenuItem) { controller.changeLocale(sender.representedObject as? String) }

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

    // MARK: history (I.history): "Letzte Diktate", rebuilt on open

    private static let timeFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
    private static let dayTimeFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "dd.MM. HH:mm"
        return f
    }()

    /// "14:05 · Hallo Welt, das ist ein … – Notes" (+ " · nicht eingefügt").
    private static func historyTitle(_ e: HistoryEntry) -> String {
        let when = (Calendar.current.isDateInToday(e.date) ? timeFormat : dayTimeFormat).string(from: e.date)
        let flat = e.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let preview = flat.count > 48 ? String(flat.prefix(47)) + "…" : flat
        var title = "\(when) · \(preview)"
        if let app = e.app { title += " – \(app)" }
        if !e.pasted { title += " · nicht eingefügt" }
        return title
    }

    private func rebuildHistoryMenu() {
        historyMenu.removeAllItems()
        if !settings.historyEnabled {
            historyMenu.addItem(disabledItem("Verlauf ist aus"))
        } else if controller.history.entries.isEmpty {
            historyMenu.addItem(disabledItem("Noch keine Diktate"))
        }
        for e in controller.history.entries {
            let item = NSMenuItem(title: Self.historyTitle(e), action: nil, keyEquivalent: "")
            let sub = NSMenu()
            sub.addItem(historyAction("Erneut einfügen", #selector(repasteHistoryEntry(_:)), e.id))
            sub.addItem(historyAction("Kopieren", #selector(copyHistoryEntry(_:)), e.id))
            if e.raw != e.text { sub.addItem(historyAction("Rohtext kopieren", #selector(copyHistoryRaw(_:)), e.id)) }
            item.submenu = sub
            historyMenu.addItem(item)
        }
        historyMenu.addItem(.separator())
        let clear = actionItem("Verlauf löschen", #selector(clearHistory))
        clear.isEnabled = !controller.history.entries.isEmpty
        historyMenu.addItem(clear)
        let toggle = actionItem("Verlauf speichern (lokal, letzte \(DictationHistory.limit))", #selector(toggleHistory))
        toggle.state = settings.historyEnabled ? .on : .off
        historyMenu.addItem(toggle)
        historyMenu.autoenablesItems = false
    }

    private func historyAction(_ title: String, _ action: Selector, _ id: HistoryEntry.ID) -> NSMenuItem {
        let item = actionItem(title, action)
        item.representedObject = id
        return item
    }

    private func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @objc private func repasteHistoryEntry(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        // let the menu close first so ⌘V reaches the app that had the focus
        Task { @MainActor [controller] in
            try? await Task.sleep(for: .milliseconds(150))
            controller.pasteHistoryEntry(id)
        }
    }

    @objc private func copyHistoryEntry(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        controller.copyHistoryEntry(id)
    }

    @objc private func copyHistoryRaw(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        controller.copyHistoryEntry(id, raw: true)
    }

    @objc private func clearHistory() { controller.clearHistory() }

    @objc private func toggleHistory() { settings.historyEnabled.toggle() }

    // MARK: files

    @objc private func openMeetingsFolder() {
        let dir = TranscriptWriter.defaultDirectory
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            NSWorkspace.shared.open(dir)
        } catch {
            controller.showNotice("Meetings-Ordner: \(error.localizedDescription)")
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
    }

    @objc private func pickProvider(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let p = Settings.Provider(rawValue: raw) else { return }
        settings.provider = p
    }

    // MARK: permissions

    func refreshPermissions() {
        for (p, item) in permissionItems {
            guard let ok = p.granted else { item.state = .off; item.title = p.title; continue }
            item.state = ok ? .on : .off
            item.title = ok ? p.title : "\(p.title) – fehlt, klicken zum Erteilen"
        }
        controller.permissionsChanged(allGranted: Permission.allGranted,
                                      accessibilityGranted: Permission.accessibility.granted == true)
    }

    @objc private func requestPermission(_ sender: NSMenuItem) {
        (sender.representedObject as? Permission)?.request()
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) { refreshPermissions(); rebuildMicMenu(); rebuildHistoryMenu() }
}
