import AVFoundation
import Foundation

public enum PermissionStatus: Sendable {
    case authorized, denied, notDetermined
    /// The status cannot be queried; macOS will ask when it is needed.
    case unknown
}

/// "System Audio Recording" permission, needed to capture other apps.
///
/// There is no public call to query it, so this uses the same TCC entry
/// points the system frameworks use. If they ever go away the app simply
/// lets macOS show its own prompt on first capture.
public enum AudioCapturePermission {
    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int32
    private typealias Request = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void

    private static let service = "kTCCServiceAudioCapture" as CFString
    private static let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)

    private static let preflight: Preflight? = {
        guard let handle, let symbol = dlsym(handle, "TCCAccessPreflight") else { return nil }
        return unsafeBitCast(symbol, to: Preflight.self)
    }()

    private static let request: Request? = {
        guard let handle, let symbol = dlsym(handle, "TCCAccessRequest") else { return nil }
        return unsafeBitCast(symbol, to: Request.self)
    }()

    public static var status: PermissionStatus {
        guard let preflight else { return .unknown }
        switch preflight(service, nil) {
        case 0: return .authorized
        case 1: return .denied
        default: return .notDetermined
        }
    }

    /// Shows the system prompt if the user was never asked.
    public static func request(_ completion: @escaping @Sendable (Bool) -> Void) {
        guard let request else {
            completion(true)
            return
        }
        request(service, nil) { granted in
            DispatchQueue.main.async { completion(granted) }
        }
    }
}

public enum MicrophonePermission {
    public static var status: PermissionStatus {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .authorized
        case .denied, .restricted: .denied
        case .notDetermined: .notDetermined
        @unknown default: .unknown
        }
    }

    public static func request(_ completion: @escaping @Sendable (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async { completion(granted) }
        }
    }
}

/// The system's microphone mode for this app (Standard, Voice Isolation,
/// Wide Spectrum).
///
/// macOS keeps this choice per app and only lets the user change it, in
/// its own picker. An app can read it and can ask for that picker to be
/// shown; it cannot set the mode itself.
public enum MicrophoneMode {
    /// The mode the user picked for Crosspoint.
    public static var title: String {
        switch AVCaptureDevice.preferredMicrophoneMode {
        case .standard: "Standard"
        case .wideSpectrum: "Wide Spectrum"
        case .voiceIsolation: "Voice Isolation"
        @unknown default: "Unknown"
        }
    }

    /// Opens the system's own picker, the one behind the microphone icon in
    /// the menu bar.
    public static func showPicker() {
        AVCaptureDevice.showSystemUserInterface(.microphoneModes)
    }
}
