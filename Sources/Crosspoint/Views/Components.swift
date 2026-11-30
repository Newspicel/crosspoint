import AppKit
import RouteCore
import SwiftUI

// Visual language: a pin matrix. Holes where a connection can go, a pin
// where one is, a thin wire from the source through the pin up to the
// destination. Everything is drawn in system label colours plus the user's
// accent colour, so it follows light and dark mode and the app icons stay
// the only colourful things on the panel.

enum Layout {
    static let rowHeight: CGFloat = 42
    static let tabHeight: CGFloat = 30
    static let sectionHeight: CGFloat = 28
    static let cell: CGFloat = 40
    static let sourceWidth: CGFloat = 322
    static let corner: CGFloat = 22
    static let pin: CGFloat = 16
    /// Column names are set at this angle and cut off beyond this length.
    static let labelAngle: Double = 45
    static let labelLength: CGFloat = 150
    /// Height of the icon and meter under a column name.
    static let columnFoot: CGFloat = 46
    /// The header is never shorter than the corner's own controls need.
    static let minimumHeader: CGFloat = 114
    /// The "+" after the last column.
    static let addButton: CGFloat = 32
}

extension Animation {
    static let snappy = Animation.spring(response: 0.26, dampingFraction: 0.74)
    static let gentle = Animation.spring(response: 0.4, dampingFraction: 0.88)
}

extension Color {
    /// Hairlines and resting controls.
    static let line = Color.primary.opacity(0.12)
    static let lineStrong = Color.primary.opacity(0.22)
    static let hoverFill = Color.primary.opacity(0.06)
}

/// Maps a linear peak to a meter position, 0...1, over a 54 dB range.
func meterPosition(_ level: Float) -> Double {
    guard level > 0.001 else { return 0 }
    return min(max((20 * log10(Double(level)) + 54) / 54, 0), 1)
}

/// A fader with its level meter underneath, like a channel strip.
///
/// The track runs to 150 %; unity has a tick and the knob snaps to it.
struct VolumeSlider: View {
    var value: Double
    var level: Float?
    var muted = false
    var maximum: Double = RoutingState.maxVolume
    var onChange: (Double) -> Void

    @State private var hovering = false
    @State private var dragging = false

    private let knob: CGFloat = 14
    private let segments = 22

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            // Never zero or less, however narrow the slider is laid out:
            // the drag divides by it.
            let travel = max(width - knob, 1)
            let fraction = min(max(value / maximum, 0), 1)
            let knobX = travel * fraction

            VStack(spacing: 4) {
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.line).frame(height: 3)
                    Capsule()
                        .fill(Color.primary.opacity(muted ? 0.2 : 0.62))
                        .frame(width: knobX + knob / 2, height: 3)
                    if maximum > 1 {
                        // Unity.
                        Rectangle()
                            .fill(Color.lineStrong)
                            .frame(width: 1, height: 9)
                            .offset(x: travel / maximum + knob / 2)
                    }
                    Circle()
                        .fill(.white)
                        .overlay(Circle().strokeBorder(.black.opacity(0.14), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.22), radius: 1.5, y: 0.5)
                        .frame(width: knob, height: knob)
                        .scaleEffect(dragging ? 1.12 : 1)
                        .offset(x: knobX)
                }
                .frame(height: knob)
                .animation(dragging ? nil : .snappy, value: value)

                if let level {
                    SegmentMeter(position: muted ? 0 : meterPosition(level), segments: segments)
                        .frame(height: 3)
                        .padding(.horizontal, knob / 2)
                }
            }
            .frame(maxHeight: .infinity)
            .overlay(alignment: .topLeading) {
                if dragging || hovering {
                    Text("\(Int((value * 100).rounded())) %")
                        .font(.system(size: 9.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .offset(x: min(max(knobX - 6, 0), width - 30), y: -3)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        dragging = true
                        var next = Double((gesture.location.x - knob / 2) / travel) * maximum
                        if abs(next - 1) < 0.03 { next = 1 }
                        onChange(min(max(next, 0), maximum))
                    }
                    .onEnded { _ in dragging = false }
            )
            .simultaneousGesture(TapGesture(count: 2).onEnded { onChange(1) })
            .onHover { inside in withAnimation(.easeOut(duration: 0.12)) { hovering = inside } }
        }
        .accessibilityElement()
        .accessibilityLabel("Volume")
        .accessibilityValue("\(Int((value * 100).rounded())) percent")
        .accessibilityAdjustableAction { direction in
            onChange(min(max(value + (direction == .increment ? 0.05 : -0.05), 0), maximum))
        }
    }
}

/// Segmented level meter. The last segments turn orange and red, the only
/// place those colours appear.
struct SegmentMeter: View {
    var position: Double
    var segments: Int

    var body: some View {
        Canvas { context, size in
            let gap: CGFloat = 1.5
            let width = (size.width - gap * CGFloat(segments - 1)) / CGFloat(segments)
            let lit = Int((position * Double(segments)).rounded())
            for index in 0..<segments {
                let rect = CGRect(x: CGFloat(index) * (width + gap), y: 0, width: width, height: size.height)
                let color: Color
                if index >= lit {
                    color = .primary.opacity(0.1)
                } else if index >= segments - 2 {
                    color = .red
                } else if index >= segments - 5 {
                    color = .orange
                } else {
                    color = .primary.opacity(0.7)
                }
                context.fill(Path(roundedRect: rect, cornerRadius: 0.75), with: .color(color))
            }
        }
        .accessibilityHidden(true)
    }
}

struct MuteButton: View {
    var muted: Bool
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(muted ? AnyShapeStyle(.red) : AnyShapeStyle(hovering ? .primary : .tertiary))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 22, height: 22)
                .background(Circle().fill(hovering ? Color.hoverFill : .clear))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help(muted ? "Unmute" : "Mute")
    }
}

/// Plain symbol button for the panel's own controls.
struct ToolButton: View {
    var symbol: String
    var active = false
    var help: String
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(active ? AnyShapeStyle(.tint) : AnyShapeStyle(hovering ? .primary : .secondary))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(hovering || active ? Color.hoverFill : .clear))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help(help)
    }
}

/// One intersection of the matrix: a hole, or a pin when connected.
struct CrosspointCell: View {
    /// `nil` when not connected, otherwise the crosspoint gain.
    var gain: Double?
    var dormant: Bool
    var toggle: () -> Void
    var setGain: (Double) -> Void
    /// A change lights this crosspoint once, after `lampDelay` seconds.
    var lamp = 0
    var lampDelay: Double = 0

    @State private var hovering = false
    @State private var pressed = false

    private enum LampPhase {
        case off, lit, held
    }

    private var isOn: Bool { gain != nil }

    var body: some View {
        Button(action: toggle) {
            ZStack {
                if let gain {
                    pin(gain: gain)
                        .transition(.scale(scale: 0.3).combined(with: .opacity))
                } else {
                    Circle()
                        .fill(Color.primary.opacity(hovering ? 0 : 0.2))
                        .frame(width: 4, height: 4)
                    Circle()
                        .strokeBorder(Color.primary.opacity(hovering ? 0.5 : 0), lineWidth: 1.25)
                        .frame(width: Layout.pin, height: Layout.pin)
                }
            }
            .scaleEffect(pressed ? 0.8 : (hovering && isOn ? 1.12 : 1))
            .frame(width: Layout.cell, height: Layout.rowHeight)
            .overlay {
                // The lamp of the lamp test. A little larger than a pin, so a
                // connected crosspoint visibly lights up too.
                Circle()
                    .fill(.tint)
                    .frame(width: Layout.pin + 5, height: Layout.pin + 5)
                    .phaseAnimator([LampPhase.off, .lit, .held], trigger: lamp) { lamp, phase in
                        lamp.opacity(phase == .off ? 0 : 1)
                            .scaleEffect(phase == .off ? 0.3 : 1)
                    } animation: { phase in
                        switch phase {
                        case .lit: .easeOut(duration: 0.14).delay(lampDelay)
                        case .held: .linear(duration: 0.22)
                        case .off: .easeIn(duration: 0.5)
                        }
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressReporting(pressed: $pressed))
        .animation(.snappy, value: isOn)
        .animation(.snappy, value: pressed)
        .animation(.easeOut(duration: 0.1), value: hovering)
        .onHover { hovering = $0 }
        .contextMenu {
            if isOn {
                Section("Level of this connection") {
                    ForEach([1.0, 0.75, 0.5, 0.25], id: \.self) { value in
                        Toggle("\(Int(value * 100)) %", isOn: Binding(
                            get: { gain == value }, set: { _ in setGain(value) }))
                    }
                }
                Button("Disconnect", action: toggle)
            } else {
                Button("Connect", action: toggle)
            }
        }
        .accessibilityLabel(isOn ? "Connected" : "Not connected")
        .accessibilityAddTraits(.isButton)
    }

    /// A full disc at 100 %. Lower levels shrink the disc inside its ring, so
    /// a quieter connection is visible without opening anything.
    @ViewBuilder
    private func pin(gain: Double) -> some View {
        let style = dormant ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.tint)
        ZStack {
            Circle()
                .strokeBorder(style, lineWidth: 1.5)
                .frame(width: Layout.pin, height: Layout.pin)
            if !dormant {
                Circle()
                    .fill(style)
                    .frame(width: Layout.pin * discScale(gain), height: Layout.pin * discScale(gain))
            }
        }
    }

    private func discScale(_ gain: Double) -> CGFloat {
        gain >= 1 ? 1 : CGFloat(0.3 + 0.5 * max(gain, 0))
    }
}

/// Button style that reports the pressed state without drawing anything.
private struct PressReporting: ButtonStyle {
    @Binding var pressed: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { _, now in pressed = now }
    }
}

struct SourceIcon: View {
    var row: SourceRow

    var body: some View {
        Group {
            if let image = IconProvider.icon(bundlePath: row.bundlePath, iconPath: row.iconPath) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
            } else {
                Image(systemName: row.symbol ?? (row.kind == .app ? "app.dashed" : "mic"))
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 24, height: 24)
    }
}

/// A titled group on the settings page.
struct SettingsGroup<Content: View>: View {
    var title: String
    var note: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 2)
            VStack(alignment: .leading, spacing: 0) { content }
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.hoverFill))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.line, lineWidth: 0.5))
            if let note {
                Text(note)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            }
        }
    }
}

extension Color {
    /// From "#RRGGBB". `nil` for anything else.
    init?(hex: String) {
        guard let color = NSColor(hex: hex) else { return nil }
        self.init(nsColor: color)
    }

    static func hex(hue: Double, saturation: Double, brightness: Double) -> String {
        let color = NSColor(colorSpace: .sRGB, hue: hue, saturation: saturation, brightness: brightness, alpha: 1)
        return String(format: "#%02X%02X%02X", Int((color.redComponent * 255).rounded()),
                      Int((color.greenComponent * 255).rounded()), Int((color.blueComponent * 255).rounded()))
    }

    /// Where on the hue strip this colour sits, 0...1.
    static func hue(ofHex hex: String) -> Double? {
        NSColor(hex: hex).map { Double($0.hueComponent) }
    }
}

extension NSColor {
    convenience init?(hex: String) {
        let digits = hex.dropFirst()
        guard hex.hasPrefix("#"), digits.count == 6, digits.allSatisfy(\.isHexDigit),
              let value = UInt32(digits, radix: 16)
        else { return nil }
        self.init(srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
                  blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }
}

struct RowDivider: View {
    var body: some View {
        Rectangle().fill(Color.line).frame(height: 0.5).padding(.leading, 12)
    }
}
