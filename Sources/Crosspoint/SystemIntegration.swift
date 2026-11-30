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
    static func installDriver() -> String? {
        guard let source = bundledDriver else { return "This build does not contain the driver." }
        return runPrivileged("""
        /bin/rm -rf '\(installedDriverPath)' && \
        /bin/mkdir -p /Library/Audio/Plug-Ins/HAL && \
        /bin/cp -R '\(source.path)' '\(installedDriverPath)' && \
        /usr/sbin/chown -R root:wheel '\(installedDriverPath)' && \
        /usr/bin/killall coreaudiod
        """)
    }

    static func uninstallDriver() -> String? {
        runPrivileged("/bin/rm -rf '\(installedDriverPath)' && /usr/bin/killall coreaudiod")
    }

    private static func runPrivileged(_ command: String) -> String? {
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = NSAppleScript(source: "do shell script \"\(escaped)\" with administrator privileges")
        var error: NSDictionary?
        script?.executeAndReturnError(&error)
        guard let error else { return nil }
        // -128: the user cancelled the password prompt.
        if (error[NSAppleScript.errorNumber] as? Int) == -128 { return nil }
        return error[NSAppleScript.errorMessage] as? String ?? "The command failed."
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

    /// Browsers load unpacked extensions from a normal folder, so copy ours
    /// out of the app bundle and show it.
    static func exportExtension() -> String? {
        guard let source = bundledExtension else { return "This build does not contain the extension." }
        let target = AppModel.supportDirectory.appendingPathComponent("Extension")
        do {
            try FileManager.default.createDirectory(at: AppModel.supportDirectory, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: target.path) {
                try FileManager.default.removeItem(at: target)
            }
            try FileManager.default.copyItem(at: source, to: target)
            NSWorkspace.shared.activateFileViewerSelecting([target])
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}
