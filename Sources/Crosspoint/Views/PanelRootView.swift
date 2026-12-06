import AudioPlatform
import RouteCore
import SwiftUI

enum PanelPage {
    case matrix, settings
}

/// Which page the panel shows. Lives outside the view so the panel's window
/// can know about a switch as it happens.
@MainActor @Observable
final class PanelNavigation {
    var page: PanelPage = .matrix
}

/// Everything inside the floating panel.
struct PanelRootView: View {
    @Bindable var model: AppModel
    var close: () -> Void
    var quit: () -> Void
    var openSetup: () -> Void = {}
    /// Reports the size the content wants, so the panel can follow it.
    var onSizeChange: (CGSize) -> Void = { _ in }

    var navigation = PanelNavigation()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch navigation.page {
            case .matrix:
                // Notices sit under the matrix. Above it they would push the
                // header down and leave a gap between themselves and the
                // column names.
                let width = MatrixView.width(for: model.columns)
                VStack(alignment: .leading, spacing: 0) {
                    ScrollView(.vertical, showsIndicators: false) {
                        MatrixView(model: model, openSettings: { navigation.page = .settings }, openSetup: openSetup)
                    }
                    .frame(maxHeight: 660)

                    VStack(spacing: 6) {
                        if !SystemIntegration.isDriverInstalled {
                            DriverNotice(update: false)
                        } else if model.driverNeedsUpdate {
                            DriverNotice(update: true)
                        }
                        if !model.appsPastCrosspoint.isEmpty, model.capturePermission != .authorized {
                            PermissionNotice(model: model)
                        }
                        if model.microphonePermission == .denied,
                           model.plan.sources.contains(where: { $0.kind == .input && !$0.routes.isEmpty }) {
                            MicrophoneDeniedNotice()
                        }
                    }
                    // A fixed width, so the height is measured with the text
                    // wrapped the way it will be shown.
                    .frame(width: width - 20)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
                }
            case .settings:
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 6) {
                        ToolButton(symbol: "chevron.left", help: "Back to the matrix") { navigation.page = .matrix }
                        Text("Settings").font(.system(size: 13, weight: .semibold))
                        Spacer()
                        Button("Quit Crosspoint", action: quit)
                            .controlSize(.small)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    SettingsView(model: model, openSetup: openSetup)
                }
            }
        }
        .fixedSize()
        .tint(model.accent)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { onSizeChange($0) }
        // Pinned to the top while the panel catches up with a new size, so
        // nothing slides when a page is taller or shorter than the last.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // The glass behind is rounded; without this, scrolling content shows
        // through as square corners at the bottom of the panel.
        .clipShape(RoundedRectangle(cornerRadius: Layout.corner, style: .continuous))
        .ignoresSafeArea()
        // No keyboard-focus highlight on the first button when the panel opens.
        .focusEffectDisabled()
        .onExitCommand(perform: close)
    }
}

private struct PermissionNotice: View {
    var model: AppModel

    var body: some View {
        let names = model.appsPastCrosspoint
        let one = names.count == 1
        let allow = model.capturePermission == .denied
            ? "turn on System Audio Recording for Crosspoint in Privacy & Security"
            : "allow audio capture"
        Notice(title: "\(Self.list(names)) \(one ? "plays" : "play") to a device of \(one ? "its" : "their") own",
               detail: "Set \(one ? "its" : "their") output to Crosspoint in \(one ? "its" : "their") settings, or \(allow) to control \(one ? "it" : "them") here.") {
            if model.capturePermission == .denied {
                Button("Open Privacy Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .controlSize(.small)
            } else {
                Button("Allow audio capture") { model.requestCapturePermission() }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}

extension PermissionNotice {
    /// "Discord", "Discord and Zoom", "Discord, Zoom and OBS".
    static func list(_ names: [String]) -> String {
        guard names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
    }
}

/// Shown while the driver is missing, or a driver from before per-app mixes
/// or the output device is still installed.
private struct DriverNotice: View {
    var update: Bool
    @State private var working = false
    @State private var problem: String?

    var body: some View {
        Notice(title: update ? "The Crosspoint driver needs an update" : "Install the Crosspoint driver",
               detail: problem ?? (update
                   ? "With the new one, apps play into Crosspoint itself: no sound slips out before it is routed, and nothing runs while nothing plays. Asks for your password; sound pauses for a second."
                   : "Apps play through it, so Crosspoint can set their volume and send them anywhere. Asks for your password; sound pauses for a second.")) {
            Button(working ? (update ? "Updating…" : "Installing…") : (update ? "Update driver…" : "Install driver…")) {
                working = true
                Task {
                    problem = await SystemIntegration.installDriver()
                    working = false
                }
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
            .disabled(working || SystemIntegration.bundledDriver == nil)
        }
    }
}

private struct MicrophoneDeniedNotice: View {
    var body: some View {
        Notice(title: "Crosspoint may not use microphones",
               detail: "A microphone is pinned somewhere, but macOS blocks it. Turn it on in Privacy & Security.") {
            Button("Open Privacy Settings") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                    NSWorkspace.shared.open(url)
                }
            }
            .controlSize(.small)
        }
    }
}

/// A warning with one action. It fills the width it is given and grows
/// downwards as its text wraps.
private struct Notice<Action: View>: View {
    var title: String
    var detail: String
    @ViewBuilder var action: Action

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            action.fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.hoverFill))
    }
}
