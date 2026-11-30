import AppKit
import os
import SwiftUI

private let panelLog = Logger(subsystem: "app.crosspoint", category: "panel")

/// The floating panel. Borderless and non-activating, so opening it does
/// not take focus away from the app the user is working in.
final class MatrixPanel: NSPanel {
    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                   styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                   backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .statusBar
        backgroundColor = .clear
        isOpaque = false
        // macOS would draw this shadow as a square rectangle around the
        // rounded glass. `PanelContainerView` draws a rounded one instead.
        hasShadow = false
        hidesOnDeactivate = false
        isMovableByWindowBackground = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { true }
}

/// The panel's content view: the glass, inset from the window edge, with a
/// soft shadow in the shape of the glass drawn in the margin around it.
final class PanelContainerView: NSView {
    /// Room around the glass for the shadow. It has to be larger than the
    /// shadow's reach (about 2.5 times its radius, plus its offset), or the
    /// shadow ends in a straight line at the window edge.
    static let margin: CGFloat = 44
    private static let shadowRadius: CGFloat = 12
    private static let shadowDrop: CGFloat = 5

    let glass = NSGlassEffectView()
    /// How often a size other than the window's was asked for and refused.
    /// Zero in a healthy run; `--measure-live` checks that.
    private(set) var refusedSizes = 0
    /// A click in the shadow margin counts as a click outside the panel.
    var onOutsideClick: (() -> Void)?

    private let shadowLayer = CALayer()
    private let shadowMask = CAShapeLayer()

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        shadowLayer.shadowColor = NSColor.black.cgColor
        shadowLayer.shadowOpacity = 0.26
        shadowLayer.shadowRadius = Self.shadowRadius
        shadowLayer.shadowOffset = CGSize(width: 0, height: -Self.shadowDrop)
        assert(Self.shadowRadius * 2.5 + Self.shadowDrop < Self.margin, "the shadow would be cut off")
        shadowMask.fillRule = .evenOdd
        shadowLayer.mask = shadowMask
        layer?.addSublayer(shadowLayer)
        glass.cornerRadius = Layout.corner
        addSubview(glass)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    private var glassFrame: NSRect { bounds.insetBy(dx: Self.margin, dy: Self.margin) }

    // The panel is resized by setting the window frame, which does not run a
    // layout pass by itself, so the glass is placed on every size change.
    //
    // This view is the window's content and always has the window's size.
    // Before it was pinned to the window's edges (see where the panel gets
    // its content), a page switch left it with the change in size applied
    // a second time, with the glass and everything in it laid out for
    // that. Should anything ask for another size again, it is overruled
    // here and noted in the log.
    override func setFrameSize(_ newSize: NSSize) {
        var size = newSize
        if let wanted = sizeOfWindow, wanted != newSize {
            panelLog.error("Panel content was given \(newSize.width, privacy: .public)x\(newSize.height, privacy: .public), window is \(wanted.width, privacy: .public)x\(wanted.height, privacy: .public)")
            size = wanted
            refusedSizes += 1
        }
        super.setFrameSize(size)
        arrange()
    }

    /// The size this view has to have, while it is a window's content.
    private var sizeOfWindow: NSSize? {
        guard let window, window.contentView === self else { return nil }
        return window.contentRect(forFrameRect: window.frame).size
    }

    /// Puts the view and the glass back to the window's size if anything
    /// moved them. Returns `true` if it had to.
    @discardableResult
    func matchWindow() -> Bool {
        guard let wanted = sizeOfWindow else { return false }
        let moved = frame != NSRect(origin: .zero, size: wanted) || glass.frame != glassFrame
        if frame != NSRect(origin: .zero, size: wanted) {
            panelLog.error("Panel content was at \(self.frame.debugDescription, privacy: .public), window is \(wanted.width, privacy: .public)x\(wanted.height, privacy: .public)")
            frame = NSRect(origin: .zero, size: wanted)
        }
        if glass.frame != glassFrame { arrange() }
        return moved
    }

    override func layout() {
        super.layout()
        arrange()
    }

    private func arrange() {
        glass.frame = glassFrame
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let shape = CGPath(roundedRect: glassFrame, cornerWidth: Layout.corner, cornerHeight: Layout.corner,
                           transform: nil)
        shadowLayer.frame = bounds
        shadowLayer.shadowPath = shape
        // Only the part outside the glass: under it the shadow would darken
        // the glass itself.
        let outside = CGMutablePath()
        outside.addRect(bounds)
        outside.addPath(shape)
        shadowMask.frame = bounds
        shadowMask.path = outside
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = superview.map { convert(point, from: $0) } ?? point
        return glassFrame.contains(local) ? super.hitTest(point) : self
    }

    override func mouseDown(with event: NSEvent) {
        // A click on an empty part of the panel is not handled by anything
        // inside it and travels up to here. Only a click in the shadow margin
        // is a click outside.
        guard !glassFrame.contains(convert(event.locationInWindow, from: nil)) else { return }
        onOutsideClick?()
    }
}

@MainActor
final class StatusItemController: NSObject {
    private let model: AppModel
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let panel = MatrixPanel()
    private var hosting: NSHostingView<PanelRootView>!
    private var outsideClickMonitor: Any?
    /// When the menu bar last began or ended a session for the panel.
    private var lastSessionChange = Date.distantPast
    /// When a click on the icon last closed the panel. Should the menu bar
    /// take the rest of that same click for a new one, the panel must not
    /// open again.
    private var closedByIconClick = Date.distantPast
    /// When the panel last opened.
    private var openedAt = Date.distantPast
    /// How long after the panel opened or closed another click on the icon
    /// is taken for the second half of a double click and does nothing, so
    /// that a double click opens the panel instead of opening and closing
    /// it. The system's own double-click time, within sensible bounds.
    private var cooldown: TimeInterval { min(max(NSEvent.doubleClickInterval, 0.3), 0.6) }
    /// Set while the icon's selected look is ours to keep up, not the menu bar's.
    private var highlightIsOurs = false
    private var showAttempts = 0
    private var contentSize: CGSize = .zero
    private var layoutScheduled = false
    /// Where the panel hangs while it is open: the icon's centre, the edge
    /// under the menu bar, and the screen to stay inside. Captured when the
    /// panel opens, so the panel cannot wander while its content resizes.
    private var anchor: (x: CGFloat, top: CGFloat, bounds: NSRect)?

    private let openSetup: () -> Void
    let navigation = PanelNavigation()

    /// For the switch measurement: gives the panel's content the size it
    /// would have if a change in size were applied twice, and says whether
    /// the glass came out of it at its proper size.
    func survivesAWrongContentSize() -> Bool {
        guard let container = panel.contentView as? PanelContainerView else { return false }
        let proper = container.glass.frame
        container.setFrameSize(NSSize(width: container.frame.width - 147, height: container.frame.height + 340))
        return container.glass.frame == proper && container.frame.size == panel.frame.size
    }

    /// Size of the glass right now, for the switch measurement: of the view
    /// itself, not what the window's size says it should be.
    var glassSize: CGSize {
        (panel.contentView as? PanelContainerView)?.glass.frame.size ?? .zero
    }

    init(model: AppModel, openSetup: @escaping () -> Void) {
        self.model = model
        self.openSetup = openSetup
        super.init()

        if let button = statusItem.button {
            button.image = Self.menuBarImage()
            button.setAccessibilityLabel("Crosspoint")
            button.target = self
            button.action = #selector(statusItemClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        // The menu bar opens and closes the panel: see the extension at the
        // end of this file.
        statusItem.expandedInterfaceDelegate = self

        hosting = NSHostingView(rootView: PanelRootView(
            model: model,
            close: { [weak self] in self?.close() },
            quit: { NSApp.terminate(nil) },
            openSetup: { [weak self] in
                self?.close()
                self?.openSetup()
            },
            onSizeChange: { [weak self] size in self?.contentSizeChanged(size) },
            navigation: navigation))
        // The panel is sized by `layoutPanel` alone. Left to its defaults the
        // hosting view also resizes the window through Auto Layout, which
        // keeps the bottom edge in place and lets the panel sink.
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        // Belt and braces for the rounded shape: AppKit-backed parts of the
        // content (scroll views) are clipped by the layer as well.
        hosting.wantsLayer = true
        hosting.layer?.cornerRadius = Layout.corner
        hosting.layer?.cornerCurve = .continuous
        hosting.layer?.masksToBounds = true

        // The system's own glass, as the panels of its menu bar items have
        // it: nothing mixed in. It adapts to what is behind it by itself.
        let container = PanelContainerView()
        container.glass.style = .regular
        container.glass.contentView = hosting
        container.onOutsideClick = { [weak self] in
            guard let self, !self.model.isPinned else { return }
            self.close()
        }
        panel.contentView = container
        // The content is pinned to the window's edges instead of following
        // it by autoresizing. The panel is resized while its content is
        // being laid out (the size report arrives in that pass, and waiting
        // for the next one shows a frame at the old size). Autoresizing
        // remembers the content's size as an offset from the window's, and
        // an offset taken in the middle of that resize is the change in
        // size itself, so the next layout applied the change a second time.
        // Edges have no offset to get wrong.
        if let frameView = container.superview {
            container.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                container.leadingAnchor.constraint(equalTo: frameView.leadingAnchor),
                container.trailingAnchor.constraint(equalTo: frameView.trailingAnchor),
                container.topAnchor.constraint(equalTo: frameView.topAnchor),
                container.bottomAnchor.constraint(equalTo: frameView.bottomAnchor),
            ])
        }
        panel.delegate = self
        // Measure the content once now, so the first open already knows its size.
        hosting.layoutSubtreeIfNeeded()
    }

    /// The menu bar glyph: a small pin matrix with one diagonal connected.
    private static func menuBarImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.setFill()
            for row in 0..<3 {
                for column in 0..<3 {
                    let connected = row == column
                    let radius: CGFloat = connected ? 2.6 : 1.1
                    let center = NSPoint(x: 3.5 + CGFloat(column) * 5.5, y: 3.5 + CGFloat(2 - row) * 5.5)
                    NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius,
                                                width: radius * 2, height: radius * 2)).fill()
                }
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    /// Fading out counts as hidden: a click in that moment opens the panel
    /// again instead of being swallowed.
    var isVisible: Bool { panel.isVisible && !isHiding }
    private var isHiding: Bool { hiding != nil }
    /// Which fade-out is running, if one is. Each gets a number, so the end
    /// of one that was overtaken (opened again, then closed again) does not
    /// cut the later one short.
    private var hiding: Int?
    private var fades = 0

    /// The button's own action. On macOS 27 a click on the icon reaches the
    /// panel as an expanded-interface session (see the end of this file),
    /// which is what opens and closes it and keeps the icon selected. This
    /// only acts where no session is involved: the right-click menu, and a
    /// click that arrives without one.
    @objc private func statusItemClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showMenu()
            return
        }
        guard statusItem.expandedInterfaceSession == nil,
              Date().timeIntervalSince(lastSessionChange) > 0.5
        else {
            panelLog.notice("Icon: button action left to the menu bar's session")
            return
        }
        // The same double-click rule as with a session.
        if isVisible ? Date().timeIntervalSince(openedAt) < cooldown
                     : Date().timeIntervalSince(closedByIconClick) < cooldown {
            panelLog.notice("Icon: second click of a double click, nothing changes")
            return
        }
        panelLog.notice("Icon: button action without a session, panel \(self.isVisible ? "closes" : "opens", privacy: .public)")
        if isVisible { closedByIconClick = Date() }
        togglePanel()
        // The button takes its highlight away when its action returns.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.highlightIsOurs else { return }
            self.statusItem.button?.highlight(true)
        }
    }

    /// For the measurement: the panel's window and content sizes, and how
    /// often the content was asked to take a size other than the window's.
    var panelGeometry: (window: CGSize, content: CGSize, refused: Int) {
        let container = panel.contentView as? PanelContainerView
        return (panel.frame.size, container?.frame.size ?? .zero, container?.refusedSizes ?? 0)
    }

    /// For the measurement: a click inside the panel, at a point measured
    /// from the top left of the glass, queued like one from the mouse.
    func clickInPanel(x: CGFloat, y: CGFloat) {
        let margin = PanelContainerView.margin
        let point = NSPoint(x: margin + x, y: panel.frame.height - margin - y)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                              timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: panel.windowNumber, context: nil, eventNumber: 0,
                                              clickCount: 1, pressure: 1) {
                NSApp.postEvent(event, atStart: false)
            }
        }
    }

    /// For the measurement: whether the icon shows as selected.
    var statusItemIsHighlighted: Bool { statusItem.button?.isHighlighted ?? false }

    /// For the measurement: a click delivered to the icon's button. This
    /// exercises the button's own action only. A real click comes through
    /// the menu bar, which this process cannot imitate.
    func clickStatusItem() {
        guard let window = statusItem.button?.window else { return }
        func event(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: NSPoint(x: window.frame.width / 2, y: window.frame.height / 2),
                               modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                               clickCount: 1, pressure: 1)
        }
        guard let down = event(.leftMouseDown), let up = event(.leftMouseUp) else { return }
        // The button follows the mouse until it comes up, taking that event
        // from the queue, so it has to be waiting there already.
        NSApp.postEvent(up, atStart: false)
        NSApp.sendEvent(down)
    }

    private func showMenu() {
        // A right-click may have begun a session of its own; the menu is
        // what was asked for.
        if statusItem.expandedInterfaceSession != nil, Date().timeIntervalSince(lastSessionChange) < 0.5 {
            statusItem.expandedInterfaceSession?.cancel()
            hide(animated: false)
        }
        let menu = NSMenu()
        menu.addItem(withTitle: isVisible ? "Hide Crosspoint" : "Show Crosspoint",
                     action: #selector(togglePanel), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Setup Guide…", action: #selector(showSetup), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Crosspoint", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func showSetup() {
        close()
        openSetup()
    }

    @objc private func togglePanel() {
        isVisible ? close() : show()
    }

    /// Closes the panel for a reason of our own (a click elsewhere, Escape,
    /// the setup guide): the menu bar is told that its session is over, so
    /// the icon stops looking selected.
    func close() {
        statusItem.expandedInterfaceSession?.cancel()
        hide()
    }

    func show() {
        // Right after launch macOS has not placed the icon yet and the content
        // has not been measured; wait for both, or the panel would open in
        // the wrong spot or at the wrong size.
        let iconPlaced = (statusItem.button?.window?.frame.height ?? 0) > 0
        if !iconPlaced || contentSize == .zero, showAttempts < 20 {
            showAttempts += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.show() }
            return
        }
        showAttempts = 0
        // Opening during the fade-out takes over; the fade's end must then
        // leave the panel alone.
        let interrupted = isHiding
        hiding = nil
        guard !panel.isVisible || interrupted else { return }
        openedAt = Date()
        model.panelVisibilityChanged(true)
        anchor = currentAnchor()
        layoutPanel()
        panel.alphaValue = 0
        let target = panel.frame
        panel.setFrame(target.offsetBy(dx: 0, dy: 8), display: false)
        panel.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(target, display: true)
        }
        // Inside a session the menu bar shows the icon as selected by itself.
        if statusItem.expandedInterfaceSession == nil {
            highlightIsOurs = true
            statusItem.button?.highlight(true)
        }

        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            let location = NSEvent.mouseLocation
            Task { @MainActor in
                guard let self else { return }
                // The menu bar is drawn by the system, so a click on our own
                // icon arrives here like a click in any other app.
                if let icon = self.statusItem.button?.window?.frame,
                   icon.insetBy(dx: -2, dy: -2).contains(location) {
                    if self.statusItem.expandedInterfaceSession != nil {
                        if Date().timeIntervalSince(self.openedAt) < self.cooldown {
                            panelLog.notice("Icon: second click of a double click, panel stays open")
                            return
                        }
                        // Inside a session the menu bar starts nothing new
                        // for this click and ends nothing either: closing on
                        // a second click is ours to do, pinned or not.
                        panelLog.notice("Icon: click on the icon during its session, panel closes")
                        self.closedByIconClick = Date()
                        self.close()
                    } else {
                        // Without a session the same click arrives once more
                        // as the button's action, which toggles the panel.
                        // Closing here as well would open it again.
                        panelLog.notice("Icon: click on the icon without a session, left to the button")
                    }
                    return
                }
                guard !self.model.isPinned else { return }
                self.close()
            }
        }
    }

    /// Takes the panel off the screen. `close()` is what to call for a
    /// reason of our own; this is the part both ways share.
    func hide(animated: Bool = true) {
        guard panel.isVisible, !isHiding else { return }
        fades += 1
        let fade = fades
        hiding = fade
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
        if highlightIsOurs {
            highlightIsOurs = false
            statusItem.button?.highlight(false)
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = animated ? 0.12 : 0
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.hiding == fade else { return }
                self.hiding = nil
                self.panel.orderOut(nil)
                self.model.panelVisibilityChanged(false)
            }
        })
    }

    /// The content reports a new size in the same pass in which it draws at
    /// that size, so the panel is resized right here. One pass later the
    /// screen would already have shown the new page in the old page's panel,
    /// which reads as a flicker when switching to settings and back.
    private func contentSizeChanged(_ size: CGSize) {
        contentSize = size
        if panel.isVisible { layoutPanel() }
    }

    /// Several size changes can arrive in one pass (a page switch reports
    /// more than one); place the panel once, after they have settled.
    private func scheduleLayout() {
        guard panel.isVisible, !layoutScheduled else { return }
        layoutScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.layoutScheduled = false
            if self.panel.isVisible { self.layoutPanel() }
        }
    }

    private func currentAnchor() -> (x: CGFloat, top: CGFloat, bounds: NSRect) {
        let buttonFrame = statusItem.button?.window?.frame
        let screen = statusItem.button?.window?.screen
            ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
            ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        if let buttonFrame, buttonFrame.height > 0 {
            return (buttonFrame.midX, buttonFrame.minY - 6, bounds)
        }
        return (bounds.maxX - 40, bounds.maxY - 6, bounds)
    }

    /// Hangs the panel under the menu bar icon, kept inside the screen. The
    /// top edge is what stays fixed: the panel grows and shrinks downwards.
    private func layoutPanel() {
        var size = contentSize
        if size.width < 1 || size.height < 1 {
            hosting.layoutSubtreeIfNeeded()
            size = hosting.fittingSize
        }
        guard size.width > 0, size.height > 0 else { return }
        let anchor = anchor ?? currentAnchor()

        size.height = min(size.height, anchor.top - anchor.bounds.minY - 8)
        var x = anchor.x - size.width / 2
        x = min(max(x, anchor.bounds.minX + 8), anchor.bounds.maxX - size.width - 8)
        // The window is larger than the glass by the shadow margin all round.
        let margin = PanelContainerView.margin
        let frame = NSRect(x: x.rounded() - margin, y: (anchor.top - size.height).rounded() - margin,
                           width: size.width.rounded() + 2 * margin, height: size.height.rounded() + 2 * margin)
        if frame != panel.frame {
            panel.setFrame(frame, display: true)
        }
        // The window is right; make sure what is in it agrees.
        (panel.contentView as? PanelContainerView)?.matchWindow()
    }
}

/// The menu bar's side of opening and closing. A menu bar item that shows a
/// window of its own instead of a menu tells macOS so by having this
/// delegate; macOS then treats the window like a menu: one click begins a
/// session, the icon stays selected for as long as it lasts, and a second
/// click, another menu or the keyboard ends it.
extension StatusItemController: @MainActor NSStatusItemExpandedInterfaceDelegate {
    func statusItem(_ statusItem: NSStatusItem, didBegin expandedInterfaceSession: NSStatusItemExpandedInterfaceSession) {
        lastSessionChange = Date()
        if Date().timeIntervalSince(closedByIconClick) < cooldown {
            panelLog.notice("Icon: the menu bar began a session for the click that closed the panel, turned down")
            expandedInterfaceSession.cancel()
            return
        }
        panelLog.notice("Icon: the menu bar began a session, panel \(self.isVisible ? "already open" : "opens", privacy: .public)")
        show()
    }

    func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
        lastSessionChange = Date()
        panelLog.notice("Icon: the menu bar ended the session, panel \(self.isVisible ? "closes" : "already closed", privacy: .public)")
        hide(animated: animated)
    }
}

extension StatusItemController: NSWindowDelegate {
    /// If anything else resizes the panel, put it back under the icon.
    func windowDidResize(_ notification: Notification) {
        scheduleLayout()
    }
}
