import AppKit
import AudioPlatform
import RouteCore
import SwiftUI

/// One line of the matrix, in display order.
private enum MatrixItem: Identifiable {
    case section(String)
    case source(SourceRow)
    case tab(TabRow)

    var id: String {
        switch self {
        case .section(let title): "section:" + title
        case .source(let row): row.id.rawValue
        case .tab(let tab): "tab:" + tab.id
        }
    }

    var height: CGFloat {
        switch self {
        case .section: Layout.sectionHeight
        case .source: Layout.rowHeight
        case .tab: Layout.tabHeight
        }
    }
}

private struct Hover: Equatable {
    var row: EndpointID?
    var column: EndpointID?
}

/// A live connection, with where its pin sits in the grid.
private struct Wire: Identifiable, Equatable {
    var id: String
    var row: EndpointID
    var column: EndpointID
    var point: CGPoint
    var dormant: Bool
}

struct MatrixView: View {
    @Bindable var model: AppModel
    var openSettings: () -> Void
    var openSetup: () -> Void = {}
    @State private var hover = Hover()

    private var items: [MatrixItem] {
        var items: [MatrixItem] = [.section("Inputs")]
        items += model.inputRows.map(MatrixItem.source)
        items.append(.section("Apps"))
        for row in model.appRows {
            items.append(.source(row))
            items += row.tabs.map(MatrixItem.tab)
        }
        return items
    }

    /// Where each row and column sits in the pin field, counted from the
    /// top left. The lamp test lights the crosspoints in this order.
    private func sweepOrder(items: [MatrixItem],
                            columns: [DestinationColumn]) -> (rows: [String: Int], columns: [String: Int]) {
        var rows: [String: Int] = [:]
        for case .source(let row) in items { rows[row.id.rawValue] = rows.count }
        var order: [String: Int] = [:]
        for column in columns { order[column.id.rawValue] = order.count }
        return (rows, order)
    }

    private func wires(items: [MatrixItem], columns: [DestinationColumn]) -> [Wire] {
        var wires: [Wire] = []
        var y: CGFloat = 0
        for item in items {
            defer { y += item.height }
            guard case .source(let row) = item else { continue }
            for (index, column) in columns.enumerated() where model.routeGain(from: row, to: column) != nil {
                wires.append(Wire(
                    id: row.id.rawValue + ">" + column.id.rawValue, row: row.id, column: column.id,
                    point: CGPoint(x: CGFloat(index) * Layout.cell + Layout.cell / 2, y: y + item.height / 2),
                    dormant: !row.isOnline || !column.isOnline))
            }
        }
        return wires
    }

    /// How tall the header has to be and how far the names reach past the
    /// last column, worked out from the names themselves. Short names give a
    /// compact panel; nothing is reserved for names that are not there.
    /// The full width of the matrix for these columns. Things laid out next
    /// to it (the notices) take this width, so their text wraps where the
    /// panel will really end.
    static func width(for columns: [DestinationColumn]) -> CGFloat {
        8 + Layout.sourceWidth + CGFloat(columns.count) * Layout.cell + trailingSpace(columns)
    }

    /// Room to the right of the last column: what the angled names reach
    /// into, and at least enough for the "add an app" button.
    static func trailingSpace(_ columns: [DestinationColumn]) -> CGFloat {
        max(headerMetrics(columns).overhang, Layout.addButton + 8)
    }

    static func headerMetrics(_ columns: [DestinationColumn]) -> (height: CGFloat, overhang: CGFloat) {
        let angle = Layout.labelAngle * .pi / 180
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        var rise: CGFloat = 0
        var reach: CGFloat = CGFloat(columns.count) * Layout.cell
        for (index, column) in columns.enumerated() {
            let small = NSFont.systemFont(ofSize: 10)
            let name = (column.name as NSString).size(withAttributes: [.font: font]).width
            let subtitle = ((column.subtitle ?? "") as NSString).size(withAttributes: [.font: small]).width
            let width = min(max(name, subtitle) + 2, Layout.labelLength)
            let thickness: CGFloat = column.subtitle == nil ? 15 : 28
            rise = max(rise, width * sin(angle) + thickness * cos(angle))
            reach = max(reach, CGFloat(index) * Layout.cell + Layout.cell / 2 + 5 + width * cos(angle))
        }
        return (max(Layout.minimumHeader, rise + Layout.columnFoot + 12),
                reach - CGFloat(columns.count) * Layout.cell + 14)
    }

    var body: some View {
        let items = items
        let columns = model.columns
        let wires = wires(items: items, columns: columns)
        let header = Self.headerMetrics(columns)
        let sweep = sweepOrder(items: items, columns: columns)

        HStack(alignment: .top, spacing: 0) {
            // Sources.
            VStack(alignment: .leading, spacing: 0) {
                Corner(model: model, openSettings: openSettings)
                    .frame(height: header.height)
                ForEach(items) { item in
                    switch item {
                    case .section(let title):
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(title)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 8)
                            // What macOS does to a microphone before Crosspoint
                            // gets it applies to every input, so it sits on
                            // their heading.
                            if title == "Inputs", MicrophoneMode.isAvailable {
                                Text("Mic mode")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.tertiary)
                                MicModeMenu()
                            }
                        }
                        .padding(.leading, 8)
                        .padding(.trailing, 8)
                        .frame(height: Layout.sectionHeight, alignment: .bottom)
                        .padding(.bottom, 3)
                        .frame(height: Layout.sectionHeight)
                    case .source(let row):
                        SourceRowView(model: model, row: row, highlighted: hover.row == row.id)
                    case .tab(let tab):
                        TabRowView(model: model, tab: tab)
                    }
                }
                if model.appRows.isEmpty {
                    Text("Apps show up here when they play sound.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 8)
                        .frame(height: Layout.rowHeight)
                }
            }
            .frame(width: Layout.sourceWidth)

            // Destinations and the pin field.
            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .bottom, spacing: 0) {
                        ForEach(columns) { column in
                            DestinationHeader(model: model, column: column, height: header.height,
                                              highlighted: hover.column == column.id)
                        }
                        AddAppButton(model: model, openSetup: openSetup)
                            .padding(.bottom, 13)
                    }
                    .frame(height: header.height)

                    ZStack(alignment: .topLeading) {
                        ForEach(wires) { wire in
                            WireView(wire: wire, emphasized: hover.row == wire.row || hover.column == wire.column)
                        }
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(items) { item in
                                if case .source(let row) = item {
                                    HStack(spacing: 0) {
                                        ForEach(columns) { column in
                                            // The lamp test sweeps from the
                                            // top left to the bottom right.
                                            cell(row: row, column: column,
                                                 lampDelay: Double((sweep.rows[row.id.rawValue] ?? 0)
                                                     + (sweep.columns[column.id.rawValue] ?? 0)) * 0.055)
                                        }
                                    }
                                } else {
                                    Color.clear.frame(height: item.height)
                                }
                            }
                        }
                    }
                }
                .padding(.trailing, Self.trailingSpace(columns) - Layout.addButton)
            }
            .frame(maxWidth: CGFloat(columns.count) * Layout.cell + Self.trailingSpace(columns))
        }
        .padding(.leading, 8)
        .padding(.bottom, 8)
        .animation(.gentle, value: items.map(\.id))
        .animation(.gentle, value: columns.map(\.id))
        .animation(.gentle, value: header.height)
    }

    private func cell(row: SourceRow, column: DestinationColumn, lampDelay: Double) -> some View {
        CrosspointCell(
            gain: model.routeGain(from: row, to: column),
            dormant: !row.isOnline || !column.isOnline,
            toggle: { model.toggleRoute(from: row, to: column) },
            setGain: { model.setRouteGain($0, from: row, to: column) },
            lamp: model.lampTest, lampDelay: lampDelay
        )
        .onHover { inside in
            if inside {
                hover = Hover(row: row.id, column: column.id)
            } else if hover.row == row.id, hover.column == column.id {
                hover = Hover()
            }
        }
    }
}

// MARK: - Wires

/// The path a signal takes: along its row to the pin, then up into the
/// destination. It draws itself in that direction when a connection is made.
private struct WireView: View {
    var wire: Wire
    var emphasized: Bool
    @State private var progress: CGFloat = 0

    var body: some View {
        WireShape(point: wire.point)
            .trim(from: 0, to: progress)
            .stroke(wire.dormant ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.tint),
                    style: StrokeStyle(lineWidth: emphasized ? 2 : 1.25, lineCap: .round, lineJoin: .round,
                                       dash: wire.dormant ? [2, 4] : []))
            .opacity(emphasized || wire.dormant ? 1 : 0.5)
            .allowsHitTesting(false)
            .animation(.easeOut(duration: 0.12), value: emphasized)
            .onAppear {
                withAnimation(.easeOut(duration: 0.3)) { progress = 1 }
            }
            .transition(.opacity)
    }
}

private struct WireShape: Shape {
    var point: CGPoint

    func path(in rect: CGRect) -> Path {
        let radius = Layout.pin / 2
        var path = Path()
        path.move(to: CGPoint(x: 0, y: point.y))
        path.addLine(to: CGPoint(x: point.x - radius, y: point.y))
        path.move(to: CGPoint(x: point.x, y: point.y - radius))
        path.addLine(to: CGPoint(x: point.x, y: 0))
        return path
    }
}

// MARK: - Corner

/// The top-left corner: the panel's own controls, and the output the Mac is
/// playing on with its volume. What the Mac records from is not repeated
/// here; that is the microphone row marked "System input" right below.
private struct Corner: View {
    @Bindable var model: AppModel
    var openSettings: () -> Void

    @State private var taps = 0
    @State private var lastTap = Date.distantPast

    var body: some View {
        let output = model.systemOutput

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 2) {
                ToolButton(symbol: model.isPinned ? "pin.fill" : "pin", active: model.isPinned,
                           help: model.isPinned ? "Close when clicking elsewhere" : "Keep open") {
                    model.isPinned.toggle()
                }
                ToolButton(symbol: "gearshape", help: "Settings", action: openSettings)
                if let release = model.updater.available {
                    if model.updater.isBusy {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 26, height: 26)
                    } else {
                        ToolButton(symbol: "arrow.down.circle.fill", active: true,
                                   help: "Crosspoint \(release.version) is available. Click to update.") {
                            model.updater.install()
                        }
                    }
                }
            }
            .padding(.top, 8)
            .padding(.leading, 2)

            // The block sits in the middle of what is left, so the space the
            // angled column names need is shared out above and below it.
            Spacer(minLength: 2)

            VStack(alignment: .leading, spacing: 3) {
                // Same columns as the rows below: icon, name, and the mute
                // button at the far right.
                HStack(spacing: 9) {
                    Image(systemName: output.map { AppModel.symbol(for: $0, input: false) } ?? "speaker.slash")
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                        .symbolEffect(.bounce, value: taps)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                        // Ten quick clicks run the lamp test.
                        .onTapGesture {
                            let now = Date()
                            taps = now.timeIntervalSince(lastTap) < 1.2 ? taps + 1 : 1
                            lastTap = now
                            if taps >= 10 {
                                taps = 0
                                model.runLampTest()
                            }
                        }
                    VStack(alignment: .leading, spacing: 0) {
                        OutputPicker(model: model, output: output)
                        HStack(spacing: 6) {
                            Text(model.lampTestNote ?? model.outputNote
                                ?? (output == nil ? "Connect or switch on an output" : "System output"))
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .contentTransition(.opacity)
                                .animation(.gentle, value: model.lampTestNote)
                                .animation(.gentle, value: model.outputNote)
                            Spacer(minLength: 4)
                            if let output, let battery = model.battery(of: output) {
                                BatteryLine(status: battery)
                            }
                        }
                    }
                }
                SystemVolume(model: model)
            }
            .padding(.horizontal, 8)
            .animation(.gentle, value: output?.uid)

            Spacer(minLength: 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The microphone mode macOS applies to one app's recording. With no app
/// given it is Crosspoint's own.
///
/// The label is read live, so it follows a change made in the system's own
/// microphone menu. Reading and changing the mode makes macOS show that
/// menu's item in the menu bar; that is macOS's doing and accepted here in
/// exchange for the two staying in step.
private struct MicModeMenu: View {
    var bundleID: String = MicrophoneMode.ownBundleID
    @State private var hovering = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let current = MicrophoneMode.current(for: bundleID)
            Button { showMenu(current: current) } label: {
                HStack(spacing: 2) {
                    Text(current?.title ?? "Standard")
                        .font(.system(size: 10.5, weight: .medium))
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 7, weight: .semibold))
                }
                .foregroundStyle(hovering ? .primary : .secondary)
                .padding(.horizontal, 4)
                .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(hovering ? Color.hoverFill : Color.primary.opacity(0.05)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .onHover { hovering = $0 }
            .help("Microphone mode macOS applies to this recording")
        }
    }

    private func showMenu(current: MicrophoneMode?) {
        let menu = NSMenu()
        for mode in MicrophoneMode.supported(for: bundleID) {
            let item = ClosureMenuItem(title: mode.title) { MicrophoneMode.set(mode, for: bundleID) }
            item.state = mode == current ? .on : .off
            menu.addItem(item)
        }
        if menu.items.isEmpty {
            menu.addItem(withTitle: "Not available for this app", action: nil, keyEquivalent: "")
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
}

/// The name of the system output, and the way to change it: a menu of the
/// connected outputs, and of headphones this Mac knows that could connect.
private struct OutputPicker: View {
    var model: AppModel
    var output: DeviceInfo?
    @State private var hovering = false

    var body: some View {
        Button(action: showMenu) {
            HStack(spacing: 4) {
                Text(output?.name ?? "No output")
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                    .contentTransition(.opacity)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(hovering ? .secondary : .tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help("Choose the output macOS plays on")
    }

    private func showMenu() {
        let menu = NSMenu()
        for device in model.selectableOutputs {
            let item = ClosureMenuItem(title: device.name) { model.useAsSystemOutput(device.uid) }
            item.state = device.uid == output?.uid ? .on : .off
            menu.addItem(item)
        }
        let waiting = model.connectableOutputs
        if !waiting.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            menu.addItem(.sectionHeader(title: "Not connected"))
            for device in waiting {
                let item = ClosureMenuItem(title: "Connect \(device.name)") { model.connectOutput(device) }
                item.isEnabled = model.connectingOutput == nil
                menu.addItem(item)
            }
        }
        if menu.items.isEmpty {
            menu.addItem(withTitle: "No outputs", action: nil, keyEquivalent: "")
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
}

/// A menu item that runs a closure.
private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func run() { handler() }
}

/// Battery of headphones: each earbud and the case, in one line.
private struct BatteryLine: View {
    var status: HeadphoneStatus

    var body: some View {
        HStack(spacing: 8) {
            if let left = status.batteryLeft { item("L", left) }
            if let right = status.batteryRight { item("R", right) }
            if status.batteryLeft == nil, status.batteryRight == nil, let single = status.batterySingle {
                item(nil, single)
            }
            if let charging = status.batteryCase { item("Case", charging) }
        }
        .font(.system(size: 10.5))
        .monospacedDigit()
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    private func item(_ label: String?, _ percent: Int) -> some View {
        HStack(spacing: 3) {
            if let label {
                Text(label).foregroundStyle(.tertiary)
            } else {
                Image(systemName: "battery.75percent").foregroundStyle(.tertiary)
            }
            // Red only when it is about to matter.
            Text("\(percent) %").foregroundStyle(percent <= 15 ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
        }
    }
}

/// The Mac's own volume, the same one the volume keys and the headphones
/// change. It moves here when they do.
private struct SystemVolume: View {
    var model: AppModel

    var body: some View {
        if let device = model.systemOutput {
            HStack(spacing: 9) {
                if let volume = device.volume {
                    VolumeSlider(value: volume,
                                 level: model.state.levelMeters ? model.meters.devices[device.uid] ?? 0 : nil,
                                 muted: device.isMuted, maximum: 1) {
                        model.setDeviceVolume($0, uid: device.uid)
                    }
                    .frame(height: 26)
                    .help("System volume")
                } else {
                    Text("This output has no volume control")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                }
                MuteButton(muted: device.isMuted) { model.toggleDeviceMute(uid: device.uid) }
                    .disabled(device.volume == nil)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("System volume")
        }
    }
}

// MARK: - Rows

private struct SourceRowView: View {
    var model: AppModel
    var row: SourceRow
    var highlighted: Bool
    @State private var hovering = false

    var body: some View {
        let settings = model.settings(for: row)

        HStack(spacing: 9) {
            SourceIcon(row: row)

            VStack(alignment: .leading, spacing: 0) {
                Text(row.name)
                    .font(.system(size: 13))
                    .lineLimit(1)
                if let subtitle = subtitle(settings) {
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            SourceFader(model: model, row: row, settings: settings)
                .frame(width: 112, height: Layout.rowHeight - 10)

            MuteButton(muted: settings.muted) { model.toggleMute(row) }
        }
        .padding(.horizontal, 8)
        .frame(height: Layout.rowHeight - 4)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(highlighted || hovering ? Color.hoverFill : .clear))
        .frame(height: Layout.rowHeight)
        .opacity(row.isOnline ? (settings.muted ? 0.6 : 1) : 0.45)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu {
            Picker("Channels", selection: Binding(
                get: { settings.channelMode },
                set: { model.setChannelMode($0, for: row) }
            )) {
                Text("Stereo").tag(ChannelMode.stereo)
                Text("Mono, left and right mixed").tag(ChannelMode.mono)
                Text("Left only").tag(ChannelMode.left)
                Text("Right only").tag(ChannelMode.right)
            }
            Divider()
            Button("Reset") { model.reset(row) }
            if row.kind == .input, let uid = row.deviceUID {
                Button("Switch off this microphone") { model.setEnabled(false, device: uid, input: true) }
            }
        }
    }

    private func subtitle(_ settings: SourceSettings) -> String? {
        if let subtitle = row.subtitle { return subtitle }
        switch settings.channelMode {
        case .stereo: return nil
        case .mono: return "Mono"
        case .left: return "Left only"
        case .right: return "Right only"
        }
    }
}

/// Split out so meter updates redraw only this view.
private struct SourceFader: View {
    var model: AppModel
    var row: SourceRow
    var settings: SourceSettings

    var body: some View {
        VolumeSlider(value: settings.volume,
                     level: model.state.levelMeters ? model.meters.sources[row.id] ?? 0 : nil,
                     muted: settings.muted) {
            model.setVolume($0, for: row)
        }
    }
}

private struct TabRowView: View {
    var model: AppModel
    var tab: TabRow

    var body: some View {
        HStack(spacing: 9) {
            TabIcon(tab: tab)
                .frame(width: 24)
            Text(tab.title.isEmpty ? tab.host : tab.title)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(tab.host)
            VolumeSlider(value: tab.volume, level: nil, muted: tab.muted, maximum: 1) {
                model.setTabVolume($0, for: tab)
            }
            .frame(width: 112, height: Layout.tabHeight - 8)
            MuteButton(muted: tab.muted) { model.toggleTabMute(tab) }
        }
        .padding(.leading, 26)
        .padding(.trailing, 8)
        .frame(height: Layout.tabHeight)
        .transition(.opacity)
    }
}

/// The site's favicon, or a plain symbol until it has loaded or when the
/// page has none.
private struct TabIcon: View {
    var tab: TabRow

    var body: some View {
        if let image = FaviconStore.shared.image(for: tab.favIconURL) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: 14, height: 14)
                .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                .opacity(tab.muted ? 0.5 : 1)
        } else {
            Image(systemName: tab.audible && !tab.muted ? "speaker.wave.1" : "macwindow")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        }
    }
}

// MARK: - Sending into an app

/// The "+" after the last column. An app cannot be handed sound directly;
/// this explains the one way in, and is where unused virtual mics can be
/// brought back as columns.
private struct AddAppButton: View {
    @Bindable var model: AppModel
    var openSetup: () -> Void
    @State private var showing = false
    @State private var hovering = false

    var body: some View {
        Button {
            showing.toggle()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(hovering || showing ? .primary : .tertiary)
                .frame(width: Layout.addButton - 8, height: Layout.addButton - 8)
                .background(Circle().fill(hovering || showing ? Color.hoverFill : .clear))
                .overlay(Circle().strokeBorder(Color.line, lineWidth: 1))
                .frame(width: Layout.addButton, height: Layout.addButton)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help("Send sound into an app")
        .popover(isPresented: $showing, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Send sound into an app")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                if model.hasVirtualMicrophones {
                    Text("In the app, choose Crosspoint Mic as its microphone. In Discord that is Voice & Video, Input Device.")
                    Text("While the app is recording, it gets its own column here. Every app hears only what you pin to its column, and starts out with your microphone.")
                } else if model.driverNeedsUpdate {
                    Text("This needs the new Crosspoint driver. The update button is at the bottom of this panel.")
                } else {
                    Text("This needs the Crosspoint driver. It brings Crosspoint Mic, a microphone that carries whatever you pin to it. Apps record from it like from any other microphone.")
                    Button("Open the setup guide") {
                        showing = false
                        openSetup()
                    }
                    .controlSize(.small)
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(14)
            .frame(width: 280)
        }
    }
}

// MARK: - Destination header

private struct DestinationHeader: View {
    var model: AppModel
    var column: DestinationColumn
    var height: CGFloat
    var highlighted: Bool
    @State private var showingControls = false
    @State private var hovering = false

    var body: some View {
        let settings = model.settings(for: column)
        let muted = settings.muted || (model.volumeDevice(for: column)?.isMuted ?? false)
        let lit = highlighted || hovering || showingControls

        Button {
            showingControls.toggle()
        } label: {
            VStack(spacing: 5) {
                // Angled, so a name can be read without tilting the head and
                // may run over the columns to its right.
                Color.clear
                    .frame(width: Layout.cell, height: height - Layout.columnFoot)
                    .overlay(alignment: .bottomLeading) {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(column.name)
                                .font(.system(size: 12, weight: lit || column.isSystemDefault ? .medium : .regular))
                                .lineLimit(1)
                            if let subtitle = column.subtitle {
                                Text(subtitle)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: Layout.labelLength, alignment: .leading)
                        .fixedSize()
                        .rotationEffect(.degrees(-Layout.labelAngle), anchor: .bottomLeading)
                        .offset(x: Layout.cell / 2 + 5, y: -2)
                    }

                if !muted, let icon = IconProvider.icon(path: column.iconPath) {
                    // The app that listens on this virtual mic.
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 18, height: 18)
                } else {
                    Image(systemName: muted ? "speaker.slash.fill" : column.symbol)
                        .font(.system(size: 12.5))
                        .foregroundStyle(muted ? AnyShapeStyle(.red) : AnyShapeStyle(lit ? .primary : .secondary))
                        .contentTransition(.symbolEffect(.replace))
                        .frame(height: 18)
                }

                DestinationMeter(model: model, column: column)
                    .padding(.bottom, 6)
            }
            .frame(width: Layout.cell, height: height, alignment: .bottom)
            .background(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(lit ? Color.hoverFill : .clear)
                    .frame(height: 40)
                    .padding(.horizontal, 3)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(column.isOnline ? 1 : 0.45)
        .onHover { hovering = $0 }
        .popover(isPresented: $showingControls, arrowEdge: .top) {
            DestinationControls(model: model, column: column)
                .tint(model.accent)
        }
        .help(column.subtitle.map { "\(column.name), \($0)" } ?? column.name)
        .accessibilityLabel(column.name)
        .contextMenu {
            if let device = model.volumeDevice(for: column) {
                Button(device.isMuted ? "Unmute" : "Mute") { model.toggleDeviceMute(uid: device.uid) }
            } else {
                Button(settings.muted ? "Unmute" : "Mute") { model.toggleMute(column) }
            }
            if column.isOnline, let uid = column.id.deviceUID {
                Button("Switch off this output") { model.setEnabled(false, device: uid, input: false) }
            }
        }
    }
}

private struct DestinationMeter: View {
    var model: AppModel
    var column: DestinationColumn

    var body: some View {
        let level = column.meterKey.flatMap { model.meters.devices[$0] } ?? 0
        SegmentMeter(position: meterPosition(level), segments: 7)
            .frame(width: 24, height: 3)
            .opacity(model.state.levelMeters ? 1 : 0)
    }
}

struct DestinationControls: View {
    var model: AppModel
    var column: DestinationColumn

    var body: some View {
        let settings = model.settings(for: column)
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(column.name).font(.system(size: 13, weight: .semibold))
                if let subtitle = column.subtitle {
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            if let device = model.volumeDevice(for: column), let volume = device.volume {
                // A real device: this is its own volume, shared with the
                // volume keys.
                HStack(spacing: 8) {
                    VolumeSlider(value: volume, level: nil, muted: device.isMuted, maximum: 1) {
                        model.setDeviceVolume($0, uid: device.uid)
                    }
                    .frame(height: 22)
                    MuteButton(muted: device.isMuted) { model.toggleDeviceMute(uid: device.uid) }
                }
                Text("Volume of the device itself")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else {
                // No volume of its own (a display, a virtual mic): scale
                // what Crosspoint sends there instead.
                HStack(spacing: 8) {
                    VolumeSlider(value: settings.volume, level: nil, muted: settings.muted) {
                        model.setVolume($0, for: column)
                    }
                    .frame(height: 22)
                    MuteButton(muted: settings.muted) { model.toggleMute(column) }
                }
                Text("Level of what Crosspoint sends here")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            if column.isOnline, model.isBluetooth(column), let uid = column.deviceUID {
                HeadphoneControls(deviceUID: uid, battery: model.battery(ofDeviceUID: uid),
                                  isSample: model.sampleHeadphones != nil)
            }
            if let bundleID = column.id.listenerKey, MicrophoneMode.isAvailable {
                Divider()
                HStack {
                    Text("Mic mode in \(column.name)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    MicModeMenu(bundleID: bundleID)
                }
                Text("Voice Isolation keeps only speech. Use Standard when this app should also hear music or game sound you pin here.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !column.isOnline {
                Button("Remove from matrix") { model.forget(column) }
                    .controlSize(.small)
            } else if let uid = column.id.deviceUID {
                Button("Switch off this output") { model.setEnabled(false, device: uid, input: false) }
                    .controlSize(.small)
                    .help("Hides it and stops anything from playing to it. Switch it back on in Settings.")
            }
        }
        .padding(14)
        .frame(width: 250)
    }
}

/// Listening mode and battery of AirPods and similar headphones.
private struct HeadphoneControls: View {
    var deviceUID: String
    /// As the model last read it: the same numbers the corner shows.
    var battery: HeadphoneStatus?
    /// A snapshot, where there are no real headphones: the listening modes
    /// are fixed content and nothing is read or set.
    var isSample = false

    @State private var noise: Headphones.NoiseControl?

    var body: some View {
        let shown = isSample ? Headphones.NoiseControl(
            mode: .noiseCancellation, available: [.off, .transparency, .adaptive, .noiseCancellation],
            canChange: true) : noise

        VStack(alignment: .leading, spacing: 8) {
            if let battery, let text = batteryText(battery) {
                Label(text, systemImage: "battery.75percent")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            if let shown, shown.available.count > 1 {
                Divider()
                Text("Listening mode")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(shown.available, id: \.self) { mode in
                        ModeRow(title: mode.title, selected: shown.mode == mode) { choose(mode) }
                            .disabled(!shown.canChange)
                    }
                }
            }
        }
        .task {
            guard !isSample else { return }
            // The mode can change on the stems or in Control Center, so keep
            // looking while this is open.
            while !Task.isCancelled {
                noise = Headphones.noiseControl(forDeviceUID: deviceUID)
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func choose(_ mode: ListeningMode) {
        guard !isSample else { return }
        Headphones.setListeningMode(mode, forDeviceUID: deviceUID)
        // No optimistic checkmark: the next read shows what the headphones did.
    }

    private func batteryText(_ status: HeadphoneStatus) -> String? {
        var parts: [String] = []
        if let left = status.batteryLeft { parts.append("Left \(left) %") }
        if let right = status.batteryRight { parts.append("Right \(right) %") }
        if let single = status.batterySingle, parts.isEmpty { parts.append("\(single) %") }
        if let charging = status.batteryCase { parts.append("Case \(charging) %") }
        return parts.isEmpty ? nil : parts.joined(separator: "   ")
    }
}

private struct ModeRow: View {
    var title: String
    var selected: Bool
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .semibold))
                    .opacity(selected ? 1 : 0)
                    .frame(width: 14)
                Text(title).font(.system(size: 12.5))
                Spacer()
            }
            .padding(.horizontal, 6)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(hovering ? Color.hoverFill : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
