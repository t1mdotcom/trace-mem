import AppKit
import os
import notify

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let log = Logger(subsystem: "dev.theinemann.trace-mem", category: "app")

    private var statusItem: NSStatusItem!
    private let statusLine = NSMenuItem(title: AppStatus().title, action: nil, keyEquivalent: "")
    /// Shown only while the permission is missing (V4); the full overview is in the settings window.
    private var permissionItems: [Permission: NSMenuItem] = [:]
    private let permissionSeparator = NSMenuItem.separator()
    private let settingsWarning: String?
    private let meeting: MeetingSession
    private let controller: AppController
    private let system: SystemEnvironment
    private let settingsWindow: SettingsWindowController
    private let micMenu = NSMenu()
    private let localeMenu = NSMenu()
    private let historyMenu = NSMenu()
    private struct LocaleMenuKey: Equatable {
        var languages: SpeechLanguages?
        var locale: String?
    }
    private var renderedLocaleMenu: LocaleMenuKey?
    private let meetingItem = NSMenuItem(title: "Meeting aufnehmen", action: #selector(toggleMeeting), keyEquivalent: "")
    /// Shown below the status line only while it names a problem (notice): the short way to the details.
    private let logItem = NSMenuItem(title: "Log öffnen", action: #selector(openLog), keyEquivalent: "")

    override init() {
        let loaded = Settings.load() // V24: reading never writes
        settingsWarning = loaded.warning
        let meeting = MeetingSession(bandCount: MeetingPanel.bandCount)
        self.meeting = meeting
        let spectrum = SpectrumFeed(bandCount: IndicatorPanel.bandCount)
        // band levels bypass the controller (V27, V34): straight from the recorders to the panels
        let meetingPanel = MeetingPanel(levels: { [meeting] source, now in meeting.levels(source, at: now) })
        system = SystemEnvironment(settingsUnreadable: loaded.unreadable)
        controller = AppController(settings: loaded.settings, dictation: Dictation(spectrum: spectrum), meeting: meeting,
                                   indicator: IndicatorPanel(spectrum: spectrum), meetingPanel: meetingPanel,
                                   hotkey: HotkeyTap(), capture: HotkeyCapturePanel(), env: system)
        settingsWindow = SettingsWindowController(model: SettingsModel(controller: controller, env: system))
        super.init()
    }

    /// Status line, icon, meeting item and the language menu; runs whenever the controller changes.
    private func render() {
        let status = controller.status
        statusLine.title = status.title
        logItem.isHidden = status.notice == nil
        statusItem?.button?.image = NSImage(systemSymbolName: status.symbol, accessibilityDescription: status.title)
        meetingItem.title = controller.isMeetingActive ? "Meeting beenden" : "Meeting aufnehmen"
        meetingItem.isEnabled = !controller.isStoppingMeeting
        refreshLocaleItems()
        settingsWindow.model.refresh()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: AppState.idle.symbol, accessibilityDescription: "trace-mem")

        // Order (O5): status + actions, quick switches, missing permissions, places, settings. Everything else
        // lives in the settings window.
        let menu = NSMenu()
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        logItem.target = self
        logItem.isHidden = true
        menu.addItem(logItem)
        meetingItem.target = self
        menu.addItem(meetingItem)
        let historyItem = NSMenuItem(title: "Letzte Diktate", action: nil, keyEquivalent: "")
        historyItem.submenu = historyMenu
        menu.addItem(historyItem)
        menu.addItem(.separator())

        let localeItem = NSMenuItem(title: "Sprache", action: nil, keyEquivalent: "")
        localeItem.submenu = localeMenu
        menu.addItem(localeItem)
        refreshLocaleItems()
        let micItem = NSMenuItem(title: "Mikrofon", action: nil, keyEquivalent: "")
        micItem.submenu = micMenu
        menu.addItem(micItem)
        menu.addItem(.separator())

        for p in Permission.allCases where p.granted != nil { // system audio is not queryable: settings window only
            let item = NSMenuItem(title: "\(p.title) fehlt – klicken zum Erteilen", action: #selector(requestPermission(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = p
            item.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
            permissionItems[p] = item
            menu.addItem(item)
        }
        menu.addItem(permissionSeparator)

        menu.addItem(actionItem("Meetings-Ordner öffnen", #selector(openMeetingsFolder)))
        let settingsItem = actionItem("Einstellungen…", #selector(openSettings))
        settingsItem.keyEquivalent = ","
        menu.addItem(settingsItem)
        menu.addItem(.separator())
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

    /// Hidden main menu: key equivalents while the settings window is in front (⌘, ⌘W ⌘Q, editing in text fields).
    /// An accessory app has no visible menu bar, but AppKit still routes shortcuts through it.
    private func installMainMenu() {
        let main = NSMenu()
        func submenu(_ title: String, _ items: [NSMenuItem]) {
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = menu
            main.addItem(item)
        }
        let settings = actionItem("Einstellungen…", #selector(openSettings))
        settings.keyEquivalent = ","
        submenu("trace-mem", [settings, .separator(),
                              NSMenuItem(title: "trace-mem beenden", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")])
        let redo = NSMenuItem(title: "Wiederholen", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        submenu("Bearbeiten", [NSMenuItem(title: "Widerrufen", action: Selector(("undo:")), keyEquivalent: "z"), redo, .separator(),
                               NSMenuItem(title: "Ausschneiden", action: #selector(NSText.cut(_:)), keyEquivalent: "x"),
                               NSMenuItem(title: "Kopieren", action: #selector(NSText.copy(_:)), keyEquivalent: "c"),
                               NSMenuItem(title: "Einsetzen", action: #selector(NSText.paste(_:)), keyEquivalent: "v"),
                               NSMenuItem(title: "Alles auswählen", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")])
        submenu("Fenster", [NSMenuItem(title: "Schließen", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")])
        NSApp.mainMenu = main
    }

    @objc private func openSettings() { settingsWindow.show() }

    // MARK: meeting mode (T15/T16)

    @objc private func toggleMeeting() { controller.toggleMeeting() }

    // MARK: locale: quick switch (I.locale); the same choices as the settings window

    private func refreshLocaleItems() {
        let languages = controller.languages
        let locale = controller.settings.locale
        // render() runs on every status change (e.g. each model download tick): rebuild only when the input changed
        let key = LocaleMenuKey(languages: languages, locale: locale)
        guard key != renderedLocaleMenu else { return }
        renderedLocaleMenu = key
        localeMenu.removeAllItems()
        for choice in SpeechLanguage.choices(languages: languages, locale: locale) {
            let it = localeItem(choice)
            it.state = choice.id == locale ? .on : .off
            localeMenu.addItem(it)
        }
        if let region = SpeechLanguage.regionChoice(languages: languages, locale: locale) {
            localeMenu.addItem(.separator())
            localeMenu.addItem(localeItem(region))
        }
    }

    private func localeItem(_ choice: LanguageChoice) -> NSMenuItem {
        let it = actionItem(choice.title, #selector(pickLocale(_:)))
        it.representedObject = choice.id
        return it
    }

    @objc private func pickLocale(_ sender: NSMenuItem) { controller.changeLocale(sender.representedObject as? String) }

    // MARK: microphone (V15): quick switch, e.g. a headset before a meeting

    private func rebuildMicMenu() {
        micMenu.removeAllItems()
        let settings = controller.settings
        let auto = actionItem("Automatisch (eingebautes bevorzugt)", #selector(pickMic(_:)))
        auto.state = settings.inputDeviceUID == nil ? .on : .off
        micMenu.addItem(auto)
        let entries = MicSelection.menuEntries(devices: system.microphones(), selectedUID: settings.inputDeviceUID,
                                               selectedName: settings.inputDeviceName)
        var previousVirtual: Bool?
        for e in entries {
            if e.isVirtual != previousVirtual {
                micMenu.addItem(.separator())
                if e.isVirtual { micMenu.addItem(.sectionHeader(title: "Virtuelle Geräte")) }
                previousVirtual = e.isVirtual
            }
            let it = actionItem(e.title, #selector(pickMic(_:)))
            it.representedObject = e.uid
            it.state = e.isSelected ? .on : .off
            micMenu.addItem(it)
        }
    }

    @objc private func pickMic(_ sender: NSMenuItem) {
        let uid = sender.representedObject as? String
        controller.selectMicrophone(uid: uid, connectedName: uid.flatMap { u in system.microphones().first { $0.uid == u }?.name })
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
        guard controller.settings.historyEnabled else {
            historyMenu.addItem(disabledItem("Verlauf ist aus"))
            historyMenu.addItem(actionItem("Verlauf in den Einstellungen…", #selector(openHistorySettings)))
            return
        }
        if controller.history.entries.isEmpty { historyMenu.addItem(disabledItem("Noch keine Diktate")) }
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

    @objc private func openHistorySettings() { settingsWindow.show(pane: .history) }

    // MARK: files

    @objc private func openMeetingsFolder() {
        do { try system.openMeetingsFolder() }
        catch { controller.showNotice("Meetings-Ordner: \(error.localizedDescription)") }
    }

    @objc private func openLog() { system.openLog() }

    private func actionItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    // MARK: permissions (V4): a menu item only while missing

    func refreshPermissions() {
        for (p, item) in permissionItems { item.isHidden = p.granted == true }
        permissionSeparator.isHidden = permissionItems.values.allSatisfy(\.isHidden)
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
