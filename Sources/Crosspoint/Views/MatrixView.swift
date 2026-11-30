import AppKit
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

    var body: some View {
        let items = items
        let columns = model.columns
        let wires = wires(items: items, columns: columns)

        HStack(alignment: .top, spacing: 0) {
            // Sources.
            VStack(alignment: .leading, spacing: 0) {
                Corner(model: model, openSettings: openSettings)
                    .frame(height: Layout.headerHeight)
                ForEach(items) { item in
                    switch item {
                    case .section(let title):
                        Text(title)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.leading, 8)
                            .frame(height: Layout.sectionHeight, alignment: .bottomLeading)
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
                            DestinationHeader(model: model, column: column, highlighted: hover.column == column.id)
                        }
                    }
                    .frame(height: Layout.headerHeight)

                    ZStack(alignment: .topLeading) {
                        ForEach(wires) { wire in
                            WireView(wire: wire, emphasized: hover.row == wire.row || hover.column == wire.column)
                        }
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(items) { item in
                                if case .source(let row) = item {
                                    HStack(spacing: 0) {
                                        ForEach(columns) { column in
                                            cell(row: row, column: column)
                                        }
                                    }
                                } else {
                                    Color.clear.frame(height: item.height)
                                }
                            }
                        }
                    }
                }
                .padding(.trailing, 6)
            }
            .frame(maxWidth: CGFloat(columns.count) * Layout.cell + 6)
        }
        .padding(.leading, 8)
        .padding(.bottom, 8)
        .animation(.gentle, value: items.map(\.id))
        .animation(.gentle, value: columns.map(\.id))
    }

    private func cell(row: SourceRow, column: DestinationColumn) -> some View {
        CrosspointCell(
            gain: model.routeGain(from: row, to: column),
            dormant: !row.isOnline || !column.isOnline,
            toggle: { model.toggleRoute(from: row, to: column) },
            setGain: { model.setRouteGain($0, from: row, to: column) }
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

/// The top-left corner: the panel's own controls, and where the two
/// "Primary" endpoints currently point.
private struct Corner: View {
    @Bindable var model: AppModel
    var openSettings: () -> Void

    var body: some View {
        let output = model.columns.first { $0.id == .primaryOutput }
        let input = model.inputRows.first { $0.id == .primaryInput }

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 2) {
                ToolButton(symbol: model.isPinned ? "pin.fill" : "pin", active: model.isPinned,
                           help: model.isPinned ? "Close when clicking elsewhere" : "Keep open") {
                    model.isPinned.toggle()
                }
                ToolButton(symbol: "gearshape", help: "Settings", action: openSettings)
            }
            .padding(.top, 8)
            .padding(.leading, 2)

            Spacer(minLength: 0)

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 5) {
                summaryRow("Plays on", value: output?.subtitle ?? "No output", online: output?.isOnline ?? false)
                summaryRow("Records from", value: input?.subtitle ?? "No microphone", online: input?.isOnline ?? false)
            }
            .padding(.leading, 8)
            .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func summaryRow(_ title: String, value: String, online: Bool) -> some View {
        GridRow {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(online ? .primary : .secondary)
                .lineLimit(1)
                .contentTransition(.opacity)
                .animation(.gentle, value: value)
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
        VolumeSlider(value: settings.volume, level: model.meters.sources[row.id] ?? 0, muted: settings.muted) {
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

// MARK: - Destination header

private struct DestinationHeader: View {
    var model: AppModel
    var column: DestinationColumn
    var highlighted: Bool
    @State private var showingControls = false
    @State private var hovering = false

    var body: some View {
        let settings = model.settings(for: column)
        let textLength = Layout.headerHeight - 46
        let lit = highlighted || hovering || showingControls

        Button {
            showingControls.toggle()
        } label: {
            VStack(spacing: 5) {
                VStack(alignment: .leading, spacing: -1) {
                    Text(column.name)
                        .font(.system(size: 12, weight: lit ? .medium : .regular))
                        .fontWidth(.condensed)
                        .lineLimit(1)
                    if let subtitle = column.subtitle {
                        Text(subtitle)
                            .font(.system(size: 10))
                            .fontWidth(.condensed)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(width: textLength, alignment: .leading)
                .rotationEffect(.degrees(-90))
                .frame(width: Layout.cell, height: textLength)

                Image(systemName: settings.muted ? "speaker.slash.fill" : column.symbol)
                    .font(.system(size: 12.5))
                    .foregroundStyle(settings.muted ? AnyShapeStyle(.red) : AnyShapeStyle(lit ? .primary : .secondary))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(height: 18)

                DestinationMeter(model: model, column: column)
                    .padding(.bottom, 6)
            }
            .frame(width: Layout.cell, height: Layout.headerHeight, alignment: .bottom)
            .background(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(lit ? Color.hoverFill : .clear)
                    .padding(.horizontal, 3)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(column.isOnline ? 1 : 0.45)
        .onHover { hovering = $0 }
        .popover(isPresented: $showingControls, arrowEdge: .top) {
            DestinationControls(model: model, column: column)
        }
        .help(column.subtitle.map { "\(column.name), \($0)" } ?? column.name)
        .accessibilityLabel(column.name)
    }
}

private struct DestinationMeter: View {
    var model: AppModel
    var column: DestinationColumn

    var body: some View {
        let level = column.deviceUID.flatMap { model.meters.devices[$0] } ?? 0
        SegmentMeter(position: meterPosition(level), segments: 7)
            .frame(width: 24, height: 3)
    }
}

private struct DestinationControls: View {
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
            HStack(spacing: 8) {
                VolumeSlider(value: settings.volume, level: nil, muted: settings.muted) {
                    model.setVolume($0, for: column)
                }
                .frame(height: 22)
                MuteButton(muted: settings.muted) { model.toggleMute(column) }
            }
            if !column.isOnline {
                Button("Remove from matrix") { model.forget(column) }
                    .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 240)
    }
}
