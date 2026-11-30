import AppKit
import BrowserBridge
import Foundation
import ServiceManagement

/// Things that reach outside the app: login item, driver, browser bridge.
@MainActor
enum SystemIntegration {
    // MARK: Login item

    static var isRunningFromBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    static var launchesAtLogin: Bool {
        SMAppService.mainApp.status == .enabled
    }

    @discardableResult
    static func setLaunchAtLogin(_ enabled: Bool) -> Bool {
        guard isRunningFromBundle else { return false }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            return true
        } catch {
            NSLog("Crosspoint: login item change failed: \(error.localizedDescription)")
            return false
        }
    }

    /// Turns "launch at login" on once, the first time the app runs.
    static func enableLaunchAtLoginOnFirstRun() {
        let key = "didSetUpLoginItem"
        guard isRunningFromBundle, !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        setLaunchAtLogin(true)
    }

    // MARK: Driver

    static let installedDriverPath = "/Library/Audio/Plug-Ins/HAL/CrosspointDriver.driver"

    static var bundledDriver: URL? {
        let url = Bundle.main.resourceURL?.appendingPathComponent("CrosspointDriver.driver")
        return url.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }

    static var isDriverInstalled: Bool {
        FileManager.default.fileExists(atPath: installedDriverPath)
    }

    /// Copies the driver into the system and restarts the audio daemon.
    /// macOS asks for an administrator password; nothing runs without it.
    /// Returns an error message, or `nil` on success or when cancelled.
    static func installDriver() async -> String? {
        guard let bundled = bundledDriver else { return "This build does not contain the driver." }
        let source = shellQuoted(bundled.path)
        let target = shellQuoted(installedDriverPath)
        // The signature is checked first: the audio server refuses a driver
        // that fails it, and the working copy should not be removed for one.
        return await runPrivileged("""
        /usr/bin/codesign --verify --strict \(source) && \
        /bin/rm -rf \(target) && \
        /bin/mkdir -p /Library/Audio/Plug-Ins/HAL && \
        /bin/cp -R \(source) \(target) && \
        /usr/sbin/chown -R root:wheel \(target) && \
        /usr/bin/killall coreaudiod
        """)
    }

    static func uninstallDriver() async -> String? {
        await runPrivileged("/bin/rm -rf \(shellQuoted(installedDriverPath)) && /usr/bin/killall coreaudiod")
    }

    /// A path as one word of a shell command, whatever it contains. The app
    /// can sit in a folder with an apostrophe in its name, and this command
    /// runs as root.
    static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Runs a shell command as administrator through the system's own
    /// password dialog. Off the main thread, so the app stays responsive
    /// while the dialog is up.
    private static func runPrivileged(_ command: String) async -> String? {
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-e", script]
                let errors = Pipe()
                process.standardError = errors
                process.standardOutput = Pipe()
                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: error.localizedDescription)
                    return
                }
                let data = errors.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                guard process.terminationStatus != 0 else {
                    continuation.resume(returning: nil)
                    return
                }
                let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                // -128: the password dialog was cancelled. Not an error.
                continuation.resume(returning: message.contains("-128") ? nil : (message.isEmpty ? "The command failed." : message))
            }
        }
    }

    // MARK: Browser bridge

    static var bridgeExecutable: URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/CrosspointBridge")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    static var bundledExtension: URL? {
        let url = Bundle.main.resourceURL?.appendingPathComponent("Extension")
        return url.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }

    /// Registers the native messaging host with every Chromium browser found.
    static func installBridge() -> String? {
        guard let executable = bridgeExecutable else { return "This build does not contain the bridge helper." }
        do {
            try NativeHostInstaller.install(hostExecutable: executable)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Where the extension lives outside the app bundle. Browsers load an
    /// unpacked extension from a normal folder and keep reading it from
    /// there, so this copy is also how the extension gets updated.
    static var extensionFolder: URL {
        AppModel.supportDirectory.appendingPathComponent("Extension", isDirectory: true)
    }

    /// Copies the bundled extension to `extensionFolder` when it is missing
    /// or differs from the bundled one.
    @discardableResult
    static func syncExtensionFolder() -> String? {
        guard let source = bundledExtension else { return "This build does not contain the extension." }
        let files = FileManager.default
        let target = extensionFolder
        if extensionFolder(target, matches: source) { return nil }
        do {
            try files.createDirectory(at: AppModel.supportDirectory, withIntermediateDirectories: true)
            // Copied next to the folder first and moved into place, so a
            // copy that fails half way leaves the browser the extension it has.
            let staging = target.deletingLastPathComponent()
                .appendingPathComponent(target.lastPathComponent + ".new", isDirectory: true)
            if files.fileExists(atPath: staging.path) { try files.removeItem(at: staging) }
            try files.copyItem(at: source, to: staging)
            if files.fileExists(atPath: target.path) { try files.removeItem(at: target) }
            try files.moveItem(at: staging, to: target)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Whether the folder holds exactly the bundled extension: every file
    /// with the same content, since a change to any one has to reach the
    /// browser, and none that the bundle no longer has, since the browser
    /// would go on loading it.
    private static func extensionFolder(_ target: URL, matches source: URL) -> Bool {
        let files = FileManager.default
        guard let names = try? files.subpathsOfDirectory(atPath: source.path), !names.isEmpty else { return false }
        // Not ours to judge: what Finder leaves behind (".DS_Store") and
        // what the browser keeps for itself ("_metadata").
        let installed = (try? files.subpathsOfDirectory(atPath: target.path)) ?? []
        let leftovers = Set(installed).subtracting(names).filter { name in
            !name.split(separator: "/").contains { $0.hasPrefix(".") } && !name.hasPrefix("_")
        }
        guard leftovers.isEmpty else { return false }
        return names.allSatisfy { name in
            let bundled = source.appendingPathComponent(name).path
            var isDirectory: ObjCBool = false
            guard files.fileExists(atPath: bundled, isDirectory: &isDirectory) else { return false }
            if isDirectory.boolValue { return true }
            return files.contentsEqual(atPath: bundled, andPath: target.appendingPathComponent(name).path)
        }
    }

    /// Shows the extension folder in Finder, ready to be dragged.
    static func exportExtension() -> String? {
        if let problem = syncExtensionFolder() { return problem }
        NSWorkspace.shared.activateFileViewerSelecting([extensionFolder])
        return nil
    }

    /// Everything about the browser connection that needs no click: the
    /// helper registration in every installed browser and the extension
    /// folder. Returns an error message, or `nil`.
    @discardableResult
    static func prepareBrowsers() -> String? {
        let problem = installBridge() ?? syncExtensionFolder()
        if problem == nil { UserDefaults.standard.set(true, forKey: "didPrepareBrowsers") }
        return problem
    }

    /// Keeps an existing browser setup working after the app was moved or
    /// updated. Does nothing if the user never set browsers up.
    static func refreshBrowserSetup() {
        // "Set up before" is read from what is there, not only from our own
        // flag: the folder or a registered browser is proof enough.
        let wasSetUp = UserDefaults.standard.bool(forKey: "didPrepareBrowsers")
            || FileManager.default.fileExists(atPath: extensionFolder.path)
            || NativeHostInstaller.detectedBrowsers().contains(where: \.isInstalled)
        guard wasSetUp else { return }
        prepareBrowsers()
    }

    /// Version of the extension inside the app bundle.
    static var bundledExtensionVersion: String? {
        guard let manifest = bundledExtension?.appendingPathComponent("manifest.json"),
              let data = try? Data(contentsOf: manifest),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return json["version"] as? String
    }

    /// Opens the browser's own extensions page, where "Load unpacked" lives.
    static func openExtensionsPage(of browser: NativeHostInstaller.Browser) {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: browser.bundleID),
              let page = URL(string: "chrome://extensions")
        else { return }
        NSWorkspace.shared.open([page], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: Setup guide

    static var didCompleteSetup: Bool {
        get { UserDefaults.standard.bool(forKey: "didCompleteSetup") }
        set { UserDefaults.standard.set(newValue, forKey: "didCompleteSetup") }
    }
}
