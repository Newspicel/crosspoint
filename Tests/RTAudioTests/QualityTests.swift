import Foundation
import RTAudio
import Testing

// How good the audio is that comes out of a route: unchanged where source
// and sink run in step, and clean where it has to be resampled.

private func write(_ source: OpaquePointer, _ samples: [Float]) {
    samples.withUnsafeBufferPointer { buffer in
        let base = buffer.baseAddress!
        cp_source_write(source, base, 2, base + 1, 2, UInt32(samples.count / 2))
    }
}

private func render(_ sink: OpaquePointer, frames: Int) -> [Float] {
    var out = [Float](repeating: 0, count: frames * 2)
    out.withUnsafeMutableBufferPointer { buffer in
        let base = buffer.baseAddress!
        cp_sink_render(sink, base, 2, base + 1, 2, UInt32(frames))
    }
    return out
}

private final class Rig {
    let source = cp_source_create()!
    let sink = cp_sink_create()!
    let route: OpaquePointer

    init(sourceRate: Double = 48_000, sinkRate: Double = 48_000, target: UInt32 = 1024) {
        route = cp_route_create(sourceRate, sinkRate, target)!
        cp_source_attach(source, route)
        cp_sink_attach(sink, route)
    }

    deinit {
        cp_source_destroy(source)
        cp_sink_destroy(sink)
        cp_route_destroy(route)
    }
}

/// Reproducible noise in -0.5...0.5, different on the two channels.
private struct Noise {
    private var state: UInt64 = 0x9E37_79B9_7F4A_7C15

    mutating func frames(_ count: Int) -> [Float] {
        (0..<count * 2).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float(Int32(truncatingIfNeeded: state >> 33)) / Float(Int32.max) * 0.5
        }
    }
}

/// A tone written in step with what the sink consumes.
private struct Tone {
    var frequency: Double
    var rate: Double
    var amplitude = 0.5
    private var position = 0

    init(frequency: Double, rate: Double) {
        self.frequency = frequency
        self.rate = rate
    }

    mutating func frames(_ count: Int) -> [Float] {
        var out = [Float](repeating: 0, count: count * 2)
        for i in 0..<count {
            let value = Float(amplitude * sin(2 * .pi * frequency * Double(position + i) / rate))
            out[i * 2] = value
            out[i * 2 + 1] = value
        }
        position += count
        return out
    }
}

/// Fits a sine to the signal and returns how far everything else is below
/// it, in dB, together with the fitted amplitude. The frequency is searched
/// for around the expected one: a route that follows a clock plays a few
/// parts per billion off, which is no distortion.
private func purity(of signal: [Float], frequency: Double, rate: Double) -> (snr: Double, amplitude: Double) {
    func fit(_ frequency: Double) -> (residual: Double, total: Double, amplitude: Double) {
        let omega = 2 * Double.pi * frequency / rate
        var ss = 0.0, cc = 0.0, sc = 0.0, xs = 0.0, xc = 0.0
        for (n, value) in signal.enumerated() {
            let s = sin(omega * Double(n)), c = cos(omega * Double(n)), x = Double(value)
            ss += s * s; cc += c * c; sc += s * c; xs += x * s; xc += x * c
        }
        let determinant = ss * cc - sc * sc
        let a = (xs * cc - xc * sc) / determinant
        let b = (xc * ss - xs * sc) / determinant
        var residual = 0.0, total = 0.0
        for (n, value) in signal.enumerated() {
            let fitted = a * sin(omega * Double(n)) + b * cos(omega * Double(n))
            residual += (Double(value) - fitted) * (Double(value) - fitted)
            total += fitted * fitted
        }
        return (residual, total, sqrt(a * a + b * b))
    }
    // Golden-section search within 20 ppm of the expected frequency.
    var low = frequency * (1 - 2e-5), high = frequency * (1 + 2e-5)
    let ratio = (sqrt(5.0) - 1) / 2
    for _ in 0..<60 {
        let first = high - (high - low) * ratio, second = low + (high - low) * ratio
        if fit(first).residual < fit(second).residual { high = second } else { low = first }
    }
    let best = fit((low + high) / 2)
    return (10 * log10(best.total / max(best.residual, 1e-300)), best.amplitude)
}

/// Runs a tone through a rate conversion and returns the left channel of a
/// stretch from well after the start.
private func convert(frequency: Double, from sourceRate: Double, to sinkRate: Double) -> [Float] {
    let rig = Rig(sourceRate: sourceRate, sinkRate: sinkRate, target: 2048)
    var tone = Tone(frequency: frequency, rate: sourceRate)
    var output: [Float] = []
    // A hundredth of a second per block on both sides keeps them in step.
    let sourceBlock = Int(sourceRate / 100), sinkBlock = Int(sinkRate / 100)
    for _ in 0..<300 {
        write(rig.source, tone.frames(sourceBlock))
        output += render(rig.sink, frames: sinkBlock)
    }
    #expect(cp_route_underruns(rig.route) == 0)
    let left = stride(from: 0, to: output.count, by: 2).map { output[$0] }
    return Array(left.suffix(Int(sinkRate)).prefix(8192))
}

@Suite struct QualityTests {
    // MARK: Unchanged where nothing has to change

    @Test func aRouteInStepWithItsSinkPassesEverySampleUnchanged() {
        let rig = Rig(target: 1024)
        var noise = Noise()
        var input: [Float] = [], output: [Float] = []
        for _ in 0..<400 {
            let chunk = noise.frames(480)
            input += chunk
            write(rig.source, chunk)
            output += render(rig.sink, frames: 480)
        }
        #expect(cp_route_is_exact(rig.route) == 1)
        #expect(cp_route_underruns(rig.route) == 0)
        // After the fade-in of the first block the output is the input, late.
        let probe = Array(output[40_000..<40_064])
        let offset = (0..<40_000).first { Array(input[$0..<($0 + 64)]) == probe }
        #expect(offset != nil)
        if let offset {
            let count = output.count - 40_000
            let same = (0..<count).allSatisfy { output[40_000 + $0].bitPattern == input[offset + $0].bitPattern }
            #expect(same, "every sample must be bit-identical")
        }
    }

    @Test func unevenBlockSizesOnTheSameClockStayUnchanged() {
        // Source delivers 512 at a time, sink asks for 480: same clock, but
        // the fill wanders up and down by a block.
        let rig = Rig(target: 512 + 480 + 240)
        var noise = Noise()
        var input: [Float] = [], output: [Float] = []
        var owed = 0
        for _ in 0..<3000 {
            owed += 480
            while owed >= 512 {
                let chunk = noise.frames(512)
                input += chunk
                write(rig.source, chunk)
                owed -= 512
            }
            output += render(rig.sink, frames: 480)
        }
        #expect(cp_route_is_exact(rig.route) == 1)
        #expect(cp_route_lock_losses(rig.route) == 0)
        #expect(cp_route_underruns(rig.route) == 0)
        let start = output.count - 200_000
        let probe = Array(output[start..<(start + 64)])
        let offset = (0..<(input.count - 64)).first { Array(input[$0..<($0 + 64)]) == probe }
        #expect(offset != nil)
        if let offset {
            let same = (0..<(output.count - start)).allSatisfy {
                output[start + $0].bitPattern == input[offset + $0].bitPattern
            }
            #expect(same, "every sample must be bit-identical")
        }
    }

    // MARK: Clean where it has to be resampled

    @Test(arguments: [1000.0, 10_000, 19_000])
    func upsampling44kTo48kIsClean(frequency: Double) {
        let result = purity(of: convert(frequency: frequency, from: 44_100, to: 48_000),
                            frequency: frequency, rate: 48_000)
        #expect(result.snr > 100, "\(frequency) Hz: \(result.snr) dB")
        #expect(abs(result.amplitude - 0.5) < 0.0005, "\(frequency) Hz: level \(result.amplitude)")
    }

    @Test(arguments: [1000.0, 10_000, 19_000])
    func downsampling48kTo44kIsClean(frequency: Double) {
        let result = purity(of: convert(frequency: frequency, from: 48_000, to: 44_100),
                            frequency: frequency, rate: 44_100)
        #expect(result.snr > 100, "\(frequency) Hz: \(result.snr) dB")
        #expect(abs(result.amplitude - 0.5) < 0.0005, "\(frequency) Hz: level \(result.amplitude)")
    }

    @Test func halvingTheRateKeepsTheBandAndRemovesWhatCannotBePlayed() {
        let kept = purity(of: convert(frequency: 15_000, from: 96_000, to: 48_000), frequency: 15_000, rate: 48_000)
        #expect(kept.snr > 100, "15 kHz: \(kept.snr) dB")
        #expect(abs(kept.amplitude - 0.5) < 0.0005)
        // 30 kHz cannot exist at 48 kHz. Left in, it would fold down to 18 kHz.
        let folded = convert(frequency: 30_000, from: 96_000, to: 48_000)
        let peak = folded.map { abs($0) }.max() ?? 0
        #expect(20 * log10(Double(peak) / 0.5) < -100, "leftover at \(20 * log10(Double(peak) / 0.5)) dB")
    }

    // MARK: Clocks that drift apart

    @Test func driftingClocksAreFollowedWithoutAClick() {
        // The source runs 200 ppm fast. The route starts out copying, has to
        // give that up when the fill has drifted, and must do so seamlessly.
        let rig = Rig(target: 1024)
        var tone = Tone(frequency: 100, rate: 48_000)
        var output: [Float] = []
        var owed = 0.0
        for _ in 0..<(100 * 240) {
            owed += 480 * 1.0002
            let frames = Int(owed)
            owed -= Double(frames)
            write(rig.source, tone.frames(frames))
            output += render(rig.sink, frames: 480)
        }
        #expect(cp_route_underruns(rig.route) == 0)
        #expect(cp_route_lock_losses(rig.route) >= 1)
        // A 100 Hz sine bends by at most A·ω² from one sample to the next; a
        // click of any size shows up as a larger bend.
        let left = stride(from: 0, to: output.count, by: 2).map { Double(output[$0]) }
        let omega = 2 * Double.pi * 100 / 48_000 * 1.002
        let limit = 0.5 * omega * omega * 1.02 + 2e-7
        var worst = 0.0
        for n in 4802..<(left.count - 1) {
            worst = max(worst, abs(left[n + 1] - 2 * left[n] + left[n - 1]))
        }
        #expect(worst < limit, "largest bend \(worst), a clean sine stays under \(limit)")
    }

    @Test(arguments: [1.0008, 0.9992])
    func strongDriftWithUnevenBlocksNeverRunsDry(ratio: Double) {
        // 800 ppm apart, which is more than real devices manage, with block
        // sizes that do not match either.
        let rig = Rig(target: 512 + 480 + 240)
        var tone = Tone(frequency: 100, rate: 48_000)
        var owed = 0.0
        var highest: UInt32 = 0
        for block in 0..<(100 * 180) {
            owed += 480 * ratio
            while owed >= 512 {
                write(rig.source, tone.frames(512))
                owed -= 512
            }
            _ = render(rig.sink, frames: 480)
            if block > 200 {
                highest = max(highest, cp_route_fill(rig.route))
            }
        }
        #expect(cp_route_underruns(rig.route) == 0)
        #expect(highest < 2 * (512 + 480 + 240), "fill went up to \(highest)")
    }

    @Test func resamplingIsCheap() {
        // A route that has to resample, timed over a minute of audio.
        let rig = Rig(sourceRate: 44_100, sinkRate: 48_000, target: 2048)
        var tone = Tone(frequency: 1000, rate: 44_100)
        let blocks = (0..<6000).map { _ in tone.frames(441) }
        var out = [Float](repeating: 0, count: 480 * 2)
        let started = DispatchTime.now().uptimeNanoseconds
        for block in blocks {
            write(rig.source, block)
            out.withUnsafeMutableBufferPointer { buffer in
                buffer.update(repeating: 0)
                cp_sink_render(rig.sink, buffer.baseAddress, 2, buffer.baseAddress! + 1, 2, 480)
            }
        }
        let seconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
        #expect(seconds < 60 * 0.02, "more than 2 % of a core")
    }

    @Test func aRouteGoesBackToCopyingOnceTheClocksAgree() {
        let rig = Rig(target: 1024)
        var noise = Noise()
        var owed = 0.0
        // Half a minute of drift, long enough to give up copying.
        for _ in 0..<3000 {
            owed += 480 * 1.0005
            let frames = Int(owed)
            owed -= Double(frames)
            write(rig.source, noise.frames(frames))
            _ = render(rig.sink, frames: 480)
        }
        #expect(cp_route_lock_losses(rig.route) >= 1)
        // Then two minutes in step.
        var input: [Float] = [], output: [Float] = []
        for _ in 0..<12_000 {
            let chunk = noise.frames(480)
            input += chunk
            write(rig.source, chunk)
            output += render(rig.sink, frames: 480)
        }
        #expect(cp_route_is_exact(rig.route) == 1)
        #expect(cp_route_underruns(rig.route) == 0)
        let start = output.count - 96_000
        let probe = Array(output[start..<(start + 64)])
        let offset = ((input.count - 300_000)..<(input.count - 64)).first { Array(input[$0..<($0 + 64)]) == probe }
        #expect(offset != nil)
        if let offset {
            let same = (0..<(output.count - start)).allSatisfy {
                output[start + $0].bitPattern == input[offset + $0].bitPattern
            }
            #expect(same, "every sample must be bit-identical again")
        }
    }
}
