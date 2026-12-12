/// When the output device takes on a new latency. The latency tells players
/// how late their sound is heard, which is how they keep picture and sound
/// together; but the driver takes a new one only through a configuration
/// change, for which Core Audio stops and restarts every app playing on the
/// device, and not every app comes back from that.
public enum OutputLatency {
    public enum Decision: Equatable, Sendable {
        /// The device already reports it.
        case keep
        /// Send it now.
        case apply
        /// Send it once nothing plays on the output device.
        case waitUntilQuiet
    }

    /// Off by less than this, in seconds, picture and sound still look
    /// together (about a frame of a video), so it is not worth pausing every
    /// app for.
    public static let unnoticeable = 0.03

    /// - Parameters:
    ///   - latency: what the output device should report, in frames.
    ///   - reported: what it reports now, if known.
    ///   - reportedFor: the real output that was worked out for, if known.
    ///   - output: the real output behind Crosspoint's now.
    ///   - playing: whether anything plays on the output device.
    public static func decide(latency: Int, reported: Int?, reportedFor: String?, output: String,
                              playing: Bool, sampleRate: Double) -> Decision {
        if latency == reported { return .keep }
        if !playing { return .apply }
        // The same device changed on its own, as headphones do when a call
        // starts: whoever plays is likely in that call, so it waits.
        if reportedFor == output { return .waitUntilQuiet }
        // Another device behind Crosspoint's: the sound moved there, and
        // stays off for as long as it plays unless the latency follows.
        let off = abs(latency - (reported ?? 0))
        return Double(off) >= unnoticeable * sampleRate ? .apply : .waitUntilQuiet
    }
}
