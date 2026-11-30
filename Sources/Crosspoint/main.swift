import AppKit
import AudioPlatform
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: AppModel!
    private var statusItem: StatusItemController!
    private var setup: SetupWindowController!

    func applicationDidFinishLaunching(_ notification: Notification) {
        model = AppModel()
        setup = SetupWindowController(model: model) { [weak self] in self?.statusItem.show() }
        statusItem = StatusItemController(model: model) { [weak self] in self?.setup.show() }
        SystemIntegration.enableLaunchAtLoginOnFirstRun()
        SystemIntegration.refreshBrowserSetup()
        if !SystemIntegration.didCompleteSetup || CommandLine.arguments.contains("--setup") {
            setup.show()
        } else if CommandLine.arguments.contains("--show") {
            statusItem.show()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Releases every tap, so no app is left muted.
        model?.shutdown()
    }

    /// A click on the Dock icon, which only exists while the guide is open.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if setup?.isOpen == true {
            setup.show()
        } else {
            statusItem?.show()
        }
        return false
    }
}

let arguments = CommandLine.arguments
if let index = arguments.firstIndex(of: "--snapshot"), index + 1 < arguments.count {
    // Renders the panel with sample content to a PNG and exits.
    MainActor.assumeIsolated {
        let step = arguments.firstIndex(of: "--setup-step")
            .flatMap { $0 + 1 < arguments.count ? Int(arguments[$0 + 1]) : nil }
            .flatMap(SetupStep.init(rawValue:))
        Snapshot.render(to: URL(fileURLWithPath: arguments[index + 1]),
                        settings: arguments.contains("--settings"), setupStep: step,
                        columnControls: arguments.contains("--column-controls"),
                        silentMicrophone: arguments.contains("--silent-microphone"),
                        dark: !arguments.contains("--light"))
    }
    exit(0)
}

if arguments.contains("--measure") {
    // Prints the panel size the content reports and the size it needs.
    MainActor.assumeIsolated {
        for silent in [false, true] {
            let result = Snapshot.measure(silentMicrophone: silent)
            print(silent ? "with warning:   " : "without warning:",
                  "reported \(Int(result.reported.width))x\(Int(result.reported.height)),",
                  "needed \(Int(result.needed.width))x\(Int(result.needed.height))")
        }
    }
    exit(0)
}

if arguments.contains("--diagnose") {
    print(AudioEngine.diagnosticReport())
    exit(0)
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
// A menu bar app: no Dock icon, no main menu.
app.setActivationPolicy(.accessory)
app.run()
