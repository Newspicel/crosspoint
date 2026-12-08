import Foundation
import RTAudio
import Testing

// The cushion (`target`) always has to be larger than one block, exactly as
// in the app, where it is sized from the IO buffers of both devices.

/// Writes `frames` of interleaved stereo into a source.
private func write(_ source: OpaquePointer, _ samples: [Float]) {
    samples.withUnsafeBufferPointer { buffer in
        let base = buffer.baseAddress!
        cp_source_write(source, base, 2, base + 1, 2, UInt32(samples.count / 2))
    }
}

/// Renders `frames` from a sink into a fresh interleaved stereo buffer.
private func render(_ sink: OpaquePointer, frames: Int) -> [Float] {
    var out = [Float](repeating: 0, count: frames * 2)
    out.withUnsafeMutableBufferPointer { buffer in
        let base = buffer.baseAddress!
        cp_sink_render(sink, base, 2, base + 1, 2, UInt32(frames))
    }
    return out
}

private func sine(frequency: Double, rate: Double, start: Int, frames: Int, amplitude: Float = 0.5) -> [Float] {
    var out = [Float](repeating: 0, count: frames * 2)
    for i in 0..<frames {
        let value = amplitude * Float(sin(2 * .pi * frequency * Double(start + i) / rate))
        out[i * 2] = value
        out[i * 2 + 1] = value
    }
    return out
}

private final class Rig {
    let source = cp_source_create()!
    let sink = cp_sink_create()!
    let route: OpaquePointer

    init(sourceRate: Double = 48_000, sinkRate: Double = 48_000, target: UInt32 = 512) {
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

@Suite struct EngineTests {
    @Test func sameRatePassesAudioThroughUnchanged() {
        let rig = Rig(target: 512)
        var input: [Float] = []
        var output: [Float] = []
        for block in 0..<40 {
            let chunk = (0..<256).flatMap { i -> [Float] in
                let n = Float(block * 256 + i)
                return [sinf(n * 0.01), cosf(n * 0.013)]
            }
            input += chunk
            write(rig.source, chunk)
            output += render(rig.sink, frames: 256)
        }
        // Find where audio starts; from there it must be the input delayed.
        let firstNonZero = output.firstIndex { $0 != 0 }
        #expect(firstNonZero != nil)
        let leftOut = stride(from: 0, to: output.count, by: 2).map { output[$0] }
        let leftIn = stride(from: 0, to: input.count, by: 2).map { input[$0] }
        // Locate the delay by matching a distinctive stretch.
        var delay: Int?
        for candidate in 0..<2048 where candidate + 2000 < leftOut.count {
            if (0..<200).allSatisfy({ abs(leftOut[candidate + 1500 + $0] - leftIn[1500 + $0]) < 1e-5 }) {
                delay = candidate
                break
            }
        }
        #expect(delay != nil)
        #expect(cp_route_underruns(rig.route) == 0)
    }

    @Test func silentUntilCushionIsBuilt() {
        let rig = Rig(target: 1024)
        write(rig.source, [Float](repeating: 0.7, count: 256 * 2))
        let out = render(rig.sink, frames: 256)
        #expect(out.allSatisfy { $0 == 0 })
    }

    @Test func resamples44kTo48kKeepingPitchAndLevel() {
        let rig = Rig(sourceRate: 44_100, sinkRate: 48_000, target: 1024)
        var output: [Float] = []
        var written = 0
        // Feed in step with consumption: 441 source frames per 480 sink frames.
        for _ in 0..<400 {
            write(rig.source, sine(frequency: 1000, rate: 44_100, start: written, frames: 441))
            written += 441
            output += render(rig.sink, frames: 480)
        }
        let left = stride(from: 0, to: output.count, by: 2).map { output[$0] }
        let tail = Array(left.suffix(48_000))   // last second
        var crossings = 0
        for i in 1..<tail.count where tail[i - 1] < 0 && tail[i] >= 0 { crossings += 1 }
        #expect(abs(crossings - 1000) <= 2)
        let rms = sqrt(tail.reduce(0) { $0 + $1 * $1 } / Float(tail.count))
        #expect(abs(rms - 0.5 / sqrt(2)) < 0.01)
        #expect(cp_route_underruns(rig.route) == 0)
    }

    @Test func absorbsClockDriftWithoutRunningDryOrGrowing() {
        // Source clock runs 300 ppm fast for two simulated minutes.
        let rig = Rig(target: 1024)
        var owed = 0.0
        var written = 0
        var maxFill: UInt32 = 0
        var minFill: UInt32 = .max
        for block in 0..<(120 * 100) {
            owed += 480 * 1.0003
            let frames = Int(owed)
            owed -= Double(frames)
            write(rig.source, sine(frequency: 440, rate: 48_000, start: written, frames: frames))
            written += frames
            _ = render(rig.sink, frames: 480)
            if block > 500 {
                let fill = cp_route_fill(rig.route)
                maxFill = max(maxFill, fill)
                minFill = min(minFill, fill)
            }
        }
        #expect(cp_route_underruns(rig.route) == 0)
        #expect(maxFill < 1024 * 2)
        #expect(minFill > 256)
    }

    @Test func recoversAfterTheSourceStops() {
        let rig = Rig(target: 512)
        for i in 0..<20 {
            write(rig.source, sine(frequency: 440, rate: 48_000, start: i * 256, frames: 256))
            _ = render(rig.sink, frames: 256)
        }
        // Source goes away: output must fall silent, not loop old audio.
        var silent: [Float] = []
        for _ in 0..<10 { silent = render(rig.sink, frames: 256) }
        #expect(silent.allSatisfy { $0 == 0 })
        #expect(cp_route_underruns(rig.route) >= 1)
        // And come back.
        var out: [Float] = []
        for i in 0..<20 {
            write(rig.source, sine(frequency: 440, rate: 48_000, start: i * 256, frames: 256))
            out = render(rig.sink, frames: 256)
        }
        #expect(out.contains { abs($0) > 0.1 })
    }

    @Test func skipsAheadWhenTheReaderWasStalled() {
        let rig = Rig(target: 512)
        for i in 0..<10 {
            write(rig.source, sine(frequency: 440, rate: 48_000, start: i * 256, frames: 256))
            _ = render(rig.sink, frames: 256)
        }
        for i in 0..<40 { write(rig.source, sine(frequency: 440, rate: 48_000, start: i * 256, frames: 256)) }
        _ = render(rig.sink, frames: 256)
        #expect(cp_route_fill(rig.route) <= 512)
    }

    @Test func gainIsAppliedAndRamped() {
        let rig = Rig(target: 512)
        cp_route_set_gain(rig.route, 0.25)
        var out: [Float] = []
        for _ in 0..<10 {
            write(rig.source, [Float](repeating: 1, count: 256 * 2))
            out = render(rig.sink, frames: 256)
        }
        #expect(out.allSatisfy { abs($0 - 0.25) < 1e-4 })

        cp_route_set_gain(rig.route, 1)
        write(rig.source, [Float](repeating: 1, count: 256 * 2))
        let ramp = render(rig.sink, frames: 256)
        #expect(ramp[0] < 0.3 && ramp[510] > 0.99)
        #expect(zip(ramp, ramp.dropFirst(2)).allSatisfy { $1 >= $0 - 1e-6 })
    }

    @Test func channelModesFoldTheSource() {
        func run(_ mode: cp_channel_mode) -> (Float, Float) {
            let rig = Rig(target: 512)
            cp_source_set_channel_mode(rig.source, mode)
            var out: [Float] = []
            for _ in 0..<10 {
                write(rig.source, (0..<256).flatMap { _ in [Float(0.8), Float(0.2)] })
                out = render(rig.sink, frames: 256)
            }
            return (out[100], out[101])
        }
        #expect(run(CP_CHANNELS_STEREO) == (0.8, 0.2))
        #expect(run(CP_CHANNELS_LEFT) == (0.8, 0.8))
        #expect(run(CP_CHANNELS_RIGHT) == (0.2, 0.2))
        let mono = run(CP_CHANNELS_MONO)
        #expect(abs(mono.0 - 0.5) < 1e-6 && abs(mono.1 - 0.5) < 1e-6)
    }

    @Test func oneSourceFeedsTwoSinksAndTwoSourcesMixIntoOne() {
        let source = cp_source_create()!
        let other = cp_source_create()!
        let sinkA = cp_sink_create()!
        let sinkB = cp_sink_create()!
        let toA = cp_route_create(48_000, 48_000, 512)!
        let toB = cp_route_create(48_000, 48_000, 512)!
        let otherToA = cp_route_create(48_000, 48_000, 512)!
        cp_source_attach(source, toA); cp_sink_attach(sinkA, toA)
        cp_source_attach(source, toB); cp_sink_attach(sinkB, toB)
        cp_source_attach(other, otherToA); cp_sink_attach(sinkA, otherToA)

        var a: [Float] = [], b: [Float] = []
        for _ in 0..<10 {
            write(source, [Float](repeating: 0.25, count: 512))
            write(other, [Float](repeating: 0.5, count: 512))
            a = render(sinkA, frames: 256)
            b = render(sinkB, frames: 256)
        }
        #expect(a.allSatisfy { abs($0 - 0.75) < 1e-5 })
        #expect(b.allSatisfy { abs($0 - 0.25) < 1e-5 })
        #expect(abs(cp_source_take_peak(source) - 0.25) < 1e-6)
        #expect(cp_source_take_peak(source) == 0)
        #expect(abs(cp_sink_take_peak(sinkA) - 0.75) < 1e-5)

        // Detaching stops the contribution.
        cp_sink_detach(sinkA, otherToA)
        cp_source_detach(other, otherToA)
        for _ in 0..<3 {
            write(source, [Float](repeating: 0.25, count: 512))
            a = render(sinkA, frames: 256)
        }
        #expect(a.allSatisfy { abs($0 - 0.25) < 1e-5 })

        for route in [toA, toB, otherToA] { cp_route_destroy(route) }
        cp_source_destroy(source); cp_source_destroy(other)
        cp_sink_destroy(sinkA); cp_sink_destroy(sinkB)
    }

    @Test func monoOutputGetsTheAverage() {
        let rig = Rig(target: 512)
        var out = [Float](repeating: 0, count: 256)
        for _ in 0..<10 {
            write(rig.source, (0..<256).flatMap { _ in [Float(0.8), Float(0.2)] })
            out = [Float](repeating: 0, count: 256)
            out.withUnsafeMutableBufferPointer { cp_sink_render(rig.sink, $0.baseAddress, 1, nil, 0, 256) }
        }
        #expect(out.allSatisfy { abs($0 - 0.5) < 1e-6 })
    }

    @Test func largeBlocksAreHandledInChunks() {
        let rig = Rig(target: 6000)
        var out: [Float] = []
        for _ in 0..<4 {
            write(rig.source, [Float](repeating: 0.3, count: 4096 * 2))
            out = render(rig.sink, frames: 4096)
        }
        #expect(out.suffix(2000).allSatisfy { abs($0 - 0.3) < 1e-5 })
    }

    @Test func coreAudioGlueMapsChannelsAcrossBuffers() {
        let io = cp_io_create()!
        let rig = Rig(target: 512)
        cp_io_set_source(io, rig.source)
        cp_io_set_sink(io, rig.sink)
        cp_io_set_input_channels(io, 0, 0)       // mono mic to both sides
        cp_io_set_output_channels(io, 2, 3)      // channels 3+4 of a 4-channel interface

        var result: [Float] = []
        for _ in 0..<10 {
            var input = [Float](repeating: 0.4, count: 256)
            var output = [Float](repeating: 9, count: 256 * 4)
            input.withUnsafeMutableBytes { inBytes in
                output.withUnsafeMutableBytes { outBytes in
                    var inList = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                        mNumberChannels: 1, mDataByteSize: UInt32(inBytes.count), mData: inBytes.baseAddress))
                    var outList = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                        mNumberChannels: 4, mDataByteSize: UInt32(outBytes.count), mData: outBytes.baseAddress))
                    var stamp = AudioTimeStamp()
                    _ = cp_io_proc(0, &stamp, &inList, &stamp, &outList, &stamp, UnsafeMutableRawPointer(io))
                }
            }
            result = output
        }
        // Untouched channels are cleared, mapped ones carry the mic.
        for frame in 0..<256 {
            #expect(result[frame * 4] == 0 && result[frame * 4 + 1] == 0)
            #expect(abs(result[frame * 4 + 2] - 0.4) < 1e-6 && abs(result[frame * 4 + 3] - 0.4) < 1e-6)
        }
        #expect(cp_io_cycles(io) == 10)
        cp_io_set_source(io, nil)
        cp_io_set_sink(io, nil)
        cp_io_wait_cycle(io)
        cp_io_destroy(io)
    }

    @Test func heardCountsSoundButNotSilence() {
        let source = cp_source_create()!
        defer { cp_source_destroy(source) }
        write(source, [Float](repeating: 0, count: 1024 * 2))
        // Dither some apps add to silence is silence too.
        write(source, [Float](repeating: 0.00001, count: 1024 * 2))
        #expect(cp_source_heard(source) == 0)
        write(source, sine(frequency: 440, rate: 48_000, start: 0, frames: 256, amplitude: 0.01))
        let heard = cp_source_heard(source)
        #expect(heard > 0)
        // Reading does not reset it; only new sound moves it on.
        #expect(cp_source_heard(source) == heard)
        write(source, [Float](repeating: 0, count: 1024 * 2))
        #expect(cp_source_heard(source) == heard)
    }
}
