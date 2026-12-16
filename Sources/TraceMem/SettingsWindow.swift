import AppKit
import SwiftUI

/// Panes of the settings window, in toolbar order.
enum SettingsPane: String, CaseIterable, Sendable {
    case general, language, correction, vocabulary, history, permissions, about

    var title: String {
        switch self {
        case .general: "Allgemein"
        case .language: "Sprache"
        case .correction: "Korrektur"
        case .vocabulary: "Wörterbuch"
        case .history: "Verlauf"
        case .permissions: "Berechtigungen"
        case .about: "Über"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .language: "waveform.and.mic"
        case .correction: "text.badge.checkmark"
        case .vocabulary: "character.book.closed"
        case .history: "clock.arrow.circlepath"
        case .permissions: "lock.shield"
        case .about: "info.circle"
        }
    }
}

/// Native settings window (O5) for an accessory app: toolbar tabs with SF Symbols, SwiftUI panes on system
/// material, follows light/dark and the accent color. Opened from the menu item "Einstellungen…" or ⌘,; comes to the
/// front without a Dock icon. The panes read and change `SettingsModel` only.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    let model: SettingsModel
    private(set) var window: NSWindow?
    private var tabs: NSTabViewController?
    /// App that was in front before the window activated trace-mem; gets the focus back on close (next dictation).
    private var previousApp: NSRunningApplication?

    init(model: SettingsModel) {
        self.model = model
    }

    /// Builds the window on first use, selects `pane` and brings it to the front (activates the app).
    func show(pane: SettingsPane? = nil) {
        let window = window ?? makeWindow()
        if let pane { select(pane) }
        if !NSApp.isActive { // opened from the status menu: the user's app is still frontmost
            let front = NSWorkspace.shared.frontmostApplication
            previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func select(_ pane: SettingsPane) {
        tabs?.selectedTabViewItemIndex = SettingsPane.allCases.firstIndex(of: pane) ?? 0
    }

    /// Builds the window without showing it (also used by the screenshot harness).
    @discardableResult
    func makeWindow() -> NSWindow {
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        for pane in SettingsPane.allCases {
            let host = NSHostingController(rootView: SettingsPaneView(pane: pane, model: model))
            host.sizingOptions = [.preferredContentSize]
            host.title = pane.title
            let item = NSTabViewItem(viewController: host)
            item.label = pane.title
            item.image = NSImage(systemSymbolName: pane.symbol, accessibilityDescription: pane.title)
            tabs.addTabViewItem(item)
        }
        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace]
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("trace-mem.settings")
        self.tabs = tabs
        self.window = window
        return window
    }

    /// Back from System Settings or a text editor: devices, permissions and the vocabulary file may have changed.
    func windowDidBecomeKey(_ notification: Notification) {
        Task { await model.reload() }
    }

    /// An accessory app without a window stays the active app, so the next dictation would find no focused field
    /// ("Nicht eingefügt"). Hand the activation back to the app that was in front before. Not `NSApp.hide`: that
    /// would also hide the meeting panel and the HUD.
    func windowWillClose(_ notification: Notification) { handFocusBack() }

    func windowDidMiniaturize(_ notification: Notification) { handFocusBack() }

    private func handFocusBack() {
        defer { previousApp = nil }
        guard NSApp.isActive else { return } // the user already switched to another app
        if let previous = previousApp, !previous.isTerminated {
            NSApp.yieldActivation(to: previous)
            previous.activate()
        } else {
            NSApp.deactivate()
        }
    }
}
