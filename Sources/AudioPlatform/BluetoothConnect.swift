import CoreBluetooth
import Foundation
import IOBluetooth

/// Asks Bluetooth headphones that are paired with this Mac, but not
/// connected to it right now, to connect: what picking them in the system's
/// own sound menu does.
///
/// This is the one thing in Crosspoint that needs Bluetooth access. macOS
/// asks for it the first time a device is connected from here, and never
/// before: nothing in this file runs until then.
public enum BluetoothConnect {
    public enum Outcome: Sendable {
        case connected
        /// Bluetooth access was turned down, or has just been asked for.
        case notAllowed
        case failed
    }

    /// `uid` is the Core Audio UID the device had while it was connected,
    /// which carries its address.
    @MainActor
    public static func connect(deviceUID uid: String) async -> Outcome {
        guard let address = Headphones.address(fromDeviceUID: uid) else { return .failed }
        if CBCentralManager.authorization == .denied || CBCentralManager.authorization == .restricted {
            return .notAllowed
        }
        guard let device = IOBluetoothDevice(addressString: address) else {
            return CBCentralManager.authorization == .allowedAlways ? .failed : .notAllowed
        }
        if device.isConnected() { return .connected }

        let attempt = Attempt(device: device)
        let succeeded = await attempt.run()
        if succeeded { return .connected }
        return CBCentralManager.authorization == .allowedAlways ? .failed : .notAllowed
    }
}

/// One connection attempt. The framework reports the end of it to an
/// Objective-C callback on the main thread; headphones that are out of
/// range never answer, so there is a time limit as well.
@MainActor
private final class Attempt: NSObject {
    private let device: IOBluetoothDevice
    private var continuation: CheckedContinuation<Bool, Never>?

    init(device: IOBluetoothDevice) {
        self.device = device
    }

    func run() async -> Bool {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            guard device.openConnection(self) == kIOReturnSuccess else {
                finish(false)
                return
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(15))
                guard let self else { return }
                self.finish(self.device.isConnected())
            }
        }
    }

    @objc(connectionComplete:status:)
    func connectionComplete(_ device: IOBluetoothDevice, status: IOReturn) {
        finish(status == kIOReturnSuccess)
    }

    private func finish(_ succeeded: Bool) {
        continuation?.resume(returning: succeeded)
        continuation = nil
    }
}
