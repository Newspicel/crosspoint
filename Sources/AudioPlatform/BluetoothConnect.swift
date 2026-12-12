import CoreBluetooth
import Foundation
import IOBluetooth

/// Asks Bluetooth headphones that are paired with this Mac, but do not play
/// for it right now, to do so: what picking them in the system's own sound
/// menu does.
///
/// There are two cases. AirPods that play for the iPhone are usually still
/// connected to the Mac, and only have to be told to play for it; that needs
/// no permission. Headphones that are really not connected are connected
/// over Bluetooth first. That is the one thing in Crosspoint that needs
/// Bluetooth access. macOS asks for it the first time it comes to that, and
/// never before.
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
        if Headphones.takeAudio(forDeviceUID: uid) {
            await Headphones.requestRoute(deviceUID: uid)
            return .connected
        }
        guard let address = Headphones.address(fromDeviceUID: uid) else { return .failed }
        if CBCentralManager.authorization == .denied || CBCentralManager.authorization == .restricted {
            return .notAllowed
        }
        guard let device = IOBluetoothDevice(addressString: address) else {
            return CBCentralManager.authorization == .allowedAlways ? .failed : .notAllowed
        }
        if !device.isConnected() {
            let attempt = Attempt(device: device)
            guard await attempt.run() else {
                return CBCentralManager.authorization == .allowedAlways ? .failed : .notAllowed
            }
        }
        await takeAudioOncePublished(deviceUID: uid)
        return .connected
    }

    /// Being connected is not yet playing here: AirPods that were playing
    /// for the iPhone go back to it a few seconds after they connect, unless
    /// they are told otherwise. Core Audio gets the device a moment after
    /// Bluetooth has it, so this waits for that.
    @MainActor
    private static func takeAudioOncePublished(deviceUID uid: String) async {
        var waited = 0
        while !Headphones.isPublished(deviceUID: uid), waited < 40 {
            try? await Task.sleep(for: .milliseconds(150))
            waited += 1
        }
        if Headphones.takeAudio(forDeviceUID: uid) {
            await Headphones.requestRoute(deviceUID: uid)
        }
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

    /// A request that did not get the headphones is withdrawn: left open,
    /// macOS keeps retrying it every second or two for as long as this app
    /// runs, and the headphones are asked over and over.
    private func finish(_ succeeded: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        if !succeeded, !device.isConnected() {
            device.closeConnection()
        }
        continuation.resume(returning: succeeded)
    }
}
