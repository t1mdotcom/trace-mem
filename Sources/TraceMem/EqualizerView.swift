import AppKit
import CoreImage
import QuartzCore

/// Retro LED equalizer: narrow bars of stacked magenta segments with a soft glow, a separate peak segment per bar
/// that holds and then falls, and a faint blurred mirror image below the baseline.
/// Core Animation only: per frame each bar changes at most its `instanceCount` and one peak position; the GPU does
/// the rest. Reusable for the recording HUD and the meeting panel (one view per channel).
/// V27: the display link runs only between `start` and the end of the fall-off after `stop`.
@MainActor
final class EqualizerView: NSView {
    struct RGB: Sendable {
        var r: CGFloat, g: CGFloat, b: CGFloat
        func color(_ alpha: CGFloat = 1) -> CGColor { CGColor(red: r, green: g, blue: b, alpha: alpha) }
    }

    struct Style: Sendable {
        var bandCount = 36
        var segments = 12
        var barWidth: CGFloat = 7
        var barGap: CGFloat = 4
        var segmentHeight: CGFloat = 2.6
        var segmentGap: CGFloat = 1.3
        var reflectionHeight: CGFloat = 16
        /// LED color at the bottom and top segment (interpolated per segment), the peak segment and unlit segments.
        var bottom = RGB(r: 1, g: 0.12, b: 0.76)
        var top = RGB(r: 1, g: 0.52, b: 0.95)
        var peak = RGB(r: 1, g: 0.85, b: 0.98)
        var unlitAlpha: CGFloat = 0.11
        /// Display link rate while animating (Reduce Motion: 4–10 fps regardless).
        var maxFPS: Float = 60

        var barsHeight: CGFloat { CGFloat(segments) * (segmentHeight + segmentGap) - segmentGap }
        var width: CGFloat { CGFloat(bandCount) * (barWidth + barGap) - barGap }

        static let hud = Style()
        /// Narrow strip per source in the meeting panel (Ich / Andere).
        static let meeting = Style(bandCount: 32, segments: 8, barWidth: 6, barGap: 3, segmentHeight: 2.4, segmentGap: 1.2,
                                   reflectionHeight: 7, maxFPS: 30) // two strips for an hour: half the frames
    }

    let style: Style
    private let content = CALayer()
    /// Lit bars and peak segments; `reflection` holds the same set mirrored, faded and blurred.
    private struct BarSet {
        let layer = CALayer()
        var columns: [CAReplicatorLayer] = []
        var peaks: [CALayer] = []
    }
    private var bars = BarSet()
    private var reflection = BarSet()
    private var lit: [Int]
    private var peakAt: [Int]
    private var ballistics: MeterBallistics
    private var link: CADisplayLink?
    private var source: (@MainActor (Double) -> [Float])?
    private var lastTimestamp: Double?
    private var settling = false
    private var reduceMotion = false

    init(style: Style = .hud) {
        self.style = style
        lit = [Int](repeating: 0, count: style.bandCount)
        peakAt = lit
        ballistics = MeterBallistics(count: style.bandCount)
        super.init(frame: NSRect(x: 0, y: 0, width: style.width, height: style.barsHeight + style.reflectionHeight))
        wantsLayer = true
        layerUsesCoreImageFilters = true // blurred reflection
        buildLayers()
        render()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: style.width, height: style.barsHeight + style.reflectionHeight)
    }

    override func isAccessibilityElement() -> Bool { false } // decorative; the HUD announces states (O10)

    override func layout() {
        super.layout()
        let size = intrinsicContentSize
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.frame = CGRect(x: ((bounds.width - size.width) / 2).rounded(), y: ((bounds.height - size.height) / 2).rounded(),
                               width: size.width, height: size.height)
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stopLink() }
    }

    // MARK: control

    /// Animates from `source` (band levels 0…1 at a monotonic time in seconds). Reduce Motion: a few updates
    /// per second, no smoothing, no falling peaks.
    func start(reduceMotion: Bool, source: @escaping @MainActor (Double) -> [Float]) {
        self.source = source
        self.reduceMotion = reduceMotion
        settling = false
        lastTimestamp = nil
        link?.invalidate()
        let l = displayLink(target: self, selector: #selector(tick(_:)))
        l.preferredFrameRateRange = reduceMotion
            ? CAFrameRateRange(minimum: 4, maximum: 10, preferred: 8)
            : CAFrameRateRange(minimum: min(30, style.maxFPS), maximum: style.maxFPS, preferred: style.maxFPS)
        l.add(to: .main, forMode: .common)
        link = l
    }

    /// No more input: bars fall to rest, then the display link stops. Reduce Motion: rest at once.
    func stop() {
        source = nil
        guard link != nil else { return }
        if reduceMotion {
            ballistics.snap(to: [])
            render()
            stopLink()
        } else {
            settling = true
        }
    }

    /// Rest state immediately, no display link (panel hidden or about to show).
    func reset() {
        stopLink()
        source = nil
        ballistics = MeterBallistics(count: style.bandCount)
        render()
    }

    /// Static levels without animation (screenshots, previews).
    func show(levels: [Float], peaks: [Float]? = nil) {
        stopLink()
        ballistics.snap(to: levels)
        render(peaks: peaks)
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
        settling = false
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt = lastTimestamp.map { min(0.1, max(0, now - $0)) } ?? 1.0 / 60
        lastTimestamp = now
        let target = source?(now) ?? []
        if reduceMotion { ballistics.snap(to: target) } else { ballistics.step(toward: target, dt: dt) }
        render()
        if settling, ballistics.isAtRest { stopLink() }
    }

    // MARK: layers

    private func buildLayers() {
        let s = style
        let pitchX = s.barWidth + s.barGap
        let pitchY = s.segmentHeight + s.segmentGap
        let height = s.barsHeight + s.reflectionHeight
        layer!.addSublayer(content)
        content.frame = CGRect(x: 0, y: 0, width: s.width, height: height)

        let barsFrame = CGRect(x: 0, y: s.reflectionHeight, width: s.width, height: s.barsHeight)
        // unlit LEDs: one segment replicated into a column, the column into a row
        let row = CAReplicatorLayer()
        row.frame = barsFrame
        row.instanceCount = s.bandCount
        row.instanceTransform = CATransform3DMakeTranslation(pitchX, 0, 0)
        let column = CAReplicatorLayer()
        column.frame = CGRect(x: 0, y: 0, width: s.barWidth, height: s.barsHeight)
        column.instanceCount = s.segments
        column.instanceTransform = CATransform3DMakeTranslation(0, pitchY, 0)
        column.addSublayer(segment(color: s.bottom.color(s.unlitAlpha)))
        row.addSublayer(column)
        content.addSublayer(row)

        fill(&bars, frame: barsFrame)
        bars.layer.shadowColor = s.bottom.color() // LED glow
        bars.layer.shadowOpacity = 0.85
        bars.layer.shadowRadius = 3
        bars.layer.shadowOffset = .zero
        content.addSublayer(bars.layer)

        // Reflection: same bars flipped in place (transform around the center), so their foot touches the
        // baseline from below. Fades from faint to nothing over the strip, softened by one blur on the group.
        fill(&reflection, frame: CGRect(x: 0, y: s.reflectionHeight - s.barsHeight, width: s.width, height: s.barsHeight))
        reflection.layer.transform = CATransform3DMakeScale(1, -1, 1)
        let fade = CAGradientLayer()
        fade.frame = reflection.layer.bounds
        fade.colors = [CGColor(gray: 0, alpha: 0.45), CGColor(gray: 0, alpha: 0)]
        fade.startPoint = CGPoint(x: 0.5, y: 0)
        fade.endPoint = CGPoint(x: 0.5, y: s.reflectionHeight / s.barsHeight)
        reflection.layer.mask = fade
        if let blur = CIFilter(name: "CIGaussianBlur", parameters: [kCIInputRadiusKey: 1.2]) { reflection.layer.filters = [blur] }
        content.addSublayer(reflection.layer)
    }

    /// One lit column (replicated segment, color stepping from `bottom` to `top`) and one peak segment per band.
    private func fill(_ set: inout BarSet, frame: CGRect) {
        let s = style
        let pitchX = s.barWidth + s.barGap
        let pitchY = s.segmentHeight + s.segmentGap
        let steps = CGFloat(max(1, s.segments - 1))
        set.layer.frame = frame
        for i in 0..<s.bandCount {
            let c = CAReplicatorLayer()
            c.frame = CGRect(x: CGFloat(i) * pitchX, y: 0, width: s.barWidth, height: s.barsHeight)
            c.instanceTransform = CATransform3DMakeTranslation(0, pitchY, 0)
            c.instanceColor = s.bottom.color()
            c.instanceRedOffset = Float((s.top.r - s.bottom.r) / steps)
            c.instanceGreenOffset = Float((s.top.g - s.bottom.g) / steps)
            c.instanceBlueOffset = Float((s.top.b - s.bottom.b) / steps)
            c.instanceCount = 1
            c.addSublayer(segment(color: CGColor(gray: 1, alpha: 1)))
            set.layer.addSublayer(c)
            set.columns.append(c)

            let p = segment(color: s.peak.color())
            p.frame.origin.x = CGFloat(i) * pitchX
            set.layer.addSublayer(p)
            set.peaks.append(p)
        }
    }

    private func segment(color: CGColor) -> CALayer {
        let l = CALayer()
        l.frame = CGRect(x: 0, y: 0, width: style.barWidth, height: style.segmentHeight)
        l.backgroundColor = color
        l.cornerRadius = 0.8
        return l
    }

    private func render(peaks override: [Float]? = nil) {
        let n = style.segments
        let pitchY = style.segmentHeight + style.segmentGap
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in 0..<style.bandCount {
            let l = max(1, min(n, Int((ballistics.levels[i] * Float(n)).rounded()))) // rest: one low segment
            if l != lit[i] {
                bars.columns[i].instanceCount = l
                reflection.columns[i].instanceCount = l
                lit[i] = l
            }
            let peak = override.map { i < $0.count ? $0[i] : 0 } ?? ballistics.peaks[i]
            let p = max(l, min(n, Int((peak * Float(n)).rounded())))
            if p != peakAt[i] {
                for layer in [bars.peaks[i], reflection.peaks[i]] {
                    layer.frame.origin.y = CGFloat(p - 1) * pitchY
                    layer.isHidden = p <= 1
                }
                peakAt[i] = p
            }
        }
        CATransaction.commit()
    }
}
