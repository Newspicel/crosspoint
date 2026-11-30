import AudioPlatform
import BrowserBridge
import SwiftUI

/// The steps of the setup guide, in the order they are shown.
enum SetupStep: Int, CaseIterable {
    case welcome, capture, devices, virtualMic, browsers, done

    var title: String {
        switch self {
        case .welcome: "Send any sound anywhere"
        case .capture: "Let Crosspoint hear your apps"
        case .devices: "Choose your devices"
        case .virtualMic: "Send sound into other apps"
        case .browsers: "A volume for every browser tab"
        case .done: "Crosspoint is ready"
        }
    }

    var text: String {
        switch self {
        case .welcome:
            "Every app and microphone is a row, every output is a column. Put a pin where two should meet, and take it out to separate them."
        case .capture:
            "macOS asks once before an app may capture the sound of others. Until then Crosspoint can list your apps, but not change their volume or send them anywhere."
        case .devices:
            "Drag them into the order you prefer and switch off the ones you never want, like a monitor's speakers or a microphone no app should ever hear. A switched-off device is closed to every other app as well."
        case .virtualMic:
            "Crosspoint Mic is a microphone every app can pick. Choose it as the input in Discord, OBS or a call, and that app gets its own column in the matrix. It hears your microphone to begin with, plus whatever else you pin to its column."
        case .browsers:
            "With a small extension, every tab that plays sound gets its own volume and mute under the browser's row. Browsers only let you add an extension by hand, so this takes two moves of yours."
        case .done:
            "It lives in the menu bar. Click the icon to open the matrix, right-click a row or a pin for more."
        }
    }
}

struct SetupView: View {
    @Bindable var model: AppModel
    /// Called when the guide is finished or closed with "Open the matrix".
    var finish: () -> Void

    @State var step: SetupStep = .welcome
    @State private var forward = true
    @State private var driverInstalled = SystemIntegration.isDriverInstalled
    @State private var installingDriver = false
    @State private var browsers = NativeHostInstaller.detectedBrowsers()
    @State private var launchAtLogin = SystemIntegration.launchesAtLogin
    @State private var message: String?
    @SwiftUI.Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let size = CGSize(width: 520, height: 610)

    var body: some View {
        VStack(spacing: 0) {
            // The product explains itself: each step shows the matrix doing
            // what the step is about.
            // The first and last step have little to do, so the picture gets
            // the room instead of leaving it blank.
            MatrixSketch(step: step)
                .scaleEffect(step == .welcome ? 1.45 : 1)
                .frame(height: step == .welcome ? 330 : 196)
                .frame(maxWidth: .infinity)
                .id(step)
                .transition(.opacity)

            ZStack(alignment: .topLeading) {
                stepContent
                    .id(step)
                    .transition(reduceMotion ? .opacity : .asymmetric(
                        insertion: .move(edge: forward ? .trailing : .leading).combined(with: .opacity),
                        removal: .move(edge: forward ? .leading : .trailing).combined(with: .opacity)))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .clipped()

            footer
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .tint(model.accent)
        .task {
            // Permissions and the driver change outside the app (System
            // Settings, the password dialog); keep the checkmarks honest.
            while !Task.isCancelled {
                model.refreshPermissions()
                driverInstalled = SystemIntegration.isDriverInstalled
                browsers = NativeHostInstaller.detectedBrowsers()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    // MARK: Step content

    private var stepContent: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(step.title)
                        .font(.system(size: 22, weight: .semibold))
                    Text(step.text)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                switch step {
                case .welcome: EmptyView()
                case .capture: captureControls
                case .devices: deviceControls
                case .virtualMic: virtualMicControls
                case .browsers: browserControls
                case .done: doneControls
                }

                if let message {
                    Text(message)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 6)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollEdgeEffectHidden()
    }

    private var captureControls: some View {
        SetupGroup {
            SetupRow(title: "Sound of your apps",
                     detail: model.capturePermission == .denied
                        ? "Turned off. Switch it on under Privacy & Security, System Audio Recording Only."
                        : "Needed for app volume, routing and meters.",
                     done: model.capturePermission == .authorized) {
                switch model.capturePermission {
                case .authorized: EmptyView()
                case .denied:
                    Button("Open Privacy Settings") { openPrivacy("Privacy_AudioCapture") }
                default:
                    Button("Allow audio capture") { model.requestCapturePermission() }
                        .buttonStyle(.borderedProminent)
                }
            }
            RowDivider()
            SetupRow(title: "Microphones",
                     detail: "Only needed when you pin a microphone somewhere. You can allow it later.",
                     done: model.microphonePermission == .authorized) {
                switch model.microphonePermission {
                case .authorized: EmptyView()
                case .denied:
                    Button("Open Privacy Settings") { openPrivacy("Privacy_Microphone") }
                default:
                    Button("Allow microphones") { model.requestMicrophonePermission() }
                }
            }
        }
    }

    private var deviceControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            SetupGroup(title: "Outputs") { DevicePriorityList(model: model, input: false) }
            SetupGroup(title: "Microphones") { DevicePriorityList(model: model, input: true) }
            SetupGroup {
                ToggleRow(title: "Keep macOS on this order",
                          detail: "Sound and microphone always use the first connected device. Headphones no longer take over the microphone when they connect, and sound comes back to them when they return.",
                          isOn: Binding(get: { model.keepsSystemOnList }, set: { model.setKeepsSystemOnList($0) }))
            }
        }
    }

    private var virtualMicControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            SetupGroup {
                SetupRow(title: !driverInstalled ? "Crosspoint Mic driver"
                            : model.driverNeedsUpdate ? "An older driver is installed"
                            : model.hasVirtualMicrophones ? "Crosspoint Mic is installed"
                            : "Installed, waiting for audio to restart",
                         detail: driverInstalled && !model.driverNeedsUpdate
                            ? "It shows up as an input in every app."
                            : "Asks for your password. Sound pauses for a second while audio restarts.",
                         done: driverInstalled && model.hasVirtualMicrophones) {
                    if !driverInstalled || model.driverNeedsUpdate {
                        Button(installingDriver ? "Installing…" : (model.driverNeedsUpdate ? "Update driver…" : "Install driver…")) {
                            installingDriver = true
                            Task {
                                message = await SystemIntegration.installDriver()
                                driverInstalled = SystemIntegration.isDriverInstalled
                                installingDriver = false
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(installingDriver || SystemIntegration.bundledDriver == nil)
                    }
                }
            }
            if driverInstalled {
                SetupGroup(title: "How apps find it") {
                    ToggleRow(title: "Use Crosspoint Mic as the system input",
                              detail: "Apps set to \"Default\" then record it without any change. Leave it off to choose Crosspoint Mic in each app's own audio settings instead.",
                              isOn: Binding(get: { model.virtualMicIsSystemInput },
                                            set: { model.setVirtualMicIsSystemInput($0) }))
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.gentle, value: driverInstalled)
    }

    private var browserControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            if browsers.isEmpty {
                SetupGroup {
                    SetupRow(title: "No Chromium browser installed",
                             detail: "Works with Chrome, Helium, Brave, Edge, Vivaldi, Arc and Opera.",
                             done: false) { EmptyView() }
                }
            } else {
                SetupGroup {
                    ForEach(Array(browsers.enumerated()), id: \.element.id) { index, browser in
                        if index > 0 { RowDivider() }
                        let connected = model.isConnected(browser)
                        SetupRow(title: browser.name,
                                 detail: connected ? "Connected. Its playing tabs now show up in the matrix."
                                                   : "Waiting for the extension",
                                 done: connected) {
                            if !connected {
                                Button("Add to \(browser.name)") { addExtension(to: browser) }
                                    .buttonStyle(.borderedProminent)
                            }
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    instruction(1, "On the extensions page that opens, turn on Developer mode at the top right.")
                    instruction(2, "Drag the \"Extension\" folder from the Finder window onto that page.")
                    Text("The checkmark appears as soon as the browser reports in. If the page does not open, type chrome://extensions into the address bar.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }
                .padding(.horizontal, 2)
            }
        }
        .task {
            // The parts that need no click: register the helper with every
            // installed browser and put the extension folder in place.
            message = SystemIntegration.prepareBrowsers()
            browsers = NativeHostInstaller.detectedBrowsers()
        }
        .animation(.snappy, value: model.sessions.map(\.bundleID))
    }

    private func instruction(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(number)")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
                .frame(width: 16, height: 16)
                .overlay(Circle().strokeBorder(Color.lineStrong, lineWidth: 1))
            Text(text)
                .font(.system(size: 12.5))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Puts the two things the user needs side by side: the browser's
    /// extensions page and the folder to drop on it.
    private func addExtension(to browser: NativeHostInstaller.Browser) {
        message = SystemIntegration.prepareBrowsers()
        browsers = NativeHostInstaller.detectedBrowsers()
        SystemIntegration.openExtensionsPage(of: browser)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            NSWorkspace.shared.activateFileViewerSelecting([SystemIntegration.extensionFolder])
        }
    }

    private var doneControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            SetupGroup {
                SetupRow(title: "App volume and routing",
                         detail: model.capturePermission == .authorized ? "Allowed" : "Not allowed yet",
                         done: model.capturePermission == .authorized) { EmptyView() }
                RowDivider()
                SetupRow(title: "Crosspoint Mic",
                         detail: driverInstalled ? "Installed" : "Not installed. You can add it later in Settings.",
                         done: driverInstalled) { EmptyView() }
                RowDivider()
                SetupRow(title: "Browser tabs",
                         detail: browsers.contains(where: model.isConnected)
                            ? "Connected"
                            : "No browser has reported in yet. You can finish this later in Settings.",
                         done: browsers.contains(where: model.isConnected)) { EmptyView() }
            }
            SetupGroup {
                ToggleRow(title: "Open Crosspoint when you log in",
                          detail: SystemIntegration.isRunningFromBundle ? nil : "Only available in the built app",
                          isOn: Binding(get: { launchAtLogin }, set: { value in
                              if SystemIntegration.setLaunchAtLogin(value) { launchAtLogin = value }
                          }))
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 10) {
            // A real sequence, so it is counted.
            HStack(spacing: 5) {
                ForEach(SetupStep.allCases, id: \.self) { item in
                    Capsule()
                        .fill(item.rawValue <= step.rawValue ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.lineStrong))
                        .frame(width: item == step ? 18 : 6, height: 6)
                }
            }
            .animation(.snappy, value: step)
            .accessibilityElement()
            .accessibilityLabel("Step \(step.rawValue + 1) of \(SetupStep.allCases.count)")

            Spacer()

            if step != .welcome {
                Button("Back") { go(to: SetupStep(rawValue: step.rawValue - 1)) }
                    .controlSize(.large)
            }
            Button(primaryTitle) {
                if step == .done {
                    finish()
                } else {
                    go(to: SetupStep(rawValue: step.rawValue + 1))
                }
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 18)
    }

    /// The button says what skipping means when the step's main thing was
    /// not done.
    private var primaryTitle: String {
        switch step {
        case .welcome: "Set up Crosspoint"
        case .capture: model.capturePermission == .authorized ? "Continue" : "Continue without it"
        case .devices: "Continue"
        case .virtualMic: driverInstalled ? "Continue" : "Skip for now"
        case .browsers: browsers.contains(where: model.isConnected) || browsers.isEmpty ? "Continue" : "Skip for now"
        case .done: "Open the matrix"
        }
    }

    private func go(to next: SetupStep?) {
        guard let next else { return }
        forward = next.rawValue > step.rawValue
        message = nil
        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .gentle) { step = next }
    }

    private func openPrivacy(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - Building blocks

private struct SetupGroup<Content: View>: View {
    var title: String?
    @ViewBuilder var content: Content

    init(title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 2)
            }
            VStack(alignment: .leading, spacing: 0) { content }
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.hoverFill))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.line, lineWidth: 0.5))
        }
    }
}

/// One thing to do, with its state on the left and its action on the right.
private struct SetupRow<Action: View>: View {
    var number: Int?
    var title: String
    var detail: String?
    var done: Bool
    @ViewBuilder var action: Action

    init(number: Int? = nil, title: String, detail: String? = nil, done: Bool,
         @ViewBuilder action: () -> Action) {
        self.number = number
        self.title = title
        self.detail = detail
        self.done = done
        self.action = action()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 11) {
            ZStack {
                if done {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(.green)
                        .transition(.scale(scale: 0.4).combined(with: .opacity))
                } else if let number {
                    Text("\(number)")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .overlay(Circle().strokeBorder(Color.lineStrong, lineWidth: 1))
                } else {
                    Circle()
                        .strokeBorder(Color.lineStrong, lineWidth: 1.25)
                        .frame(width: 16, height: 16)
                }
            }
            .frame(width: 20)
            .animation(.snappy, value: done)

            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium))
                if let detail {
                    Text(detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            action
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

// MARK: - Illustration

/// A small pin matrix that acts out the current step: the wires draw from
/// source to destination and the pins drop in as they arrive.
private struct MatrixSketch: View {
    var step: SetupStep

    private struct Spec {
        var rows: [String]
        var columns: [String]
        var pins: [(row: Int, column: Int)]
        /// Columns drawn as switched off.
        var off: Set<Int> = []
        /// Rows that are browser tabs: a small fader instead of pins.
        var tabs: Set<Int> = []
    }

    private var spec: Spec {
        switch step {
        case .welcome:
            Spec(rows: ["music.note", "gamecontroller.fill", "mic.fill"],
                 columns: ["headphones", "hifispeaker.fill", "mic.badge.plus"],
                 pins: [(0, 0), (1, 0), (0, 1), (1, 2), (2, 2)])
        case .capture:
            Spec(rows: ["music.note", "gamecontroller.fill", "message.fill"],
                 columns: ["headphones", "hifispeaker.fill"],
                 pins: [(0, 0), (1, 0), (2, 0)])
        case .devices:
            Spec(rows: ["music.note", "gamecontroller.fill"],
                 columns: ["headphones", "laptopcomputer", "display"],
                 pins: [(0, 0), (1, 0)], off: [2])
        case .virtualMic:
            Spec(rows: ["mic.fill", "gamecontroller.fill", "music.note"],
                 columns: ["headphones", "mic.badge.plus"],
                 pins: [(1, 0), (2, 0), (0, 1), (1, 1)])
        case .browsers:
            Spec(rows: ["globe", "play.rectangle.fill", "video.fill"],
                 columns: ["headphones", "hifispeaker.fill"],
                 pins: [(0, 0)], tabs: [1, 2])
        case .done:
            Spec(rows: ["music.note", "gamecontroller.fill", "mic.fill"],
                 columns: ["headphones", "hifispeaker.fill", "mic.badge.plus"],
                 pins: [(0, 0), (0, 1), (1, 0), (1, 2), (2, 2)])
        }
    }

    private let cell: CGFloat = 54
    private let rowHeight: CGFloat = 38
    private let header: CGFloat = 40
    private let labels: CGFloat = 150

    var body: some View {
        let spec = spec
        let width = labels + CGFloat(spec.columns.count) * cell
        let height = header + CGFloat(spec.rows.count) * rowHeight

        ZStack(alignment: .topLeading) {
            // Column heads.
            ForEach(Array(spec.columns.enumerated()), id: \.offset) { index, symbol in
                Image(systemName: symbol)
                    .font(.system(size: 15))
                    .foregroundStyle(spec.off.contains(index) ? .tertiary : .secondary)
                    .overlay {
                        if spec.off.contains(index) {
                            Rectangle().fill(.secondary).frame(width: 26, height: 1.25).rotationEffect(.degrees(-35))
                        }
                    }
                    .frame(width: cell, height: header - 8)
                    .offset(x: labels + CGFloat(index) * cell)
            }

            // Rows: icon, a stand-in fader, then holes.
            ForEach(Array(spec.rows.enumerated()), id: \.offset) { index, symbol in
                let isTab = spec.tabs.contains(index)
                HStack(spacing: 10) {
                    Image(systemName: symbol)
                        .font(.system(size: isTab ? 11 : 14))
                        .foregroundStyle(isTab ? .tertiary : .secondary)
                        .frame(width: 22)
                        .padding(.leading, isTab ? 16 : 0)
                    SketchFader(position: [0.7, 0.45, 0.85][index % 3], delay: 0.15 + Double(index) * 0.1)
                        .frame(width: isTab ? 74 : 90)
                    Spacer(minLength: 0)
                }
                .frame(width: labels - 14, height: rowHeight)
                .offset(y: header + CGFloat(index) * rowHeight)

                if !isTab {
                    ForEach(0..<spec.columns.count, id: \.self) { column in
                        Circle()
                            .fill(Color.primary.opacity(spec.off.contains(column) ? 0.08 : 0.2))
                            .frame(width: 4, height: 4)
                            .position(point(index, column))
                    }
                }
            }

            ForEach(Array(spec.pins.enumerated()), id: \.offset) { index, pin in
                SketchConnection(point: point(pin.row, pin.column), top: header - 2, start: labels - 8,
                                 delay: 0.25 + Double(index) * 0.16)
            }
        }
        .frame(width: width, height: height)
        .accessibilityHidden(true)
    }

    private func point(_ row: Int, _ column: Int) -> CGPoint {
        CGPoint(x: labels + CGFloat(column) * cell + cell / 2,
                y: header + CGFloat(row) * rowHeight + rowHeight / 2)
    }
}

private struct SketchConnection: View {
    var point: CGPoint
    var top: CGFloat
    var start: CGFloat
    var delay: Double
    @State private var drawn: CGFloat = 0
    @State private var pinned = false
    @SwiftUI.Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Path { path in
                path.move(to: CGPoint(x: start, y: point.y))
                path.addLine(to: CGPoint(x: point.x, y: point.y))
                path.addLine(to: CGPoint(x: point.x, y: top))
            }
            .trim(from: 0, to: drawn)
            .stroke(.tint.opacity(0.55), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))

            Circle()
                .fill(.tint)
                .frame(width: 16, height: 16)
                .scaleEffect(pinned ? 1 : 0.2)
                .opacity(pinned ? 1 : 0)
                .position(point)
        }
        .onAppear {
            if reduceMotion {
                drawn = 1
                pinned = true
                return
            }
            withAnimation(.easeOut(duration: 0.45).delay(delay)) { drawn = 1 }
            withAnimation(.snappy.delay(delay + 0.18)) { pinned = true }
        }
    }
}

private struct SketchFader: View {
    var position: CGFloat
    var delay: Double
    @State private var shown = false
    @SwiftUI.Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let x = proxy.size.width * (shown ? position : 0.2)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.line).frame(height: 3)
                Capsule().fill(Color.primary.opacity(0.5)).frame(width: x, height: 3)
                Circle()
                    .fill(.white)
                    .overlay(Circle().strokeBorder(.black.opacity(0.14), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.2), radius: 1, y: 0.5)
                    .frame(width: 11, height: 11)
                    .offset(x: x - 5.5)
            }
            .frame(maxHeight: .infinity)
        }
        .onAppear {
            if reduceMotion {
                shown = true
            } else {
                withAnimation(.gentle.delay(delay)) { shown = true }
            }
        }
    }
}
