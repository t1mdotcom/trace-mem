import AppKit

/// Recording HUD at bottom-center: a dark "device front" (same in light and dark mode, O9) with state LED,
/// state name, timecode, the LED equalizer and two lines of live transcript. Non-activating, ignores the mouse.
/// V27: equalizer and timecode run only while listening. V28: terminal states linger, then the panel hides.
/// Reduce Motion: no fades, equalizer shows plain levels.
@MainActor
final class IndicatorPanel: RecordingIndicator {
    static let bandCount = EqualizerView.Style.hud.bandCount

    enum Palette {
        static let text = NSColor(srgbRed: 0.96, green: 0.91, blue: 0.98, alpha: 1)
        static let dim = NSColor(srgbRed: 0.66, green: 0.55, blue: 0.72, alpha: 1)
        static let timecode = NSColor(srgbRed: 1, green: 0.58, blue: 0.92, alpha: 1)

        static func led(_ state: IndicatorState) -> NSColor {
            switch state {
            case .listening: NSColor(srgbRed: 1, green: 0.20, blue: 0.33, alpha: 1)
            case .transcribing: NSColor(srgbRed: 1, green: 0.72, blue: 0.28, alpha: 1)
            case .cleanup: NSColor(srgbRed: 0.72, green: 0.55, blue: 1, alpha: 1)
            case .pasted: NSColor(srgbRed: 0.25, green: 1, blue: 0.62, alpha: 1)
            case .empty: dim
            case .blocked, .notPasted: NSColor(srgbRed: 1, green: 0.72, blue: 0.28, alpha: 1)
            case .failed: NSColor(srgbRed: 1, green: 0.30, blue: 0.30, alpha: 1)
            }
        }
    }

    private static let margin: CGFloat = 18 // room for the glow around the device
    private static let textFont = NSFont.systemFont(ofSize: 13, weight: .medium)

    private let panel: NSPanel
    private let device = DeviceView()
    private let led = NSView()
    private let stateLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let equalizer = EqualizerView(style: .hud)
    private let textLabel = NSTextField(wrappingLabelWithString: "")
    /// Same font and wrapping as `textLabel`; measures which end of the transcript fits in two lines.
    private let measure = NSTextFieldCell(textCell: "")
    private let spectrum: SpectrumFeed
    private let textWidth: CGFloat
    private let twoLines: CGFloat

    private var state: IndicatorState?
    private var transcript = ""
    private var listeningSince: Date?
    private var clock: Timer?
    /// Bumped on every show/hide so a pending linger or fade-out from an older state does nothing.
    private var generation = 0

    init(spectrum: SpectrumFeed) {
        self.spectrum = spectrum
        textWidth = equalizer.intrinsicContentSize.width
        measure.font = Self.textFont
        measure.wraps = true
        measure.lineBreakMode = .byWordWrapping
        measure.stringValue = "Ag\nAg"
        twoLines = ceil(measure.cellSize(forBounds: NSRect(x: 0, y: 0, width: textWidth, height: 1000)).height)
        panel = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false // the device draws its own glow
        panel.ignoresMouseEvents = true
        panel.appearance = NSAppearance(named: .darkAqua)
        buildViews()
    }

    private func buildViews() {
        let root = NSView()
        panel.contentView = root
        root.addSubview(device)

        led.wantsLayer = true
        led.layer?.cornerRadius = 4
        led.layer?.shadowOpacity = 0.9
        led.layer?.shadowRadius = 4
        led.layer?.shadowOffset = .zero

        stateLabel.font = .monospacedSystemFont(ofSize: 11, weight: .semibold)
        stateLabel.textColor = Palette.text
        detailLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        detailLabel.textColor = Palette.timecode
        detailLabel.alignment = .right
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        textLabel.font = Self.textFont
        textLabel.alignment = .center
        textLabel.maximumNumberOfLines = 2
        textLabel.lineBreakMode = .byWordWrapping
        textLabel.preferredMaxLayoutWidth = textWidth

        let header = NSStackView(views: [led, stateLabel, NSView(), detailLabel])
        header.orientation = .horizontal
        header.spacing = 8
        header.alignment = .centerY
        let stack = NSStackView(views: [header, equalizer, textLabel])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 18, bottom: 14, right: 18)
        device.addSubview(stack)

        for v in [device, led, stack, header, textLabel] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false }
        let m = Self.margin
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
            header.widthAnchor.constraint(equalToConstant: textWidth),
            textLabel.widthAnchor.constraint(equalToConstant: textWidth),
            textLabel.heightAnchor.constraint(equalToConstant: twoLines), // fixed: the HUD never jumps (O2)
        ])
        root.layoutSubtreeIfNeeded()
        panel.setContentSize(root.fittingSize)
    }

    // MARK: RecordingIndicator

    func show(_ new: IndicatorState) {
        let previous = state
        state = new
        generation += 1
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if new == .listening {
            transcript = ""
            listeningSince = Date()
            equalizer.reset()
            equalizer.start(reduceMotion: reduceMotion) { [spectrum] now in spectrum.levels(at: now) }
            startClock()
        } else {
            if clock != nil { renderClock() } // freeze the timecode at the recording length
            equalizer.stop()
            stopClock()
        }
        render()
        if previous != new { announce(new.announcement) }

        if previous == nil || !panel.isVisible { present(reduceMotion: reduceMotion) } // also overtakes a fade-out
        if let linger = new.linger {
            let g = generation
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(linger))
                guard let self, generation == g else { return }
                hide()
            }
        }
    }

    func update(text: String) {
        transcript = text
        renderText()
    }

    func hide() {
        guard state != nil else { return }
        state = nil
        transcript = ""
        generation += 1
        stopClock()
        equalizer.stop()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            panel.orderOut(nil)
            equalizer.reset()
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
                self.equalizer.reset()
            }
        })
    }

    // MARK: rendering

    private func present(reduceMotion: Bool) {
        if let screen = NSScreen.main {
            let f = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: (f.midX - panel.frame.width / 2).rounded(), y: f.minY + 40 - Self.margin))
        }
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

    private func render() {
        guard let state else { return }
        let color = Palette.led(state)
        led.layer?.backgroundColor = color.cgColor
        led.layer?.shadowColor = color.cgColor
        stateLabel.attributedStringValue = NSAttributedString(string: state.title, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold), .foregroundColor: Palette.text, .kern: 1.6,
        ])
        switch state {
        case .listening:
            detailLabel.textColor = Palette.timecode
            renderClock()
        case .transcribing, .cleanup:
            break
        case .pasted(let note):
            detailLabel.textColor = Palette.led(.transcribing)
            detailLabel.stringValue = note ?? ""
        case .empty, .blocked, .failed, .notPasted:
            detailLabel.stringValue = ""
        }
        renderText()
    }

    private func renderText() {
        guard let state else { return }
        let text: String
        let color: NSColor
        if let message = state.message {
            text = message
            color = Palette.led(state)
        } else if transcript.isEmpty {
            text = state == .listening ? "Sprich jetzt" : state == .empty ? "Kein Text eingefügt" : ""
            color = Palette.dim
        } else {
            text = transcript
            color = Palette.text
        }
        textLabel.textColor = color
        textLabel.stringValue = TextTail.fitting(text) { candidate in
            measure.stringValue = candidate
            return measure.cellSize(forBounds: NSRect(x: 0, y: 0, width: textWidth, height: 1000)).height <= twoLines + 0.5
        }
    }

    // MARK: timecode (only while listening, V27)

    private func startClock() {
        stopClock()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.renderClock() }
        }
        t.tolerance = 0.1
        RunLoop.main.add(t, forMode: .common)
        clock = t
    }

    private func stopClock() {
        clock?.invalidate()
        clock = nil
    }

    private func renderClock() {
        let seconds = listeningSince.map { Int(Date().timeIntervalSince($0)) } ?? 0
        detailLabel.stringValue = String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    // MARK: accessibility (O10)

    private func announce(_ text: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }
}

/// Device front: dark violet face with a lighter top edge, thin magenta rim and a soft outer glow.
@MainActor
final class DeviceView: NSView {
    private let sheen = CAGradientLayer()

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        let l = layer!
        l.backgroundColor = NSColor(srgbRed: 0.075, green: 0.035, blue: 0.10, alpha: 1).cgColor
        l.cornerRadius = 18
        l.cornerCurve = .continuous
        l.borderWidth = 1
        l.borderColor = NSColor(srgbRed: 1, green: 0.16, blue: 0.78, alpha: 0.38).cgColor
        l.shadowColor = NSColor(srgbRed: 1, green: 0.1, blue: 0.72, alpha: 1).cgColor
        l.shadowOpacity = 0.35
        l.shadowRadius = 12
        l.shadowOffset = .zero
        sheen.colors = [NSColor(srgbRed: 0.15, green: 0.06, blue: 0.19, alpha: 1).cgColor,
                        NSColor(srgbRed: 0.075, green: 0.035, blue: 0.10, alpha: 0).cgColor]
        sheen.startPoint = CGPoint(x: 0.5, y: 1)
        sheen.endPoint = CGPoint(x: 0.5, y: 0.45)
        sheen.cornerRadius = 18
        sheen.cornerCurve = .continuous
        l.addSublayer(sheen)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sheen.frame = bounds
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: 18, cornerHeight: 18, transform: nil)
        CATransaction.commit()
    }
}
