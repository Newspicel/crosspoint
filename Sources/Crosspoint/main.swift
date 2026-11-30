import AppKit
import AudioPlatform
import SwiftUI

/// Sent by `Crosspoint --status` to the running instance.
let statusRequest = Notification.Name("app.crosspoint.Crosspoint.statusRequest")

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
        DistributedNotificationCenter.default().addObserver(
            forName: statusRequest, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.writeLiveReport() }
        }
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
                        notice: arguments.contains("--notice"),
                        lampTest: arguments.contains("--lamp-test"),
                        accent: arguments.firstIndex(of: "--accent")
                            .flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil },
                        update: arguments.contains("--update"),
                        whole: arguments.contains("--whole"),
                        dark: !arguments.contains("--light"))
    }
    exit(0)
}

if arguments.contains("--measure") {
    // Prints the panel size the content reports and the size it needs.
    MainActor.assumeIsolated {
        for notice in [false, true] {
            let result = Snapshot.measure(notice: notice)
            print(notice ? "with warning:   " : "without warning:",
                  "reported \(Int(result.reported.width))x\(Int(result.reported.height)),",
                  "needed \(Int(result.needed.width))x\(Int(result.needed.height))")
        }
    }
    exit(0)
}

if arguments.contains("--measure-live") {
    // Clicks through the panel's pages while the app's own event loop runs
    // and reports whether the panel's content kept the window's size.
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    MainActor.assumeIsolated { Snapshot.measureLive() }
}

if arguments.contains("--measure-switch") {
    // Opens the panel with sample content, switches pages and reports
    // every screen update where the panel had the wrong size.
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    print(MainActor.assumeIsolated { Snapshot.measureSwitch() })
    exit(0)
}

if arguments.contains("--status") {
    // Asks the running Crosspoint what it is recording right now and prints it.
    let file = AppModel.supportDirectory.appendingPathComponent("status.txt")
    try? FileManager.default.removeItem(at: file)
    DistributedNotificationCenter.default().postNotificationName(statusRequest, object: nil, deliverImmediately: true)
    for _ in 0..<20 {
        usleep(100_000)
        if let text = try? String(contentsOf: file, encoding: .utf8) {
            print(text, terminator: "")
            exit(0)
        }
    }
    print("Crosspoint is not running, or did not answer.")
    exit(1)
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
