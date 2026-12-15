import Foundation
import Testing
@testable import TraceMem

// V27: band layout, analyzer, feed pacing and meter ballistics, with synthetic signals only.

private func sine(_ hz: Double, amplitude: Float = 0.5, count: Int, sampleRate: Double) -> [Float] {
    (0..<count).map { amplitude * Float(sin(2 * .pi * hz * Double($0) / sampleRate)) }
}

/// Runs `samples` through a fresh analyzer and returns the last frame.
private func lastFrame(_ samples: [Float], bands: Int = 36, sampleRate: Double) -> [Float] {
    let a = SpectrumAnalyzer(bandCount: bands, sampleRate: sampleRate)
    var last: [Float] = []
    samples.withUnsafeBufferPointer { a.push($0) { last = $0 } }
    return last
}

@Test(arguments: [16_000.0, 48_000.0])
func bandsCoverSpeechRangeLogarithmically(sampleRate: Double) {
    let fftSize = sampleRate > 24_000 ? 2048 : 1024
    let b = SpectrumBands(count: 36, fftSize: fftSize, sampleRate: sampleRate)
    let binHz = sampleRate / Double(fftSize)
    #expect(b.bins.count == 36)
    #expect(b.bins.allSatisfy { !$0.isEmpty && $0.lowerBound >= 1 && $0.upperBound <= fftSize / 2 })
    #expect(zip(b.bins, b.bins.dropFirst()).allSatisfy { $0.lowerBound <= $1.lowerBound }) // never runs backwards
    #expect(Double(b.bins[0].lowerBound) * binHz < 100) // starts near 80 Hz
    #expect(Double(b.bins[35].upperBound) * binHz <= 8_100) // ends at 8 kHz or Nyquist
    #expect(Double(b.bins[35].upperBound) * binHz > 7_000)
    // log spacing: equal ratio between neighbouring centers
    let ratios = zip(b.centers, b.centers.dropFirst()).map { $1 / $0 }
    #expect(ratios.allSatisfy { abs($0 - ratios[0]) < 1e-9 })
}

@Test func silenceGivesZeroLevels() {
    let frame = lastFrame([Float](repeating: 0, count: 4096), sampleRate: 16_000)
    #expect(frame.count == 36)
    #expect(frame.allSatisfy { $0 == 0 })
}

@Test(arguments: [250.0, 1_000.0, 4_000.0])
func sinePeaksInItsBand(hz: Double) {
    let sampleRate = 16_000.0
    let frame = lastFrame(sine(hz, count: 8192, sampleRate: sampleRate), sampleRate: sampleRate)
    let bands = SpectrumBands(count: 36, fftSize: 1024, sampleRate: sampleRate)
    let loudest = frame.indices.max { frame[$0] < frame[$1] }!
    let expected = bands.centers.indices.min { abs(log2(bands.centers[$0] / hz)) < abs(log2(bands.centers[$1] / hz)) }!
    #expect(abs(loudest - expected) <= 1)
    #expect(frame[loudest] > 0.8) // −6 dBFS sine fills the bar
    // two octaves away the band stays dark
    let far = bands.centers.indices.filter { abs(log2(bands.centers[$0] / hz)) > 2 }
    #expect(far.allSatisfy { frame[$0] < 0.2 })
}

@Test func quieterSignalGivesLowerLevel() {
    // −40 vs −60 dBFS: both inside the mapped range, 20 dB apart ≈ 0.37 of full scale
    let louder = lastFrame(sine(1_000, amplitude: 0.01, count: 8192, sampleRate: 16_000), sampleRate: 16_000)
    let quieter = lastFrame(sine(1_000, amplitude: 0.001, count: 8192, sampleRate: 16_000), sampleRate: 16_000)
    let band = louder.indices.max { louder[$0] < louder[$1] }!
    #expect(louder[band] < 1)
    #expect(quieter[band] > 0 && quieter[band] < louder[band] - 0.3)
}

@Test func analyzerEmitsOneFramePerHopWhateverTheChunking() {
    let a = SpectrumAnalyzer(bandCount: 8, sampleRate: 16_000)
    var frames = 0
    let samples = sine(500, count: 4800, sampleRate: 16_000)
    // 4800 samples in odd chunks = 9 hops of 512
    var i = 0
    for chunk in [100, 1_000, 37, 3_000, 663] {
        samples[i..<(i + chunk)].withUnsafeBufferPointer { a.push($0) { _ in frames += 1 } }
        i += chunk
    }
    #expect(frames == 4800 / a.hopSize)
}

@MainActor @Test func feedPacesFramesAtTheirRealTimeRate() {
    let feed = SpectrumFeed(bandCount: 8)
    let sampleRate = 16_000.0
    let hop = 512.0 / sampleRate
    // one 100 ms chunk of a tone = 3 hops; the display must not consume them all on the first tick
    let chunk = sine(500, count: 1_600, sampleRate: sampleRate)
    chunk.withUnsafeBufferPointer { feed.ingest($0, sampleRate: sampleRate) }
    let first = feed.levels(at: 10)
    #expect(first.contains { $0 > 0 })
    #expect(feed.levels(at: 10 + hop * 0.5) == first) // same frame until the next hop is due
    _ = feed.levels(at: 10 + hop * 1.01)
    _ = feed.levels(at: 10 + hop * 2.01)
    // queue empty; after a few silent hops the bars fall to zero
    #expect(feed.levels(at: 10 + hop * 2.5).contains { $0 > 0 })
    #expect(feed.levels(at: 10 + hop * 6).allSatisfy { $0 == 0 })
}

@MainActor @Test func feedDropsBacklogBeyondLatencyCap() {
    let feed = SpectrumFeed(bandCount: 8)
    let samples = sine(500, count: 512 * 20, sampleRate: 16_000)
    samples.withUnsafeBufferPointer { feed.ingest($0, sampleRate: 16_000) }
    // 20 hops arrived at once; at most `maxQueued` stay, so the display catches up after that many hops
    _ = feed.levels(at: 0)
    let hop = 512.0 / 16_000
    #expect(feed.levels(at: hop * Double(SpectrumFeed.maxQueued - 1) + hop * 0.01).contains { $0 > 0 })
    #expect(feed.levels(at: hop * Double(SpectrumFeed.maxQueued + 4)).allSatisfy { $0 == 0 })
}

@MainActor @Test func feedResetForgetsOldAudio() {
    let feed = SpectrumFeed(bandCount: 8)
    sine(500, count: 4_096, sampleRate: 16_000).withUnsafeBufferPointer { feed.ingest($0, sampleRate: 16_000) }
    feed.reset()
    #expect(feed.levels(at: 1).allSatisfy { $0 == 0 })
}

@Test func ballisticsRiseFastFallSlow() {
    var m = MeterBallistics(count: 1)
    m.step(toward: [1], dt: 0.05)
    let afterAttack = m.levels[0]
    #expect(afterAttack > 0.8) // 50 ms ≫ 25 ms attack
    m.step(toward: [0], dt: 0.05)
    #expect(m.levels[0] > afterAttack * 0.7) // 50 ms ≪ 220 ms release
}

@Test func peakHoldsThenFallsButNeverBelowLevel() {
    var m = MeterBallistics(count: 1)
    m.step(toward: [1], dt: 0.2)
    let top = m.peaks[0]
    for _ in 0..<4 { m.step(toward: [0], dt: 0.1) } // 0.4 s < hold
    #expect(m.peaks[0] == top)
    for _ in 0..<3 { m.step(toward: [0], dt: 0.1) } // past hold: falling
    #expect(m.peaks[0] < top)
    #expect(m.peaks[0] >= m.levels[0])
    for _ in 0..<40 { m.step(toward: [0], dt: 0.1) }
    #expect(m.isAtRest)
}

@Test func snapShowsLevelsAsIs() { // Reduce Motion
    var m = MeterBallistics(count: 3)
    m.snap(to: [0.2, 0.9])
    #expect(m.levels == [0.2, 0.9, 0])
    #expect(m.peaks == m.levels)
}
