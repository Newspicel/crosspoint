import CoreAudio
import CoreBluetooth
import Foundation
import IOBluetooth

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
/// project, github.com/raulgg/pods-control); the battery comes from the
/// Bluetooth framework's device object. Both are looked up at run time, so
/// if a future macOS drops them the controls simply do not appear.
public enum Headphones {
    // Core Audio properties of an Apple Bluetooth audio device.
    private static let modeSelector: AudioObjectPropertySelector = 0x6C73_746D      // 'lstm'
    private static let supportSelector: AudioObjectPropertySelector = 0x6C73_6D73   // 'lsms'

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

    /// Bluetooth access, which macOS asks for the first time it is used.
    public static var permission: PermissionStatus {
        switch CBCentralManager.authorization {
        case .allowedAlways: .authorized
        case .denied, .restricted: .denied
        case .notDetermined: .notDetermined
        @unknown default: .unknown
        }
    }

    /// Core Audio names a Bluetooth device after its address:
    /// `AA-BB-CC-DD-EE-FF:output`.
    static func address(fromDeviceUID uid: String) -> String? {
        let address = uid.split(separator: ":").first.map(String.init) ?? uid
        let parts = address.split(separator: "-")
        guard parts.count == 6, parts.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isHexDigit) }) else { return nil }
        return address
    }

    /// The first call makes macOS ask for Bluetooth access. Returns `nil`
    /// for anything that is not a connected Bluetooth device.
    public static func status(forDeviceUID uid: String) -> HeadphoneStatus? {
        guard let address = address(fromDeviceUID: uid),
              let device = IOBluetoothDevice(addressString: address), device.isConnected()
        else { return nil }
        func battery(_ key: String) -> Int? {
            guard device.responds(to: NSSelectorFromString(key)),
                  let value = (device.value(forKey: key) as? NSNumber)?.intValue, value > 0, value <= 100
            else { return nil }
            return value
        }
        return HeadphoneStatus(batteryLeft: battery("batteryPercentLeft"), batteryRight: battery("batteryPercentRight"),
                               batteryCase: battery("batteryPercentCase"), batterySingle: battery("batteryPercentSingle"))
    }
}
