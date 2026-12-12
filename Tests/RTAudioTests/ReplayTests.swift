import CoreAudio
import Foundation
import RTAudio
import Testing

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

// MARK: Replaying the start of a sound

/// A short sound followed by silence, as a notification plays it.
private func blip(frames: Int, amplitude: Float = 0.5) -> [Float] {
    sine(frequency: 880, rate: 48_000, start: 0, frames: frames, amplitude: amplitude)
}

@Suite struct ReplayTests {
    /// What an output that starts late hears: the source plays first, the
    /// route is attached only once the output is up, as with headphones that
    /// take a moment to wake.
    @Test func lateRouteHearsTheSoundFromItsFirstSample() {
        let source = cp_source_create_with_history(48_000)!
        let sink = cp_sink_create()!
        defer { cp_source_destroy(source); cp_sink_destroy(sink) }
        // Silence, then a 0.2 s sound, then silence, all before the output is up.
        for _ in 0..<20 { write(source, [Float](repeating: 0, count: 512 * 2)) }
        let sound = blip(frames: 9_600)
        for chunk in stride(from: 0, to: sound.count, by: 1024) { write(source, Array(sound[chunk..<min(chunk + 1024, sound.count)])) }
        for _ in 0..<10 { write(source, [Float](repeating: 0, count: 512 * 2)) }   // 0.1 s later the output is up

        let route = cp_route_create_replaying(48_000, 48_000, 1024, 48_000)!
        defer { cp_route_destroy(route) }
        cp_sink_attach(sink, route)
        cp_source_attach(source, route)
        var output: [Float] = []
        for _ in 0..<60 {
            write(source, [Float](repeating: 0, count: 512 * 2))
            output += render(sink, frames: 512)
        }
        let left = stride(from: 0, to: output.count, by: 2).map { output[$0] }
        let start = left.firstIndex { abs($0) > 1e-4 }
        #expect(start != nil)
        guard let start else { return }
        // Every sample of the sound arrives, in order, after the fade-in.
        let reference = stride(from: 0, to: sound.count, by: 2).map { sound[$0] }
        let firstAudible = reference.firstIndex { abs($0) > 1e-4 }!
        let length = reference.count - firstAudible
        #expect(start + length <= left.count)
        guard start + length <= left.count else { return }
        let heard = Array(left[start..<start + length])
        // Past the fade-in of the first block, to the last sample.
        let settled = 1_024
        #expect(zip(heard[settled...], reference[(firstAudible + settled)...]).allSatisfy { abs($0 - $1) < 1e-5 })
        #expect(cp_route_underruns(route) == 0)
    }

    @Test func theDelayIsGivenBackInTheSilenceThatFollows() {
        let source = cp_source_create_with_history(48_000)!
        let sink = cp_sink_create()!
        defer { cp_source_destroy(source); cp_sink_destroy(sink) }
        let sound = blip(frames: 4_800)
        for chunk in stride(from: 0, to: sound.count, by: 960) { write(source, Array(sound[chunk..<chunk + 960])) }
        for _ in 0..<30 { write(source, [Float](repeating: 0, count: 512 * 2)) }   // 0.3 s until the output is up

        let route = cp_route_create_replaying(48_000, 48_000, 1024, 48_000)!
        defer { cp_route_destroy(route) }
        cp_sink_attach(sink, route)
        cp_source_attach(source, route)
        for _ in 0..<200 {
            write(source, [Float](repeating: 0, count: 512 * 2))
            _ = render(sink, frames: 512)
        }
        // Back to the cushion of a route that never replayed anything.
        #expect(cp_route_fill(route) < 1024 + 512 + 64)

        // And a later sound comes through with that short delay.
        let second = blip(frames: 2_048)
        var output: [Float] = []
        write(source, Array(second[0..<1024])); output += render(sink, frames: 512)
        write(source, Array(second[1024..<2048])); output += render(sink, frames: 512)
        write(source, Array(second[2048..<3072])); output += render(sink, frames: 512)
        write(source, Array(second[3072..<4096])); output += render(sink, frames: 512)
        for _ in 0..<4 {
            write(source, [Float](repeating: 0, count: 512 * 2))
            output += render(sink, frames: 512)
        }
        let left = stride(from: 0, to: output.count, by: 2).map { output[$0] }
        let start = left.firstIndex { abs($0) > 1e-4 }
        #expect(start != nil && start! < 1024 + 512 + 128)
    }

    /// A video that starts while the output is still waking: the route
    /// replays its start, and since the sound goes on with no silence to
    /// give the delay back in, the route has to catch up on its own, or the
    /// sound stays behind the picture for as long as the video plays.
    @Test func aSoundThatGoesOnCatchesUpWithoutAClick() {
        let source = cp_source_create_with_history(48_000)!
        let sink = cp_sink_create()!
        defer { cp_source_destroy(source); cp_sink_destroy(sink) }
        var written = 0
        for _ in 0..<30 {   // 0.3 s of sound until the output is up
            write(source, sine(frequency: 440, rate: 48_000, start: written, frames: 512))
            written += 512
        }
        let route = cp_route_create_replaying(48_000, 48_000, 1024, 48_000)!
        defer { cp_route_destroy(route) }
        cp_sink_attach(sink, route)
        cp_source_attach(source, route)
        var output: [Float] = []
        for _ in 0..<300 {  // 3.2 s more, never silent
            write(source, sine(frequency: 440, rate: 48_000, start: written, frames: 512))
            written += 512
            output += render(sink, frames: 512)
        }
        // Back to the cushion of a route that never replayed anything.
        #expect(cp_route_fill(route) < 1024 + 512 + 64)
        #expect(cp_route_underruns(route) == 0)
        // And no click where it jumped: past the fade-in of the first block,
        // no step between samples is steeper than the tone itself allows
        // (0.5 * 2π * 440 / 48 000 ≈ 0.029, with room for the crossfade).
        let left = stride(from: 0, to: output.count, by: 2).map { output[$0] }
        let steepest = zip(left[1024...], left[1023...]).map { abs($0 - $1) }.max() ?? 0
        #expect(steepest < 0.05)
    }

    @Test func aSoundThatBeganLongAgoIsNotReplayed() {
        // Music that has played for seconds: a new output joins it where it is.
        let source = cp_source_create_with_history(48_000)!
        let sink = cp_sink_create()!
        defer { cp_source_destroy(source); cp_sink_destroy(sink) }
        var written = 0
        for _ in 0..<300 {
            write(source, sine(frequency: 440, rate: 48_000, start: written, frames: 512))
            written += 512
        }
        let route = cp_route_create_replaying(48_000, 48_000, 1024, 48_000)!
        defer { cp_route_destroy(route) }
        cp_sink_attach(sink, route)
        cp_source_attach(source, route)
        for _ in 0..<20 {
            write(source, sine(frequency: 440, rate: 48_000, start: written, frames: 512))
            written += 512
            _ = render(sink, frames: 512)
        }
        #expect(cp_route_fill(route) < 1024 + 512 + 64)
    }

    @Test func ioFeedsOneSourcePerChannelPair() {
        let io = cp_io_create()!
        let first = cp_source_create_with_history(4_096)!
        let second = cp_source_create_with_history(4_096)!
        defer { cp_io_destroy(io); cp_source_destroy(first); cp_source_destroy(second) }
        cp_io_set_pair_source(io, 0, first)
        cp_io_set_pair_source(io, 2, second)
        let frames = 256
        // Six channels, interleaved: pair 0 silent, pair 1 loud, pair 2 quiet but audible.
        var input = [Float](repeating: 0, count: frames * 6)
        for i in 0..<frames {
            input[i * 6 + 2] = 0.9; input[i * 6 + 3] = 0.9
            input[i * 6 + 4] = 0.25; input[i * 6 + 5] = 0.25
        }
        input.withUnsafeMutableBufferPointer { buffer in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 6, mDataByteSize: UInt32(frames * 6 * 4), mData: UnsafeMutableRawPointer(buffer.baseAddress)))
            var stamp = AudioTimeStamp()
            var empty = AudioBufferList()
            _ = cp_io_proc(0, &stamp, &list, &stamp, &empty, &stamp, UnsafeMutableRawPointer(io))
        }
        #expect(cp_source_take_peak(first) == 0)
        #expect(abs(cp_source_take_peak(second) - 0.25) < 1e-6)
        cp_io_set_pair_source(io, 0, nil)
        cp_io_set_pair_source(io, 2, nil)
        cp_io_wait_cycle(io)
    }
}
