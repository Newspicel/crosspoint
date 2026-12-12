import Testing
@testable import RouteCore

private let rate = 48_000.0

@Suite struct OutputLatencyTests {
    @Test func theSameLatencyNeedsNothing() {
        #expect(OutputLatency.decide(latency: 9_000, reported: 9_000, reportedFor: "airpods", output: "airpods",
                                     playing: true, sampleRate: rate) == .keep)
    }

    @Test func aNewLatencyIsTakenOnAtOnceWhileNothingPlays() {
        #expect(OutputLatency.decide(latency: 9_000, reported: 1_200, reportedFor: "airpods", output: "airpods",
                                     playing: false, sampleRate: rate) == .apply)
    }

    /// Headphones change their buffer size when a call starts: the sound
    /// goes on on the same device, and a configuration change would pause
    /// every app on it, the one in the call included.
    @Test func theSameDeviceWaitsUntilNothingPlays() {
        #expect(OutputLatency.decide(latency: 12_000, reported: 9_000, reportedFor: "airpods", output: "airpods",
                                     playing: true, sampleRate: rate) == .waitUntilQuiet)
    }

    /// A video moved from the speakers to the AirPods: without the new
    /// latency the picture runs a fifth of a second ahead of the sound for
    /// as long as it plays.
    @Test func anotherDeviceTakesItsLatencyOnAtOnce() {
        #expect(OutputLatency.decide(latency: 10_800, reported: 1_200, reportedFor: "speakers", output: "airpods",
                                     playing: true, sampleRate: rate) == .apply)
        // And back, where the sound would otherwise come too early.
        #expect(OutputLatency.decide(latency: 1_200, reported: 10_800, reportedFor: "airpods", output: "speakers",
                                     playing: true, sampleRate: rate) == .apply)
    }

    /// Two devices about as late as each other: what is off cannot be seen,
    /// so it is not worth pausing every app for.
    @Test func anotherDeviceAboutAsLateWaits() {
        #expect(OutputLatency.decide(latency: 1_500, reported: 1_200, reportedFor: "speakers", output: "display",
                                     playing: true, sampleRate: rate) == .waitUntilQuiet)
    }

    /// After a launch Crosspoint does not know which device the driver's
    /// latency was for: it goes by how far it is off.
    @Test func anUnknownDeviceGoesByHowFarItIsOff() {
        #expect(OutputLatency.decide(latency: 10_800, reported: 1_200, reportedFor: nil, output: "airpods",
                                     playing: true, sampleRate: rate) == .apply)
        #expect(OutputLatency.decide(latency: 1_300, reported: 1_200, reportedFor: nil, output: "speakers",
                                     playing: true, sampleRate: rate) == .waitUntilQuiet)
    }
}
