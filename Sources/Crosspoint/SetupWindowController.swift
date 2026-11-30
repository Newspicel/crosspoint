import AppKit
import SwiftUI

/// The setup guide's window. A normal window rather than part of the menu
/// bar panel: the guide sends the user to system prompts and to System
/// Settings, and the panel closes as soon as something else is clicked.
///
/// While it is open Crosspoint behaves like a regular app, with a Dock icon
/// and a place in the app switcher, so the window can be found again after
/// it got buried. When it closes the app goes back to living in the menu
/// bar only.
@MainActor
final class SetupWindowController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private let onFinish: () -> Void
    private var window: NSWindow?

    init(model: AppModel, onFinish: @escaping () -> Void) {
        self.model = model
        self.onFinish = onFinish
    }

    /// Open, even when minimised or behind other windows.
    var isOpen: Bool { window != nil }

    func show() {
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.mainMenu = Self.mainMenu()

        let hosting = NSHostingView(rootView: SetupView(model: model) { [weak self] in
            SystemIntegration.didCompleteSetup = true
            self?.close()
            self?.onFinish()
        })
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        hosting.wantsLayer = true
        hosting.layer?.masksToBounds = true

        let glass = NSGlassEffectView()
        glass.tintColor = NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return dark ? NSColor(white: 0.08, alpha: 0.55) : NSColor(white: 1, alpha: 0.6)
        }
        glass.contentView = hosting

        let window = NSWindow(contentRect: NSRect(origin: .zero, size: SetupView.size),
                              styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "Set up Crosspoint"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.backgroundColor = .clear
        window.isOpaque = false
        window.standardWindowButton(.zoomButton)?.isEnabled = false
        window.isReleasedWhenClosed = false
        window.contentView = glass
        window.delegate = self
        window.center()
        self.window = window

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        // Closing the guide early counts as seen; it is one click away in Settings.
        SystemIntegration.didCompleteSetup = true
        window = nil
        // Back to a menu bar app: no Dock icon, no main menu.
        NSApp.mainMenu = nil
        NSApp.setActivationPolicy(.accessory)
    }

    /// The few menus a regular app is expected to have.
    private static func mainMenu() -> NSMenu {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Hide Crosspoint", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Crosspoint", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.windowsMenu = windowMenu
        return main
    }
}
