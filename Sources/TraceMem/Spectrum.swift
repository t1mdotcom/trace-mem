import Accelerate

// Pure spectrum logic for the recording equalizer (V27). No AppKit, no AVFoundation; tested with synthetic signals.

/// Log-spaced frequency bands over the speech range, mapped onto FFT bins.
struct SpectrumBands: Equatable, Sendable {
    /// Bins per band (half-open). Never empty: a band narrower than one bin uses its nearest bin.
    let bins: [Range<Int>]
    /// Geometric center of each band in Hz.
    let centers: [Double]

    init(count: Int, fftSize: Int, sampleRate: Double, minHz: Double = 80, maxHz: Double = 8000) {
        precondition(count > 0 && fftSize >= 8)
        let binHz = sampleRate / Double(fftSize)
        let lastBin = fftSize / 2 - 1 // bin N/2 (Nyquist) is packed into bin 0 by vDSP; skip it and DC
        let top = min(maxHz, Double(lastBin) * binHz)
        let ratio = top / minHz
        let edges = (0...count).map { minHz * pow(ratio, Double($0) / Double(count)) }
        var bins: [Range<Int>] = []
        var centers: [Double] = []
        bins.reserveCapacity(count)
        centers.reserveCapacity(count)
        for i in 0..<count {
            let center = (edges[i] * edges[i + 1]).squareRoot()
            let lo = max(1, Int((edges[i] / binHz).rounded(.up)))
            let hi = min(lastBin, Int((edges[i + 1] / binHz).rounded(.up)) - 1)
            if lo <= hi {
                bins.append(lo..<(hi + 1))
            } else {
                let nearest = min(lastBin, max(1, Int((center / binHz).rounded())))
                bins.append(nearest..<(nearest + 1))
            }
            centers.append(center)
        }
        self.bins = bins
        self.centers = centers
    }
}

/// Mono samples → band levels 0…1. Hann window, real FFT (vDSP), peak power per band in dBFS,
/// tilted up with frequency (speech has less energy up high), mapped from `floorDb…ceilingDb`.
/// One frame per hop (half the FFT size), so frames come at a steady rate whatever the buffer size.
final class SpectrumAnalyzer {
    let fftSize: Int
    let sampleRate: Double
    let bands: SpectrumBands
    var hopSize: Int { fftSize / 2 }

    static let floorDb: Float = -72
    static let ceilingDb: Float = -18
    /// Added per octave above the lowest band, in dB.
    static let tiltDbPerOctave: Float = 3

    private let fft: vDSP.FFT<DSPSplitComplex>
    private let window: [Float]
    private let tilt: [Float]
    /// Last `fftSize` samples; the newest hop is filled from `fftSize - hopSize`.
    private var history: [Float]
    private var filled = 0
    private var windowed: [Float]
    private var real: [Float]
    private var imag: [Float]
    private var power: [Float]
    private(set) var levels: [Float]

    /// FFT size follows the sample rate: about 64 ms of audio (1024 at 16 kHz, 2048 at 48 kHz).
    init(bandCount: Int, sampleRate: Double, minHz: Double = 80, maxHz: Double = 8000) {
        let log2n = sampleRate > 24_000 ? 11 : 10
        fftSize = 1 << log2n
        self.sampleRate = sampleRate
        bands = SpectrumBands(count: bandCount, fftSize: fftSize, sampleRate: sampleRate, minHz: minHz, maxHz: maxHz)
        fft = vDSP.FFT(log2n: vDSP_Length(log2n), radix: .radix2, ofType: DSPSplitComplex.self)!
        window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: fftSize, isHalfWindow: false)
        let lowest = bands.centers[0]
        tilt = bands.centers.map { Self.tiltDbPerOctave * Float(log2($0 / lowest)) }
        history = [Float](repeating: 0, count: fftSize)
        windowed = [Float](repeating: 0, count: fftSize)
        real = [Float](repeating: 0, count: fftSize / 2)
        imag = [Float](repeating: 0, count: fftSize / 2)
        power = [Float](repeating: 0, count: fftSize / 2)
        levels = [Float](repeating: 0, count: bandCount)
    }

    /// Appends samples; calls `frame` with the band levels once per completed hop.
    func push(_ samples: UnsafeBufferPointer<Float>, frame: ([Float]) -> Void) {
        let hop = hopSize
        var i = 0
        while i < samples.count {
            let n = min(hop - filled, samples.count - i)
            history.withUnsafeMutableBufferPointer { h in
                let dst = h.baseAddress! + (fftSize - hop + filled)
                dst.update(from: samples.baseAddress! + i, count: n)
            }
            filled += n
            i += n
            if filled == hop {
                analyze()
                frame(levels)
                history.withUnsafeMutableBufferPointer { h in
                    let base = h.baseAddress!
                    base.update(from: base + hop, count: fftSize - hop)
                }
                filled = 0
            }
        }
    }

    private func analyze() {
        vDSP.multiply(history, window, result: &windowed)
        let half = fftSize / 2
        real.withUnsafeMutableBufferPointer { re in
            imag.withUnsafeMutableBufferPointer { im in
                var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                windowed.withUnsafeBufferPointer { w in
                    w.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                    }
                }
                fft.forward(input: split, output: &split)
                power.withUnsafeMutableBufferPointer { p in
                    vDSP_zvmags(&split, 1, p.baseAddress!, 1, vDSP_Length(half))
                }
            }
        }
        // vDSP's forward FFT is 2× the textbook DFT; Hann's coherent gain is 0.5 → sine amplitude A = 2·|X| / N.
        let scale = 2 / Float(fftSize)
        let range = Self.ceilingDb - Self.floorDb
        for (b, bins) in bands.bins.enumerated() {
            var peak: Float = 0
            for k in bins where power[k] > peak { peak = power[k] }
            let amplitude = peak.squareRoot() * scale
            let db = 20 * log10(max(amplitude, 1e-9)) + tilt[b]
            levels[b] = min(1, max(0, (db - Self.floorDb) / range))
        }
    }
}

/// Hands out queued band frames at their real-time rate: one per hop of the producing analyzer. Audio arrives in
/// chunks (tens to hundreds of ms); the display consumes one frame per hop, so bars move smoothly. Pure value; the
/// owner decides the isolation (`SpectrumFeed` on the main actor, `MeetingMeter` behind a lock).
struct SpectrumPacer: Sendable {
    let bandCount: Int
    /// Older frames beyond this are dropped so the display never lags behind the voice by much.
    static let maxQueued = 6
    /// Seconds of audio per frame (analyzer hop).
    var hopDuration = 0.032
    private var queue: [[Float]] = []
    private var current: [Float]
    private var clock: Double?

    init(bandCount: Int) {
        self.bandCount = bandCount
        current = [Float](repeating: 0, count: bandCount)
    }

    /// New recording: forget queued frames and the previous level.
    mutating func reset() {
        queue.removeAll(keepingCapacity: true)
        current = [Float](repeating: 0, count: bandCount)
        clock = nil
    }

    mutating func push(_ frame: [Float]) {
        queue.append(frame)
        if queue.count > Self.maxQueued { queue.removeFirst(queue.count - Self.maxQueued) }
    }

    /// Levels to show at `now` (monotonic seconds). No new audio for a few hops → silence, so the bars fall.
    mutating func levels(at now: Double) -> [Float] {
        let hop = hopDuration
        guard let last = clock else {
            if !queue.isEmpty { current = queue.removeFirst(); clock = now }
            return current
        }
        let due = Int((now - last) / hop)
        guard due > 0 else { return current }
        if queue.isEmpty {
            if now - last > 3 * hop { current = [Float](repeating: 0, count: bandCount); clock = nil }
            return current
        }
        let take = min(due, queue.count)
        current = queue[take - 1]
        queue.removeFirst(take)
        clock = take == due ? last + Double(due) * hop : now
        return current
    }
}

/// Band frames from incoming audio, handed out at their real-time rate (V27).
/// Main actor: written by the dictation input pump, read by the equalizer's display link.
@MainActor
final class SpectrumFeed {
    let bandCount: Int
    static let maxQueued = SpectrumPacer.maxQueued
    private var analyzer: SpectrumAnalyzer?
    private var pacer: SpectrumPacer
    private var scratch: [Float] = []

    init(bandCount: Int) {
        self.bandCount = bandCount
        pacer = SpectrumPacer(bandCount: bandCount)
    }

    /// New recording: forget queued frames and the previous level.
    func reset() { pacer.reset() }

    func ingest(_ samples: UnsafeBufferPointer<Float>, sampleRate: Double) {
        if analyzer?.sampleRate != sampleRate {
            let a = SpectrumAnalyzer(bandCount: bandCount, sampleRate: sampleRate)
            analyzer = a
            pacer.hopDuration = Double(a.hopSize) / sampleRate
        }
        analyzer!.push(samples) { pacer.push($0) }
    }

    /// Copies every `stride`-th sample into a reused buffer first (interleaved or integer input).
    func ingest(count: Int, sampleRate: Double, fill: (UnsafeMutableBufferPointer<Float>) -> Void) {
        if scratch.count < count { scratch = [Float](repeating: 0, count: count) }
        scratch.withUnsafeMutableBufferPointer { buf in
            let slice = UnsafeMutableBufferPointer(rebasing: buf[0..<count])
            fill(slice)
            ingest(UnsafeBufferPointer(slice), sampleRate: sampleRate)
        }
    }

    func levels(at now: Double) -> [Float] { pacer.levels(at: now) }
}

/// Meter ballistics per band: fast attack, slower release, peak hold that then falls at a fixed rate.
struct MeterBallistics: Sendable {
    /// Time constants in seconds.
    var attack = 0.025
    var release = 0.22
    /// How long a peak stays before it falls, and how fast it falls (full scale per second).
    var peakHold = 0.5
    var peakFall: Float = 1.1

    private(set) var levels: [Float]
    private(set) var peaks: [Float]
    private var held: [Double]

    init(count: Int) {
        levels = [Float](repeating: 0, count: count)
        peaks = levels
        held = [Double](repeating: 0, count: count)
    }

    var isAtRest: Bool { !levels.contains { $0 > 0.005 } && !peaks.contains { $0 > 0.005 } }

    mutating func step(toward target: [Float], dt: Double) {
        let up = Float(1 - exp(-dt / attack))
        let down = Float(1 - exp(-dt / release))
        for i in levels.indices {
            let t = i < target.count ? target[i] : 0
            levels[i] += (t - levels[i]) * (t > levels[i] ? up : down)
            if levels[i] >= peaks[i] {
                peaks[i] = levels[i]
                held[i] = 0
            } else {
                held[i] += dt
                if held[i] > peakHold { peaks[i] = max(levels[i], peaks[i] - peakFall * Float(dt)) }
            }
        }
    }

    /// Reduce Motion: show the level as is, no smoothing, no falling peaks.
    mutating func snap(to target: [Float]) {
        for i in levels.indices {
            levels[i] = i < target.count ? target[i] : 0
            peaks[i] = levels[i]
            held[i] = 0
        }
    }
}
