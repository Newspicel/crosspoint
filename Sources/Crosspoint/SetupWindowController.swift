import AppKit
import SwiftUI

/// The setup guide's window. A normal window rather than part of the menu
/// bar panel: the guide sends the user to system prompts and to System
/// Settings, and the panel closes as soon as something else is clicked.
@MainActor
final class SetupWindowController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private let onFinish: () -> Void
    private var window: NSWindow?

    init(model: AppModel, onFinish: @escaping () -> Void) {
        self.model = model
        self.onFinish = onFinish
    }

    var isVisible: Bool { window?.isVisible ?? false }

    func show() {
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        let hosting = NSHostingView(rootView: SetupView(model: model) { [weak self] in
            SystemIntegration.didCompleteSetup = true
            self?.close()
            self?.onFinish()
        })
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []

        let glass = NSGlassEffectView()
        glass.tintColor = NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return dark ? NSColor(white: 0.08, alpha: 0.55) : NSColor(white: 1, alpha: 0.6)
        }
        glass.contentView = hosting

        let window = NSWindow(contentRect: NSRect(origin: .zero, size: SetupView.size),
                              styleMask: [.titled, .closable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "Set up Crosspoint"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.backgroundColor = .clear
        window.isOpaque = false
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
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
    }
}
