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

    private static let service = "kTCCServiceAudioCapture"
    // A library handle never changes once it is there, and `dlsym` may be
    // called with it from any thread.
    private nonisolated(unsafe) static let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)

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
        switch preflight(service as CFString, nil) {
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
        request(service as CFString, nil) { granted in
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

/// The microphone mode macOS applies to an app's recording: Standard,
/// Voice Isolation or Wide Spectrum. macOS keeps one choice per app.
///
/// The public interface only lets an app read its own mode and open the
/// system picker. Reading and setting it for any app goes through the
/// functions Control Center itself uses, looked up at run time; if a future
/// macOS drops them, the controls simply do not appear.
public enum MicrophoneMode: Int, Sendable, CaseIterable {
    case standard = 0
    case wideSpectrum = 1
    case voiceIsolation = 2

    public var title: String {
        switch self {
        case .standard: "Standard"
        case .wideSpectrum: "Wide Spectrum"
        case .voiceIsolation: "Voice Isolation"
        }
    }

    private typealias GetMode = @convention(c) (CFString) -> Int
    private typealias GetModes = @convention(c) (CFString) -> Unmanaged<CFArray>?
    // Mode first, then the app: the other way round crashes.
    private typealias SetMode = @convention(c) (Int, CFString) -> Void

    // As above: set once, read from anywhere.
    private nonisolated(unsafe) static let library = dlopen("/System/Library/PrivateFrameworks/AVFCapture.framework/AVFCapture", RTLD_NOW)

    private static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        guard let library, let pointer = dlsym(library, name) else { return nil }
        return unsafeBitCast(pointer, to: T.self)
    }

    private static let getter = symbol("AVControlCenterMicrophoneModesModuleGetMicrophoneModeForBundleID", as: GetMode.self)
    private static let supportedGetter = symbol("AVControlCenterMicrophoneModesModuleGetSupportedMicrophoneModesForBundleID", as: GetModes.self)
    private static let setter = symbol("AVControlCenterMicrophoneModesModuleSetMicrophoneModeForBundleID", as: SetMode.self)

    /// Whether the mode can be read and changed on this macOS.
    public static var isAvailable: Bool { getter != nil && supportedGetter != nil && setter != nil }

    /// Crosspoint's own bundle identifier, for its own recording.
    public static var ownBundleID: String { Bundle.main.bundleIdentifier ?? "app.crosspoint.Crosspoint" }

    /// The modes an app can use. Empty when unknown.
    public static func supported(for bundleID: String) -> [MicrophoneMode] {
        guard let supportedGetter,
              let values = supportedGetter(bundleID as CFString)?.takeUnretainedValue() as? [NSNumber]
        else { return [] }
        return values.compactMap { MicrophoneMode(rawValue: $0.intValue) }.sorted { $0.rawValue < $1.rawValue }
    }

    public static func current(for bundleID: String) -> MicrophoneMode? {
        getter.flatMap { MicrophoneMode(rawValue: $0(bundleID as CFString)) }
    }

    public static func set(_ mode: MicrophoneMode, for bundleID: String) {
        guard supported(for: bundleID).contains(mode) else { return }
        setter?(mode.rawValue, bundleID as CFString)
    }
}
