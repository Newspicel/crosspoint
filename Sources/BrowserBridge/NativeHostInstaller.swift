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

    /// Only browsers whose profile directory exists.
    public static func detectedBrowsers() -> [Browser] {
        detectedBrowsers(applicationSupport: applicationSupportDirectory)
    }

    /// Writes `app.crosspoint.bridge.json` into every detected browser and
    /// returns them with their new state.
    @discardableResult
    public static func install(hostExecutable: URL) throws -> [Browser] {
        try install(hostExecutable: hostExecutable, applicationSupport: applicationSupportDirectory)
    }

    /// Removes our manifest from every detected browser.
    public static func uninstall() throws {
        try uninstall(applicationSupport: applicationSupportDirectory)
    }

    // MARK: Internals (the root directory is a parameter so tests stay out of real profiles)

    static let manifestFileName = hostName + ".json"

    /// Profile roots relative to `~/Library/Application Support`.
    /// `NativeMessagingHosts` lives directly inside each.
    static let knownBrowsers: [(name: String, profileRoot: String)] = [
        ("Google Chrome", "Google/Chrome"),
        ("Google Chrome Beta", "Google/Chrome Beta"),
        ("Google Chrome Canary", "Google/Chrome Canary"),
        ("Chromium", "Chromium"),
        ("Helium", "net.imput.helium"),
        ("Brave", "BraveSoftware/Brave-Browser"),
        ("Microsoft Edge", "Microsoft Edge"),
        ("Vivaldi", "Vivaldi"),
        ("Arc", "Arc/User Data"),
        ("Opera", "com.operasoftware.Opera"),
    ]

    static var applicationSupportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
    }

    static func detectedBrowsers(applicationSupport: URL) -> [Browser] {
        knownBrowsers.compactMap { entry in
            let root = applicationSupport.appendingPathComponent(entry.profileRoot, isDirectory: true)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory),
                  isDirectory.boolValue
            else { return nil }
            let directory = root.appendingPathComponent("NativeMessagingHosts", isDirectory: true)
            return Browser(
                name: entry.name,
                manifestDirectory: directory,
                isInstalled: manifestIsValid(at: directory.appendingPathComponent(manifestFileName))
            )
        }
    }

    @discardableResult
    static func install(hostExecutable: URL, applicationSupport: URL) throws -> [Browser] {
        let path = hostExecutable.standardizedFileURL.path
        var isDirectory: ObjCBool = false
        guard path.hasPrefix("/"),
              FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              FileManager.default.isExecutableFile(atPath: path)
        else { throw InstallError.hostExecutableMissing(path) }

        let data = try manifestData(hostExecutablePath: path)
        var failures: [InstallError.Failure] = []
        for browser in detectedBrowsers(applicationSupport: applicationSupport) {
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
        return detectedBrowsers(applicationSupport: applicationSupport)
    }

    static func uninstall(applicationSupport: URL) throws {
        var failures: [InstallError.Failure] = []
        for browser in detectedBrowsers(applicationSupport: applicationSupport) {
            let manifest = browser.manifestDirectory.appendingPathComponent(manifestFileName)
            guard FileManager.default.fileExists(atPath: manifest.path) else { continue }
            do {
                try FileManager.default.removeItem(at: manifest)
            } catch {
                failures.append(.init(browser: browser.name, reason: error.localizedDescription))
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

    /// True if the file is our manifest and its `path` is an existing executable.
    static func manifestIsValid(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data),
              let manifest = object as? [String: Any],
              manifest["name"] as? String == hostName,
              let path = manifest["path"] as? String,
              path.hasPrefix("/")
        else { return false }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
    }
}
