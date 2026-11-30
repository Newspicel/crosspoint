import AudioPlatform
import RouteCore
import SwiftUI

enum PanelPage {
    case matrix, settings
}

/// Everything inside the floating panel.
struct PanelRootView: View {
    @Bindable var model: AppModel
    var close: () -> Void
    var quit: () -> Void
    var openSetup: () -> Void = {}
    /// Reports the size the content wants, so the panel can follow it.
    var onSizeChange: (CGSize) -> Void = { _ in }

    @State private var page: PanelPage = .matrix

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch page {
            case .matrix:
                VStack(alignment: .leading, spacing: 0) {
                    if model.capturePermission == .notDetermined || model.capturePermission == .denied {
                        PermissionNotice(model: model)
                            .padding([.horizontal, .top], 10)
                    }
                    if let bus = model.silentSystemMicrophone {
                        SilentMicrophoneNotice(model: model, bus: bus)
                            .padding([.horizontal, .top], 10)
                    }
                    if model.microphonePermission == .denied, model.plan.sources.contains(where: { $0.kind == .input && !$0.routes.isEmpty }) {
                        MicrophoneDeniedNotice()
                            .padding([.horizontal, .top], 10)
                    }
                    ScrollView(.vertical, showsIndicators: false) {
                        MatrixView(model: model) { page = .settings }
                    }
                    .frame(maxHeight: 660)
                }
            case .settings:
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 6) {
                        ToolButton(symbol: "chevron.left", help: "Back to the matrix") { page = .matrix }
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
        .onGeometryChange(for: CGSize.self) { $0.size } action: { onSizeChange($0) }
        // Pinned to the top while the panel catches up with a new size, so
        // nothing slides when a page is taller or shorter than the last.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea()
        // No keyboard-focus highlight on the first button when the panel opens.
        .focusEffectDisabled()
        .onExitCommand(perform: close)
    }
}

private struct PermissionNotice: View {
    var model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text("Crosspoint can't hear your apps yet")
                    .font(.system(size: 12, weight: .medium))
                Text(model.capturePermission == .denied
                     ? "Turn on System Audio Recording for Crosspoint in Privacy & Security."
                     : "Allow audio capture to change app volume and routing.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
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
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.hoverFill))
    }
}

/// Shown when the system microphone is a virtual mic that carries nothing.
private struct SilentMicrophoneNotice: View {
    var model: AppModel
    var bus: VirtualBus

    var body: some View {
        Notice(title: "\(bus.name) is your system microphone, but nothing is pinned to it",
               detail: "Apps that use the default microphone record silence right now.") {
            Button("Send my microphone to it") { model.sendMicrophone(to: bus) }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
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
            .frame(maxWidth: 300, alignment: .leading)
            Spacer(minLength: 12)
            action
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.hoverFill))
    }
}
