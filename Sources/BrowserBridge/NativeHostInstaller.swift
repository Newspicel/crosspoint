import AppKit
import Foundation

/// Writes the native messaging host manifest that lets the Crosspoint
/// extension start `CrosspointBridge`, into every Chromium browser found in
/// the user's Library.
public enum NativeHostInstaller {
    public static let hostName = "app.crosspoint.bridge"

    /// The fixed id of the extension in `Extension/`, derived from the public
    /// key in its manifest ("key"): SHA-256 of the DER key, first 16 bytes,
    /// hex digits 0-f written as a-p.
    public static let extensionID: String = "ibolmokjmpghfclellfcepelkeogmiee"

    public struct Browser: Identifiable, Equatable, Sendable {
        public var id: String { name }
        /// For example "Google Chrome".
        public let name: String
        /// For example "com.google.Chrome".
        public let bundleID: String
        /// `…/NativeMessagingHosts` inside the browser's profile root.
        public let manifestDirectory: URL
        /// Our manifest exists there and points at an existing executable.
        public var isInstalled: Bool
    }

    public enum InstallError: Error, LocalizedError, Equatable {
        public struct Failure: Equatable, Sendable {
            public let browser: String
            public let reason: String
        }

        /// The host executable does not exist or is not executable.
        case hostExecutableMissing(String)
        /// Writing or removing the manifest failed for these browsers. The
        /// other detected browsers were still updated.
        case failed([Failure])

        public var errorDescription: String? {
            switch self {
            case .hostExecutableMissing(let path):
                return "The bridge executable was not found at \(path)"
            case .failed(let failures):
                let list = failures
                    .map { "\($0.browser): \($0.reason)" }
                    .joined(separator: "; ")
                return "The native messaging host could not be updated for \(list)"
            }
        }
    }

    /// Only browsers that are installed and have a profile directory. A
    /// profile folder alone is not enough: it stays behind after a browser
    /// was removed.
    public static func detectedBrowsers() -> [Browser] {
        detectedBrowsers(applicationSupport: applicationSupportDirectory, isInstalled: applicationIsInstalled)
    }

    /// Writes `app.crosspoint.bridge.json` into every detected browser and
    /// returns them with their new state.
    @discardableResult
    public static func install(hostExecutable: URL) throws -> [Browser] {
        try install(hostExecutable: hostExecutable, applicationSupport: applicationSupportDirectory,
                    isInstalled: applicationIsInstalled)
    }

    /// Removes our manifest from every browser profile that has it,
    /// including those of browsers that were deleted since.
    public static func uninstall() throws {
        try uninstall(applicationSupport: applicationSupportDirectory)
    }

    // MARK: Internals (the root directory is a parameter so tests stay out of real profiles)

    static let manifestFileName = hostName + ".json"

    /// Profile roots relative to `~/Library/Application Support`, and the
    /// bundle identifier of the app. `NativeMessagingHosts` lives directly
    /// inside each profile root.
    static let knownBrowsers: [(name: String, profileRoot: String, bundleID: String)] = [
        ("Google Chrome", "Google/Chrome", "com.google.Chrome"),
        ("Google Chrome Beta", "Google/Chrome Beta", "com.google.Chrome.beta"),
        ("Google Chrome Canary", "Google/Chrome Canary", "com.google.Chrome.canary"),
        ("Chromium", "Chromium", "org.chromium.Chromium"),
        ("Helium", "net.imput.helium", "net.imput.helium"),
        ("Brave", "BraveSoftware/Brave-Browser", "com.brave.Browser"),
        ("Microsoft Edge", "Microsoft Edge", "com.microsoft.edgemac"),
        ("Vivaldi", "Vivaldi", "com.vivaldi.Vivaldi"),
        ("Arc", "Arc/User Data", "company.thebrowser.Browser"),
        ("Opera", "com.operasoftware.Opera", "com.operasoftware.Opera"),
    ]

    /// Whether macOS knows an app with this bundle identifier.
    static func applicationIsInstalled(_ bundleID: String) -> Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil
    }

    static var applicationSupportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
    }

    static func detectedBrowsers(applicationSupport: URL,
                                 isInstalled: (String) -> Bool = { _ in true }) -> [Browser] {
        knownBrowsers.compactMap { entry in
            guard isInstalled(entry.bundleID) else { return nil }
            let root = applicationSupport.appendingPathComponent(entry.profileRoot, isDirectory: true)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory),
                  isDirectory.boolValue
            else { return nil }
            let directory = root.appendingPathComponent("NativeMessagingHosts", isDirectory: true)
            return Browser(
                name: entry.name,
                bundleID: entry.bundleID,
                manifestDirectory: directory,
                isInstalled: manifestIsValid(at: directory.appendingPathComponent(manifestFileName))
            )
        }
    }

    @discardableResult
    static func install(hostExecutable: URL, applicationSupport: URL,
                        isInstalled: (String) -> Bool = { _ in true }) throws -> [Browser] {
        let path = hostExecutable.standardizedFileURL.path
        var isDirectory: ObjCBool = false
        guard path.hasPrefix("/"),
              FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              FileManager.default.isExecutableFile(atPath: path)
        else { throw InstallError.hostExecutableMissing(path) }

        let data = try manifestData(hostExecutablePath: path)
        var failures: [InstallError.Failure] = []
        for browser in detectedBrowsers(applicationSupport: applicationSupport, isInstalled: isInstalled) {
            do {
                try FileManager.default.createDirectory(
                    at: browser.manifestDirectory,
                    withIntermediateDirectories: true
                )
                try data.write(
                    to: browser.manifestDirectory.appendingPathComponent(manifestFileName),
                    options: .atomic
                )
            } catch {
                failures.append(.init(browser: browser.name, reason: error.localizedDescription))
            }
        }
        guard failures.isEmpty else { throw InstallError.failed(failures) }
        return detectedBrowsers(applicationSupport: applicationSupport, isInstalled: isInstalled)
    }

    static func uninstall(applicationSupport: URL) throws {
        var failures: [InstallError.Failure] = []
        // Every known profile, not only those of browsers that are still
        // installed: a manifest left in the profile of a deleted browser
        // would point at this app for good.
        for entry in knownBrowsers {
            let manifest = applicationSupport
                .appendingPathComponent(entry.profileRoot, isDirectory: true)
                .appendingPathComponent("NativeMessagingHosts", isDirectory: true)
                .appendingPathComponent(manifestFileName)
            guard FileManager.default.fileExists(atPath: manifest.path) else { continue }
            do {
                try FileManager.default.removeItem(at: manifest)
            } catch {
                failures.append(.init(browser: entry.name, reason: error.localizedDescription))
            }
        }
        guard failures.isEmpty else { throw InstallError.failed(failures) }
    }

    /// The standard Chrome native messaging host manifest.
    static func manifestData(hostExecutablePath: String) throws -> Data {
        let manifest: [String: Any] = [
            "name": hostName,
            "description": "Connects the Crosspoint browser extension to the Crosspoint app.",
            "path": hostExecutablePath,
            "type": "stdio",
            "allowed_origins": ["chrome-extension://\(extensionID)/"],
        ]
        return try JSONSerialization.data(
            withJSONObject: manifest,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
    }

    /// True if the file is our manifest, lets our extension in, and its
    /// `path` is an existing executable: everything the browser needs to
    /// start the host.
    static func manifestIsValid(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data),
              let manifest = object as? [String: Any],
              manifest["name"] as? String == hostName,
              manifest["type"] as? String == "stdio",
              let origins = manifest["allowed_origins"] as? [String],
              origins.contains("chrome-extension://\(extensionID)/"),
              let path = manifest["path"] as? String,
              path.hasPrefix("/")
        else { return false }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
    }
}
