import AudioPlatform
import BrowserBridge
import RouteCore
import SwiftUI

struct SettingsView: View {
    @Bindable var model: AppModel
    var openSetup: () -> Void = {}

    @State private var launchAtLogin = SystemIntegration.launchesAtLogin
    @State private var driverInstalled = SystemIntegration.isDriverInstalled
    @State private var browsers = NativeHostInstaller.detectedBrowsers()
    @State private var message: String?

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                general
                priority(title: "Outputs", devices: model.outputPriority, input: false,
                         note: "Pins on the system output follow macOS when it moves to another device. With \"Keep system output on the priority list\" on, that is always the first connected device here. Drag to reorder. A switched-off output is hidden, never played to, and the system output is moved off it.")
                priority(title: "Microphones", devices: model.inputPriority, input: true,
                         note: "The system input works the same way. A switched-off microphone is hidden, never recorded, never becomes the system input, and stays closed to other apps while Crosspoint runs.")
                virtualMicrophones
                browserTabs
                permissions
                Button("Run the setup guide again", action: openSetup)
                    .controlSize(.small)
                if let message {
                    Text(message)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 12)
        }
        // The soft fade macOS puts on scroll edges swallowed the first heading.
        .scrollEdgeEffectHidden()
        .frame(width: 420)
        .frame(maxHeight: 620)
        .animation(.gentle, value: message)
    }

    // MARK: Sections

    private var general: some View {
        SettingsGroup(title: "General") {
            ToggleRow(title: "Launch at login",
                      detail: SystemIntegration.isRunningFromBundle ? nil : "Only available in the built app",
                      isOn: Binding(get: { launchAtLogin }, set: { value in
                          if SystemIntegration.setLaunchAtLogin(value) { launchAtLogin = value }
                      }))
            RowDivider()
            ToggleRow(title: "Keep system output on the priority list",
                      detail: "Moves the macOS default output back when something else takes it.",
                      isOn: Binding(get: { model.state.enforceDefaultOutput },
                                    set: { model.setEnforceDefaultOutput($0) }))
            RowDivider()
            ToggleRow(title: "Keep system input on the priority list",
                      detail: "Stops headphones from taking over the microphone when they connect.",
                      isOn: Binding(get: { model.state.enforceDefaultInput },
                                    set: { model.setEnforceDefaultInput($0) }))
            RowDivider()
            ToggleRow(title: "Level meters",
                      detail: "Shows a live level under every fader. To draw them, Crosspoint has to listen to every playing app while the panel is open, and macOS puts its recording indicator back into the menu bar each time.",
                      isOn: Binding(get: { model.state.levelMeters }, set: { model.setLevelMeters($0) }))
            RowDivider()
            ToggleRow(title: "Keep other apps off switched-off devices",
                      detail: "No app can open a device you switched off, so a switched-off microphone cannot be picked or shared by accident, and AirPods with their microphone off cannot drop into the low-quality call mode. This holds while Crosspoint is running. A device that both plays and records is only held once both sides are off.",
                      isOn: Binding(get: { model.state.blockDisabledDevices },
                                    set: { model.setBlockDisabledDevices($0) }))
        }
    }

    private func priority(title: String, devices: [DeviceInfo], input: Bool, note: String) -> some View {
        SettingsGroup(title: title, note: note) {
            DevicePriorityList(model: model, input: input)
        }
    }

    private var virtualMicrophones: some View {
        SettingsGroup(title: "Crosspoint Mic",
                      note: "A microphone every app can pick. Each app that records it gets its own column in the matrix and hears only what you pin there. Installing asks for your password and restarts audio for a second.") {
            StatusRow(title: driverTitle, good: driverInstalled && model.hasVirtualMicrophones) {
                if driverInstalled {
                    if model.driverNeedsUpdate {
                        Button("Update…") { runDriver(install: true) }
                    }
                    Button("Remove") { runDriver(install: false) }
                } else {
                    Button("Install…") { runDriver(install: true) }
                        .disabled(SystemIntegration.bundledDriver == nil)
                }
            }
            if model.hasVirtualMicrophones {
                RowDivider()
                ToggleRow(title: "Use Crosspoint Mic as the system input",
                          detail: "Apps set to \"Default\" then record it without any change in the app, and get their own column like every other listener.",
                          isOn: Binding(get: { model.virtualMicIsSystemInput },
                                        set: { model.setVirtualMicIsSystemInput($0) }))
            }
        }
    }

    private var driverTitle: String {
        if !driverInstalled { return "Driver not installed" }
        if model.driverNeedsUpdate { return "An older driver is installed" }
        return model.hasVirtualMicrophones ? "Driver installed" : "Driver installed, waiting for audio restart"
    }

    private func runDriver(install: Bool) {
        Task {
            message = install ? await SystemIntegration.installDriver() : await SystemIntegration.uninstallDriver()
            driverInstalled = SystemIntegration.isDriverInstalled
        }
    }

    private var browserTabs: some View {
        SettingsGroup(title: "Browser tabs",
                      note: "Shows each playing tab under its browser with its own volume. A browser is connected once its extension reports in: open the browser's extensions page, turn on Developer mode and drag the extension folder onto the page.") {
            if browsers.isEmpty {
                StatusRow(title: "No Chromium browser found", good: false) { EmptyView() }
            }
            ForEach(browsers) { browser in
                let connected = model.isConnected(browser)
                StatusRow(title: browser.name, good: connected) {
                    if connected {
                        Label("Connected", systemImage: "checkmark")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.green)
                    } else {
                        Button("Add extension") {
                            message = SystemIntegration.prepareBrowsers()
                            browsers = NativeHostInstaller.detectedBrowsers()
                            SystemIntegration.openExtensionsPage(of: browser)
                            NSWorkspace.shared.activateFileViewerSelecting([SystemIntegration.extensionFolder])
                        }
                        .disabled(SystemIntegration.bridgeExecutable == nil)
                    }
                }
                RowDivider()
            }
            HStack {
                Button("Show extension folder") {
                    message = SystemIntegration.exportExtension()
                }
                .disabled(SystemIntegration.bundledExtension == nil)
                Spacer()
            }
            .controlSize(.small)
            .padding(10)
        }
    }

    private var permissions: some View {
        SettingsGroup(title: "Permissions") {
            StatusRow(title: "Capture audio of other apps", good: model.capturePermission == .authorized) {
                permissionAction(model.capturePermission, request: model.requestCapturePermission,
                                 pane: "Privacy_AudioCapture")
            }
            RowDivider()
            StatusRow(title: "Microphone", good: model.microphonePermission == .authorized) {
                permissionAction(model.microphonePermission, request: model.requestMicrophonePermission,
                                 pane: "Privacy_Microphone")
            }
        }
    }

    @ViewBuilder
    private func permissionAction(_ status: PermissionStatus, request: @escaping () -> Void, pane: String) -> some View {
        switch status {
        case .authorized:
            Text("Allowed").font(.system(size: 11)).foregroundStyle(.secondary)
        case .denied:
            Button("Open Settings") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
                    NSWorkspace.shared.open(url)
                }
            }
        case .notDetermined, .unknown:
            Button("Allow…", action: request)
        }
    }
}

/// Outputs or microphones in priority order: drag to reorder, switch to
/// turn a device off. Used in Settings and in the setup guide.
struct DevicePriorityList: View {
    var model: AppModel
    var input: Bool

    var body: some View {
        let devices = input ? model.inputPriority : model.outputPriority
        if devices.isEmpty {
            Text("No devices yet")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .padding(12)
        } else {
            List {
                ForEach(Array(devices.enumerated()), id: \.element.uid) { index, device in
                    PriorityRow(index: index, device: device, input: input,
                                available: model.isAvailable(device, input: input),
                                enabled: Binding(
                                    get: { model.isEnabled(device, input: input) },
                                    set: { model.setEnabled($0, device: device.uid, input: input) })) {
                        model.removeFromPriority(device, input: input)
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
                }
                .onMove { offsets, destination in
                    if input {
                        model.moveInputPriority(from: offsets, to: destination)
                    } else {
                        model.moveOutputPriority(from: offsets, to: destination)
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollDisabled(true)
            .environment(\.defaultMinListRowHeight, 32)
            .frame(height: CGFloat(devices.count) * 32 + 8)
        }
    }
}

struct ToggleRow: View {
    var title: String
    var detail: String?
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12.5))
                if let detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }
}

private struct StatusRow<Trailing: View>: View {
    var title: String
    var good: Bool
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 9) {
            Circle()
                .fill(good ? Color.green : Color.primary.opacity(0.2))
                .frame(width: 7, height: 7)
            Text(title).font(.system(size: 12.5))
            Spacer()
            trailing.controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }
}

private struct PriorityRow: View {
    var index: Int
    var device: DeviceInfo
    var input: Bool
    var available: Bool
    @Binding var enabled: Bool
    var remove: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 9) {
            Text("\(index + 1)")
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
                .frame(width: 16)
            Image(systemName: AppModel.symbol(for: device, input: input))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Text(device.name)
                .font(.system(size: 12.5))
                .lineLimit(1)
                .strikethrough(!enabled, color: .secondary)
                .foregroundStyle(enabled ? .primary : .secondary)
            if !available {
                Text("not connected")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            if hovering, !available {
                Button(action: remove) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Forget this device")
            }
            Toggle("Use \(device.name)", isOn: $enabled)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .help(enabled ? "Switch this device off" : "Switch this device on")
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        }
        .frame(height: 32)
        .opacity(available && enabled ? 1 : 0.6)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}
