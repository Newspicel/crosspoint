import CoreAudio
import Foundation

/// Battery of Bluetooth headphones, in percent, where they report it.
public struct HeadphoneStatus: Equatable, Sendable {
    public var batteryLeft: Int?
    public var batteryRight: Int?
    public var batteryCase: Int?
    public var batterySingle: Int?

    public init(batteryLeft: Int? = nil, batteryRight: Int? = nil, batteryCase: Int? = nil, batterySingle: Int? = nil) {
        self.batteryLeft = batteryLeft
        self.batteryRight = batteryRight
        self.batteryCase = batteryCase
        self.batterySingle = batterySingle
    }

    public var isEmpty: Bool {
        batteryLeft == nil && batteryRight == nil && batteryCase == nil && batterySingle == nil
    }
}

/// Noise control of AirPods and Beats: what they let through.
public enum ListeningMode: UInt32, Sendable, CaseIterable {
    case off = 1
    case noiseCancellation = 2
    case transparency = 3
    case adaptive = 4

    public var title: String {
        switch self {
        case .off: "Off"
        case .noiseCancellation: "Noise Cancellation"
        case .transparency: "Transparency"
        case .adaptive: "Adaptive"
        }
    }
}

/// Listening mode and battery of AirPods and similar headphones.
///
/// Neither has a documented interface. The listening mode is a property of
/// the headphones' own Core Audio device (found by the pods-control
/// project, github.com/raulgg/pods-control), and so is which device they
/// play for; the battery comes from the system's own Bluetooth report. All
/// are looked up at run time, so if a future macOS drops them the controls
/// simply do not appear. None needs Bluetooth access.
public enum Headphones {
    // Core Audio properties of an Apple Bluetooth audio device.
    private static let modeSelector: AudioObjectPropertySelector = 0x6C73_746D      // 'lstm'
    private static let supportSelector: AudioObjectPropertySelector = 0x6C73_6D73   // 'lsms'
    private static let ownerSelector: AudioObjectPropertySelector = 0x626F_6163     // 'boac'

    public struct NoiseControl: Equatable, Sendable {
        /// `nil` when the headphones report a value this app does not know.
        public var mode: ListeningMode?
        public var available: [ListeningMode]
        public var canChange: Bool

        public init(mode: ListeningMode?, available: [ListeningMode], canChange: Bool) {
            self.mode = mode
            self.available = available
            self.canChange = canChange
        }
    }

    /// `nil` for a device without noise control. Needs no permission.
    public static func noiseControl(forDeviceUID uid: String) -> NoiseControl? {
        guard let device = AudioObjectID.device(forUID: uid), device.has(modeSelector) else { return nil }
        let raw = device.read(modeSelector, default: UInt32(0))
        let mask = device.read(supportSelector, default: UInt32(0))
        var available: [ListeningMode] = [.off]
        if mask & 0b010 != 0 { available.append(.transparency) }
        if mask & 0b100 != 0 { available.append(.adaptive) }
        if mask & 0b001 != 0 { available.append(.noiseCancellation) }
        var address = AudioPlatform.address(modeSelector)
        var settable: DarwinBoolean = false
        AudioObjectIsPropertySettable(device, &address, &settable)
        return NoiseControl(mode: ListeningMode(rawValue: raw), available: available, canChange: settable.boolValue)
    }

    /// Asks the headphones to switch. They have the last word (Off, for
    /// one, can be disabled in their settings), so read the mode back
    /// afterwards instead of assuming it took.
    public static func setListeningMode(_ mode: ListeningMode, forDeviceUID uid: String) {
        guard let device = AudioObjectID.device(forUID: uid), device.has(modeSelector) else { return }
        device.write(modeSelector, value: mode.rawValue)
    }

    /// AirPods and Beats stay connected to this Mac while they play for the
    /// iPhone next to it. Core Audio keeps their device all the while, but
    /// hides it: it is in no list and can only be found by its UID. Asking
    /// Bluetooth to connect them does nothing then, because they are
    /// connected. What the system's own sound menu does is tell the device
    /// that this Mac is the one it plays for, and this is the same message:
    /// the device shows up among the outputs a moment later.
    ///
    /// `false` when Core Audio has no such device (the headphones are really
    /// not connected) or it cannot be handed over like this (ordinary
    /// Bluetooth headphones, which are never hidden). Needs no permission.
    @discardableResult
    public static func takeAudio(forDeviceUID uid: String) -> Bool {
        guard let device = AudioObjectID.device(forUID: uid), device.has(ownerSelector) else { return false }
        return device.write(ownerSelector, value: UInt32(1)) == noErr
    }

    /// Plays silence on the headphones for a moment, from this process.
    /// Taking them over (`takeAudio`) is not always enough: macOS can keep
    /// them hidden, as after they left for the iPhone while the Mac played
    /// nothing. An app that starts playing on them has macOS ask the iPhone
    /// for them, the way it does when any app on the Mac starts playing,
    /// and shows them again once they came. Stops early once they are
    /// listed. Needs no permission.
    public static func requestRoute(deviceUID uid: String, seconds: Double = 2) async {
        guard let device = AudioObjectID.device(forUID: uid) else { return }
        var procID: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, device, nil) { _, _, _, output, _ in
            for buffer in UnsafeMutableAudioBufferListPointer(output) {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
        }
        guard status == noErr, let procID else { return }
        defer { AudioDeviceDestroyIOProcID(device, procID) }
        guard AudioDeviceStart(device, procID) == noErr else { return }
        defer { AudioDeviceStop(device, procID) }
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !isListed(device) {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Whether the device is among the ones Core Audio lists, so not hidden.
    static func isListed(_ device: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr
        else { return false }
        var devices = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices) == noErr
        else { return false }
        return devices.contains(device)
    }

    /// Whether Core Audio has the device, listed or hidden.
    static func isPublished(deviceUID uid: String) -> Bool {
        AudioObjectID.device(forUID: uid) != nil
    }

    /// Core Audio names a Bluetooth device after its address:
    /// `AA-BB-CC-DD-EE-FF:output`.
    static func address(fromDeviceUID uid: String) -> String? {
        let address = uid.split(separator: ":").first.map(String.init) ?? uid
        let parts = address.split(separator: "-")
        guard parts.count == 6, parts.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isHexDigit) }) else { return nil }
        return address
    }

    /// Battery levels as the system's own Bluetooth report has them. This
    /// is slower than asking the device object (it runs a system tool, about
    /// a second), but it knows the charging case even when the case is
    /// closed, which the device object does not report. Needs no permission.
    public static func reportedBatteries(forDeviceUIDs uids: [String]) async -> [String: HeadphoneStatus] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: reportedBatteriesBlocking(forDeviceUIDs: uids))
            }
        }
    }

    /// The same, on the calling thread. Takes about half a second, however
    /// many devices are asked for: the report is read once.
    public static func reportedBatteriesBlocking(forDeviceUIDs uids: [String]) -> [String: HeadphoneStatus] {
        let addresses = uids.compactMap { uid in address(fromDeviceUID: uid).map { (uid, $0) } }
        guard !addresses.isEmpty else { return [:] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        process.arguments = ["-json", "SPBluetoothDataType"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [:] }
        // The tool normally answers within a second. One that hangs would
        // hold this thread, and every later read, for good.
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15, execute: timeout)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timeout.cancel()
        var result: [String: HeadphoneStatus] = [:]
        for (uid, address) in addresses {
            result[uid] = parseReport(data, address: address.replacingOccurrences(of: "-", with: ":").uppercased())
        }
        return result
    }

    /// Finds one device in the system's Bluetooth report.
    static func parseReport(_ data: Data, address: String) -> HeadphoneStatus? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sections = root["SPBluetoothDataType"] as? [[String: Any]]
        else { return nil }
        func percent(_ value: Any?) -> Int? {
            guard let text = value as? String else { return nil }
            let number = Int(text.filter(\.isNumber))
            return number.flatMap { (1...100).contains($0) ? $0 : nil }
        }
        for section in sections {
            for devices in (section["device_connected"] as? [[String: Any]]) ?? [] {
                for case let info as [String: Any] in devices.values
                where (info["device_address"] as? String)?.uppercased() == address {
                    let status = HeadphoneStatus(
                        batteryLeft: percent(info["device_batteryLevelLeft"]),
                        batteryRight: percent(info["device_batteryLevelRight"]),
                        batteryCase: percent(info["device_batteryLevelCase"]),
                        batterySingle: percent(info["device_batteryLevelMain"] ?? info["device_batteryLevel"]))
                    return status.isEmpty ? nil : status
                }
            }
        }
        return nil
    }
}
