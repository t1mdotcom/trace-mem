import AppKit

/// Key window "Hotkey ändern". Uses a local NSEvent monitor, so it works without Accessibility.
/// V22: every way out (key captured, Esc, Abbrechen, close button) removes the monitor and reports exactly once.
@MainActor
final class HotkeyCapturePanel: NSObject, NSWindowDelegate, HotkeyCaptureUI {
    private(set) var window: NSPanel?
    private var monitor: Any?
    private var capture = HotkeyCapture()
    private var onResult: (@MainActor (HotkeyBinding?) -> Void)?
    private let hint = NSTextField(wrappingLabelWithString: "")

    private static let defaultHint = "Esc oder Abbrechen lässt die Belegung, wie sie ist."

    var isCapturing: Bool { monitor != nil }

    /// Starts capturing and shows the panel on the active Space.
    func show(current: HotkeyBinding, onResult: @escaping @MainActor (HotkeyBinding?) -> Void) {
        begin(current: current, onResult: onResult)
        window?.center()
        present()
    }

    /// Brings the open panel to the front.
    func present() {
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    /// Builds the panel and installs the key monitor without presenting it.
    func begin(current: HotkeyBinding, onResult: @escaping @MainActor (HotkeyBinding?) -> Void) {
        finish(nil) // a capture still open gets its callback first
        self.onResult = onResult
        capture = HotkeyCapture()

        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 150),
                        styleMask: [.titled, .closable], backing: .buffered, defer: true)
        p.title = "Hotkey ändern"
        p.level = .floating
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        p.delegate = self
        let content = makeContent(current: current)
        p.contentView = content
        p.setContentSize(content.fittingSize)
        window = p

        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [unowned self] ev in
            let type: CGEventType = ev.type == .keyDown ? .keyDown : .flagsChanged
            let flags = ev.cgEvent?.flags.rawValue ?? UInt64(ev.modifierFlags.rawValue)
            switch capture.handle(type: type, keyCode: ev.keyCode, flags: flags) {
            case .pending: break
            case .cancelled: finish(nil)
            case .rejected(let why):
                hint.stringValue = "\(why). Andere Taste drücken."
                hint.textColor = .systemRed
            case .captured(let b): finish(b)
            }
            return nil
        }
    }

    func windowWillClose(_ notification: Notification) { finish(nil) }

    @objc private func cancelPressed() { finish(nil) }

    private func finish(_ result: HotkeyBinding?) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let w = window {
            window = nil
            w.delegate = nil
            w.orderOut(nil)
        }
        guard let callback = onResult else { return }
        onResult = nil
        callback(result)
    }

    private func makeContent(current: HotkeyBinding) -> NSView {
        let title = NSTextField(labelWithString: "Neue Taste oder Modifier drücken")
        title.font = .boldSystemFont(ofSize: 13)

        let currentLabel = NSTextField(labelWithString: "Aktuell:")
        currentLabel.textColor = .secondaryLabelColor
        let caps = NSStackView(views: [currentLabel] + current.keycaps.map(KeycapView.init(text:)))
        caps.spacing = 4

        hint.stringValue = Self.defaultHint
        hint.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hint.alignment = .center
        hint.preferredMaxLayoutWidth = 292

        let cancel = NSButton(title: "Abbrechen", target: self, action: #selector(cancelPressed))

        let stack = NSStackView(views: [title, caps, hint, cancel])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 16, right: 24)
        stack.widthAnchor.constraint(equalToConstant: 340).isActive = true // hint wraps inside the insets
        return stack
    }
}

/// One key as a rounded cap; colors follow light/dark appearance.
private final class KeycapView: NSView {
    init(text: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.borderWidth = 1
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.borderColor = NSColor.separatorColor.cgColor
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
    }
}
