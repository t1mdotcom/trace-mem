import AppKit

/// Movable meeting panel (O11) in the HUD's retro LED look: header with state LED, state, timecode, minimize and stop;
/// while recording one equalizer strip per source with its line count and a silence hint; after stop the progress,
/// then the file with "Datei öffnen". Position and minimized state are remembered (UserDefaults, UI state only).
/// V34: equalizers and their display links run only while recording and expanded; the clock only while recording or
/// summarizing; nothing runs while hidden. Reduce Motion: no fades or animated resizing, plain levels (V29).
@MainActor
final class MeetingPanel: MeetingIndicator {
    static let bandCount = EqualizerView.Style.meeting.bandCount

    var onStop: () -> Void = {}
    var onOpen: () -> Void = {}
    var onRetry: () -> Void = {}
    var onCancelSummary: () -> Void = {}

    private typealias Palette = IndicatorPanel.Palette
    private static let margin: CGFloat = 18 // room for the glow around the device
    private static let positionKey = "meetingPanel.topLeft"
    private static let collapsedKey = "meetingPanel.collapsed"
    private static let amber = NSColor(srgbRed: 1, green: 0.72, blue: 0.28, alpha: 1)
    private static let nameWidth: CGFloat = 58
    private static let countWidth: CGFloat = 34

    private struct Strip {
        let row: NSStackView
        let name: NSTextField
        let equalizer: EqualizerView
        let count: NSTextField
    }

    private let panel: NSPanel
    private let root = NSView()
    private let device = DeviceView()
    private let led = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "")
    private var collapseButton: DeviceButton!
    private var stopButton: DeviceButton!
    private var cancelButton: DeviceButton!
    private var closeButton: DeviceButton!
    private var openButton: DeviceButton!
    private var retryButton: DeviceButton!
    private var strips: [MeetingSource: Strip] = [:]
    private let stripStack = NSStackView()
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private let progress = SegmentBar(count: 32)
    private let fileLabel = NSTextField(labelWithString: "")
    private let doneRow = NSStackView()
    private var headerWidth: NSLayoutConstraint!
    private let contentWidth: CGFloat
    private let levels: @MainActor (MeetingSource, Double) -> [Float]
    private let defaults: UserDefaults

    private var state: MeetingPanelState?
    /// Start of the recording or of the summary, for the clock.
    private var since: Date?
    private var clock: Timer?
    private var collapsed: Bool
    private var equalizersRunning = false
    /// Bumped on every show/hide so a pending fade-out from an older state does nothing.
    private var generation = 0

    /// `levels`: band levels per source at a monotonic time (from `MeetingRecorder.levels`).
    init(levels: @escaping @MainActor (MeetingSource, Double) -> [Float], defaults: UserDefaults = .standard) {
        self.levels = levels
        self.defaults = defaults
        collapsed = defaults.bool(forKey: Self.collapsedKey)
        contentWidth = Self.nameWidth + EqualizerView.Style.meeting.width + Self.countWidth + 16
        panel = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false // the device draws its own glow
        panel.isMovableByWindowBackground = true
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.setAccessibilityLabel("Meeting")
        buildViews()
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rememberPosition() }
        }
    }

    // MARK: views

    private func buildViews() {
        panel.contentView = root
        root.addSubview(device)

        led.wantsLayer = true
        led.layer?.cornerRadius = 4
        led.layer?.shadowOpacity = 0.9
        led.layer?.shadowRadius = 4
        led.layer?.shadowOffset = .zero
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        timeLabel.textColor = Palette.timecode
        timeLabel.alignment = .right

        collapseButton = DeviceButton(symbol: "minus", label: "Minimieren") { [weak self] in self?.toggleCollapsed() }
        stopButton = DeviceButton(symbol: "stop.fill", title: "STOPP", label: "Meeting beenden",
                                  tint: Palette.led(.listening)) { [weak self] in self?.onStop() }
        closeButton = DeviceButton(symbol: "xmark", label: "Schließen") { [weak self] in self?.hide() }
        openButton = DeviceButton(symbol: "doc.text", title: "DATEI ÖFFNEN", label: "Datei öffnen") { [weak self] in self?.onOpen() }
        retryButton = DeviceButton(symbol: "arrow.clockwise", title: "WIEDERHOLEN", label: "Zusammenfassung wiederholen") { [weak self] in
            self?.onRetry()
        }
        cancelButton = DeviceButton(symbol: "xmark.circle", title: "ABBRECHEN", label: "Zusammenfassung abbrechen") { [weak self] in
            self?.onCancelSummary()
        }

        let header = NSStackView(views: [led, titleLabel, NSView(), timeLabel, collapseButton, stopButton, cancelButton, closeButton])
        header.orientation = .horizontal
        header.spacing = 8
        header.alignment = .centerY
        header.setCustomSpacing(12, after: timeLabel)

        for source in MeetingSource.allCases {
            let name = NSTextField(labelWithString: source.rawValue.uppercased())
            name.font = .monospacedSystemFont(ofSize: 10, weight: .semibold)
            let eq = EqualizerView(style: .meeting)
            let count = NSTextField(labelWithString: "0")
            count.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            count.textColor = Palette.dim
            count.alignment = .right
            let row = NSStackView(views: [name, eq, count])
            row.orientation = .horizontal
            row.spacing = 8
            row.alignment = .centerY
            for v in [name, count] { v.translatesAutoresizingMaskIntoConstraints = false }
            NSLayoutConstraint.activate([
                name.widthAnchor.constraint(equalToConstant: Self.nameWidth),
                count.widthAnchor.constraint(equalToConstant: Self.countWidth),
            ])
            stripStack.addArrangedSubview(row)
            strips[source] = Strip(row: row, name: name, equalizer: eq, count: count)
        }
        stripStack.orientation = .vertical
        stripStack.spacing = 4
        stripStack.alignment = .leading

        messageLabel.font = .systemFont(ofSize: 12, weight: .medium)
        messageLabel.maximumNumberOfLines = 2
        messageLabel.preferredMaxLayoutWidth = contentWidth
        fileLabel.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        fileLabel.textColor = Palette.text
        fileLabel.lineBreakMode = .byTruncatingMiddle
        fileLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        doneRow.setViews([fileLabel, NSView(), retryButton, openButton], in: .leading)
        doneRow.orientation = .horizontal
        doneRow.spacing = 8
        doneRow.alignment = .centerY

        let stack = NSStackView(views: [header, stripStack, progress, messageLabel, doneRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.detachesHiddenViews = true
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 13, right: 16)
        device.addSubview(stack)

        for v in [device, led, stack, header, messageLabel, progress, doneRow] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
        }
        let m = Self.margin
        headerWidth = header.widthAnchor.constraint(equalToConstant: contentWidth)
        NSLayoutConstraint.activate([
            device.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            device.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m),
            device.topAnchor.constraint(equalTo: root.topAnchor, constant: m),
            device.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -m),
            stack.leadingAnchor.constraint(equalTo: device.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: device.trailingAnchor),
            stack.topAnchor.constraint(equalTo: device.topAnchor),
            stack.bottomAnchor.constraint(equalTo: device.bottomAnchor),
            led.widthAnchor.constraint(equalToConstant: 8),
            led.heightAnchor.constraint(equalToConstant: 8),
            headerWidth,
            messageLabel.widthAnchor.constraint(equalToConstant: contentWidth),
            progress.widthAnchor.constraint(equalToConstant: contentWidth),
            progress.heightAnchor.constraint(equalToConstant: 6),
            doneRow.widthAnchor.constraint(equalToConstant: contentWidth),
        ])
    }

    // MARK: MeetingIndicator

    func show(_ new: MeetingPanelState) {
        let previous = state
        state = new
        generation += 1
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if previous.map({ !$0.sameKind(as: new) }) ?? true {
            switch new {
            case .recording, .summarizing: since = Date()
            default: since = nil
            }
            announce(new.announcement)
        }
        render()
        updateActivity(reduceMotion: reduceMotion)
        if previous == nil || !panel.isVisible || panel.alphaValue < 1 { present(reduceMotion: reduceMotion) }
        else { resize(reduceMotion: reduceMotion) }
    }

    func hide() {
        guard state != nil else { return }
        state = nil
        since = nil
        generation += 1
        updateActivity(reduceMotion: true)
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            panel.orderOut(nil)
            return
        }
        let g = generation
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == g else { return }
                self.panel.orderOut(nil)
            }
        })
    }

    // MARK: rendering

    private func render() {
        guard let state else { return }
        let ledColor: NSColor
        switch state {
        case .starting: ledColor = Self.amber
        case .recording(let live): ledColor = live.silent.isEmpty ? Palette.led(.listening) : Self.amber
        case .finishing, .summarizing: ledColor = Palette.led(.cleanup)
        case .done(let r): ledColor = r.summaryNote == nil ? Palette.led(.pasted(note: nil)) : Self.amber
        }
        led.layer?.backgroundColor = ledColor.cgColor
        led.layer?.shadowColor = ledColor.cgColor
        titleLabel.attributedStringValue = NSAttributedString(string: state.title, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold), .foregroundColor: Palette.text, .kern: 1.6,
        ])

        var isRecording = false
        if case .recording(let live) = state {
            isRecording = true
            for (source, strip) in strips {
                let silent = live.silent[source] != nil
                strip.name.textColor = silent ? Self.amber : Palette.text
                strip.equalizer.alphaValue = silent ? 0.45 : 1
                let lines = live.lines[source] ?? 0
                strip.count.stringValue = "\(lines)"
                strip.count.setAccessibilityLabel("\(source.rawValue): \(lines) Zeilen")
            }
            panel.contentView?.toolTip = live.hint
        }
        collapseButton.isHidden = !isRecording
        collapseButton.setSymbol(collapsed ? "plus" : "minus", label: collapsed ? "Aufklappen" : "Minimieren")
        headerWidth.isActive = !(isRecording && collapsed)
        stripStack.isHidden = !isRecording || collapsed
        switch state {
        case .starting, .recording: stopButton.isHidden = false
        default: stopButton.isHidden = true
        }
        if case .summarizing = state { cancelButton.isHidden = false } else { cancelButton.isHidden = true }
        if case .done(let r) = state {
            closeButton.isHidden = false
            doneRow.isHidden = false
            retryButton.isHidden = !r.canRetrySummary
            fileLabel.stringValue = r.file.lastPathComponent
            fileLabel.toolTip = r.file.path
        } else {
            closeButton.isHidden = true
            doneRow.isHidden = true
        }
        switch state {
        case .finishing, .summarizing: progress.isHidden = false
        default: progress.isHidden = true
        }

        let message = (isRecording && collapsed) ? nil : state.message
        messageLabel.isHidden = message == nil
        messageLabel.stringValue = message ?? ""
        switch state {
        case .recording, .done: messageLabel.textColor = Self.amber
        default: messageLabel.textColor = Palette.dim
        }
        renderClock()
    }

    /// Timecode while recording; while summarizing the elapsed time, against the request limit for one request or
    /// with the parts done so far for a long meeting (F10).
    private func renderClock() {
        let elapsed = since.map { Date().timeIntervalSince($0) } ?? 0
        let clock = String(format: "%d:%02d", Int(elapsed) / 60, Int(elapsed) % 60)
        switch state {
        case .recording:
            let s = Int(elapsed)
            timeLabel.stringValue = s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                : String(format: "%02d:%02d", s / 60, s % 60)
        case .summarizing(.whole):
            let limit = Double(Cleanup.summaryTimeout.components.seconds)
            progress.fraction = min(1, elapsed / limit)
            timeLabel.stringValue = clock + String(format: " / %d:%02d", Int(limit) / 60, Int(limit) % 60)
        case .summarizing(.part(let index, let count)):
            progress.fraction = Double(index - 1) / Double(count)
            timeLabel.stringValue = clock
        case .summarizing(.merging):
            progress.fraction = 1
            timeLabel.stringValue = clock
        case .finishing:
            progress.fraction = 0
            timeLabel.stringValue = ""
        default:
            timeLabel.stringValue = ""
        }
    }

    // MARK: activity (V34): equalizers and clock only when they show something

    private func updateActivity(reduceMotion: Bool) {
        var recording = false
        if case .recording = state { recording = true }
        var summarizing = false
        if case .summarizing = state { summarizing = true }

        let wantEqualizers = recording && !collapsed
        if wantEqualizers != equalizersRunning {
            equalizersRunning = wantEqualizers
            for (source, strip) in strips {
                if wantEqualizers {
                    strip.equalizer.reset()
                    strip.equalizer.start(reduceMotion: reduceMotion) { [levels] now in levels(source, now) }
                } else {
                    strip.equalizer.reset()
                }
            }
        }
        if recording || summarizing {
            if clock == nil {
                let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.renderClock() }
                }
                t.tolerance = 0.1
                RunLoop.main.add(t, forMode: .common)
                clock = t
            }
        } else {
            clock?.invalidate()
            clock = nil
        }
    }

    private func toggleCollapsed() {
        collapsed.toggle()
        defaults.set(collapsed, forKey: Self.collapsedKey)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        render()
        updateActivity(reduceMotion: reduceMotion)
        resize(reduceMotion: reduceMotion)
    }

    // MARK: placement: remembered top-left corner, kept on screen

    private func present(reduceMotion: Bool) {
        root.layoutSubtreeIfNeeded()
        let size = root.fittingSize
        let saved = (defaults.array(forKey: Self.positionKey) as? [Double]).flatMap { $0.count == 2 ? CGPoint(x: $0[0], y: $0[1]) : nil }
        let main = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let visible = PanelPlacement.screen(containing: saved, screens: NSScreen.screens.map(\.visibleFrame), main: main)
        let origin = PanelPlacement.origin(savedTopLeft: saved, size: size, visible: visible)
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        if reduceMotion {
            panel.alphaValue = 1
            panel.orderFrontRegardless()
            return
        }
        if !panel.isVisible { panel.alphaValue = 0 }
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            panel.animator().alphaValue = 1
        }
    }

    /// New content size, same top-left corner (the user's position), still on screen.
    private func resize(reduceMotion: Bool) {
        root.layoutSubtreeIfNeeded()
        let size = root.fittingSize
        guard size != panel.frame.size else { return }
        let visible = (panel.screen ?? NSScreen.main)?.visibleFrame ?? panel.frame
        let origin = PanelPlacement.origin(savedTopLeft: CGPoint(x: panel.frame.minX, y: panel.frame.maxY), size: size,
                                           visible: visible)
        panel.setFrame(NSRect(origin: origin, size: size), display: true, animate: !reduceMotion)
    }

    private func rememberPosition() {
        guard state != nil else { return }
        defaults.set([Double(panel.frame.minX), Double(panel.frame.maxY)], forKey: Self.positionKey)
    }

    // MARK: accessibility

    private func announce(_ text: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }
}

/// Small LED-style button on the device front. Works in the non-activating panel without activating the app.
@MainActor
final class DeviceButton: NSButton {
    private let handler: () -> Void
    private let tint: NSColor

    init(symbol: String, title: String? = nil, label: String, tint: NSColor = IndicatorPanel.Palette.text,
         handler: @escaping () -> Void) {
        self.handler = handler
        self.tint = tint
        super.init(frame: .zero)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        layer?.borderColor = tint.withAlphaComponent(0.45).cgColor
        layer?.backgroundColor = NSColor(srgbRed: 0.16, green: 0.07, blue: 0.20, alpha: 1).cgColor
        contentTintColor = tint
        imagePosition = title == nil ? .imageOnly : .imageLeading
        imageHugsTitle = true
        alignment = .center
        if let title {
            attributedTitle = NSAttributedString(string: " " + title, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold), .foregroundColor: tint, .kern: 1.2,
            ])
        } else {
            self.title = ""
        }
        setSymbol(symbol, label: label)
        target = self
        action = #selector(fire)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 22),
            widthAnchor.constraint(greaterThanOrEqualToConstant: title == nil ? 24 : 0),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: NSSize {
        let s = super.intrinsicContentSize
        return NSSize(width: s.width + (imagePosition == .imageOnly ? 8 : 14), height: 22)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    func setSymbol(_ symbol: String, label: String) {
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .bold))
        toolTip = label
        setAccessibilityLabel(label)
    }

    @objc private func fire() { handler() }
}

/// Row of LED segments filled up to `fraction` (summary progress).
@MainActor
final class SegmentBar: NSView {
    var fraction: Double = 0 { didSet { if fraction != oldValue { update() } } }
    private var segments: [CALayer] = []
    private static let lit = NSColor(srgbRed: 0.72, green: 0.55, blue: 1, alpha: 1)

    init(count: Int) {
        super.init(frame: .zero)
        wantsLayer = true
        for _ in 0..<count {
            let l = CALayer()
            l.cornerRadius = 1
            layer?.addSublayer(l)
            segments.append(l)
        }
        update()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .progressIndicator }
    override func accessibilityValue() -> Any? { NSNumber(value: fraction) }

    override func layout() {
        super.layout()
        let gap: CGFloat = 3
        let w = (bounds.width - gap * CGFloat(segments.count - 1)) / CGFloat(segments.count)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, l) in segments.enumerated() {
            l.frame = CGRect(x: CGFloat(i) * (w + gap), y: 0, width: w, height: bounds.height)
        }
        CATransaction.commit()
    }

    private func update() {
        let on = Int((fraction * Double(segments.count)).rounded(.down))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, l) in segments.enumerated() {
            l.backgroundColor = Self.lit.withAlphaComponent(i < on ? 1 : 0.14).cgColor
            l.shadowColor = Self.lit.cgColor
            l.shadowOpacity = i < on ? 0.7 : 0
            l.shadowRadius = 2
            l.shadowOffset = .zero
        }
        CATransaction.commit()
    }
}
