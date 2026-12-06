import CoreAudio
import Foundation

/// One process playing into Crosspoint's output device, as the driver
/// reports it.
struct BusSlot: Equatable, Sendable {
    var pid: pid_t
    /// Its pair of channels on the Return. Slot 0 is shared by everything
    /// the driver could not tell apart.
    var slot: Int
    var playing: Bool
}

/// Crosspoint's output device as the system output.
///
/// Apps play into "Crosspoint". The driver keeps every playing process on a
/// pair of channels of its own on the hidden Return device, from the first
/// buffer on, and the engine records the Return and sends each pair wherever
/// its app belongs. Nothing reaches a speaker without Crosspoint, so nothing
/// is heard in the wrong place while it catches up, and when nothing plays,
/// nothing runs.
///
/// The driver offers the output device only while it has a client on the
/// Return. That client is this object: an IOProc that is registered there
/// for as long as it lives, and never started. When Crosspoint quits or
/// crashes the client goes away with the process, the device disappears, and
/// macOS moves to a real output by itself.
final class OutputBus: @unchecked Sendable {
    let returnID: AudioObjectID
    /// Stereo slots on the Return.
    let slotCount: Int
    private var presence: AudioDeviceIOProcID?

    init?(returnID: AudioObjectID) {
        let channels = returnID.channelCount(scope: kAudioObjectPropertyScopeInput)
        guard channels >= 4 else { return nil }
        var procID: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, returnID, nil) { _, _, _, _, _ in }
        guard status == noErr, let procID else {
            log.error("Could not register on the Return: \(status)")
            return nil
        }
        self.returnID = returnID
        slotCount = channels / 2
        presence = procID
    }

    /// The output device, while the driver offers it.
    var outputID: AudioObjectID? { AudioObjectID.device(forUID: CrosspointDriver.outputUID) }

    deinit {
        if let presence { AudioDeviceDestroyIOProcID(returnID, presence) }
    }
}
