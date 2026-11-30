import AppKit
import AudioPlatform
import BrowserBridge
import Observation
import RouteCore
import SwiftUI

/// Meter values live apart from the model so 30 updates a second only
/// redraw the meters, not the whole matrix.
@MainActor @Observable
final class MeterStore {
    var sources: [EndpointID: Float] = [:]
    var devices: [String: Float] = [:]
}

struct SourceRow: Identifiable, Equatable {
    let id: EndpointID
    var kind: SourceKind
    var name: String
    var subtitle: String?
    var symbol: String?          // SF Symbol for inputs
    var bundlePath: String?
    var iconPath: String?
    var isOnline: Bool
    var isPlaying: Bool
    /// Device this row records from (inputs) for its meter.
    var tabs: [TabRow] = []
}

struct TabRow: Identifiable, Equatable {
    var id: String { "\(session.uuidString)#\(tabID)" }
    let session: UUID
    let tabID: Int
    var title: String
    var host: String
    var favIconURL: String?
    var volume: Double
    var muted: Bool
    var audible: Bool
}

struct DestinationColumn: Identifiable, Equatable {
    let id: EndpointID
    var name: String
    var subtitle: String?
    var symbol: String
    var isOnline: Bool
    /// Device the column currently plays on, for its meter.
    var deviceUID: String?
}

@MainActor @Observable
final class AppModel {
    private(set) var state: RoutingState
    private(set) var environment = RouteCore.Environment()
    private(set) var apps: [AudioApp] = []
    private(set) var plan = RoutingPlan()
    private(set) var sessions: [BrowserSession] = []
    private(set) var capturePermission: PermissionStatus = .unknown
    private(set) var microphonePermission: PermissionStatus = .unknown
    var isPinned = false

    let meters = MeterStore()

    @ObservationIgnored private let engine: AudioEngine?
    @ObservationIgnored private let store: StateStore?
    @ObservationIgnored private let bridge: BrowserBridgeServer?

    static var supportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Crosspoint", isDirectory: true)
    }

    init() {
        let store = StateStore(url: Self.supportDirectory.appendingPathComponent("state.json"))
        let engine = AudioEngine()
        self.store = store
        self.engine = engine
        self.bridge = BrowserBridgeServer()
        state = store.load()
        refreshPermissions()

        engine.onEnvironmentChanged = { [weak self] in self?.environmentDidChange() }
        engine.onLevelsChanged = { [weak self] in
            guard let self, let engine = self.engine else { return }
            self.meters.sources = engine.levels.sources
            self.meters.devices = engine.levels.devices
        }
        engine.start()

        bridge?.onSessionsChanged = { [weak self] sessions in self?.sessions = sessions }
        do {
            try bridge?.start()
        } catch {
            NSLog("Crosspoint: browser bridge unavailable: \(error.localizedDescription)")
        }
    }

    /// A model with fixed content and no audio, for snapshots.
    init(preview environment: RouteCore.Environment, state: RoutingState, sessions: [BrowserSession] = []) {
        engine = nil
        store = nil
        bridge = nil
        self.state = state
        self.environment = environment
        self.sessions = sessions
        capturePermission = .authorized
        microphonePermission = .authorized
        plan = Resolver.resolve(state: state, environment: environment)
    }

    // MARK: Lifecycle

    func panelVisibilityChanged(_ visible: Bool) {
        if visible { refreshPermissions() }
        engine?.setMetering(visible && capturePermission == .authorized)
    }

    func shutdown() {
        store?.save(state, after: 0)
        store?.flush()
        bridge?.stop()
        engine?.shutdown()
    }

    // MARK: Permissions

    func refreshPermissions() {
        guard engine != nil else { return }
        capturePermission = AudioCapturePermission.status
        microphonePermission = MicrophonePermission.status
    }

    func requestCapturePermission() {
        AudioCapturePermission.request { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refreshPermissions()
                self.engine?.setMetering(self.capturePermission == .authorized)
                self.engine?.refresh()
                self.applyPlan()
            }
        }
    }

    func requestMicrophonePermission() {
        MicrophonePermission.request { [weak self] _ in
            Task { @MainActor in
                self?.refreshPermissions()
                self?.applyPlan()
            }
        }
    }

    // MARK: Environment

    private func environmentDidChange() {
        guard let engine else { return }
        environment = engine.environment
        apps = engine.apps
        var next = state
        next.noteDevices(outputs: environment.outputs.filter { !$0.isCrosspointBus }.map(\.uid),
                         inputs: environment.inputs.map(\.uid))
        rememberNames(in: &next)
        if next != state {
            state = next
            store?.save(state)
        }
        applyPlan()
    }

    /// Keeps names of configured things, so they can still be shown when
    /// the device is unplugged or the app is not running.
    private func rememberNames(in state: inout RoutingState) {
        for (id, settings) in state.sources {
            let name = apps.first { $0.id == id }?.name
                ?? id.deviceUID.flatMap { uid in environment.inputs.first { $0.uid == uid }?.name }
            if let name, settings.lastKnownName != name {
                state.sources[id]?.lastKnownName = name
            }
            for destination in (settings.routes ?? [:]).keys {
                guard let uid = destination.deviceUID, let name = deviceName(uid),
                      state.destinations[destination]?.lastKnownName != name
                else { continue }
                state.updateDestination(destination) { $0.lastKnownName = name }
            }
        }
    }

    private func deviceName(_ uid: String) -> String? {
        environment.outputs.first { $0.uid == uid }?.name
            ?? environment.buses.first { $0.feedUID == uid }?.name
    }

    private func applyPlan() {
        plan = Resolver.resolve(state: state, environment: environment)
        engine?.apply(plan)
    }

    private func mutate(_ change: (inout RoutingState) -> Void) {
        var next = state
        change(&next)
        guard next != state else { return }
        state = next
        store?.save(state)
        applyPlan()
    }

    // MARK: Intents

    func toggleRoute(from row: SourceRow, to column: DestinationColumn) {
        mutate { $0.toggleRoute(from: row.id, kind: row.kind, to: column.id) }
        ensurePermission(for: row.kind)
    }

    func setRouteGain(_ gain: Double, from row: SourceRow, to column: DestinationColumn) {
        mutate { $0.setRouteGain(gain, from: row.id, kind: row.kind, to: column.id) }
    }

    func setVolume(_ volume: Double, for row: SourceRow) {
        mutate { $0.updateSource(row.id) { $0.volume = volume } }
        ensurePermission(for: row.kind)
    }

    func toggleMute(_ row: SourceRow) {
        mutate { $0.updateSource(row.id) { $0.muted.toggle() } }
        ensurePermission(for: row.kind)
    }

    func setChannelMode(_ mode: ChannelMode, for row: SourceRow) {
        mutate { $0.updateSource(row.id) { $0.channelMode = mode } }
        ensurePermission(for: row.kind)
    }

    func reset(_ row: SourceRow) {
        mutate { $0.resetSource(row.id) }
    }

    func setVolume(_ volume: Double, for column: DestinationColumn) {
        mutate { $0.updateDestination(column.id) { $0.volume = volume } }
    }

    func toggleMute(_ column: DestinationColumn) {
        mutate { $0.updateDestination(column.id) { $0.muted.toggle() } }
    }

    func forget(_ column: DestinationColumn) {
        mutate { state in
            for id in Array(state.sources.keys) {
                state.updateSource(id) { $0.routes?[column.id] = nil }
            }
            state.destinations[column.id] = nil
        }
    }

    func moveOutputPriority(from offsets: IndexSet, to destination: Int) {
        mutate { $0.outputPriority.move(fromOffsets: offsets, toOffset: destination) }
    }

    func moveInputPriority(from offsets: IndexSet, to destination: Int) {
        mutate { $0.inputPriority.move(fromOffsets: offsets, toOffset: destination) }
    }

    func setEnforceDefaultOutput(_ enabled: Bool) { mutate { $0.enforceDefaultOutput = enabled } }
    func setEnforceDefaultInput(_ enabled: Bool) { mutate { $0.enforceDefaultInput = enabled } }

    func setTabVolume(_ volume: Double, for tab: TabRow) {
        bridge?.setVolume(volume, tabID: tab.tabID, session: tab.session)
        updateTab(tab) { $0.volume = volume }
    }

    func toggleTabMute(_ tab: TabRow) {
        bridge?.setMuted(!tab.muted, tabID: tab.tabID, session: tab.session)
        updateTab(tab) { $0.muted.toggle() }
    }

    /// Optimistic update so the slider does not snap back while the browser
    /// confirms.
    private func updateTab(_ tab: TabRow, _ change: (inout BrowserTab) -> Void) {
        guard let s = sessions.firstIndex(where: { $0.id == tab.session }),
              let t = sessions[s].tabs.firstIndex(where: { $0.id == tab.tabID })
        else { return }
        change(&sessions[s].tabs[t])
    }

    private func ensurePermission(for kind: SourceKind) {
        guard engine != nil else { return }
        switch kind {
        case .app:
            if capturePermission == .notDetermined { requestCapturePermission() }
        case .input:
            if microphonePermission == .notDetermined { requestMicrophonePermission() }
        }
    }

    // MARK: Derived content

    func settings(for row: SourceRow) -> SourceSettings { state.settings(for: row.id) }
    func settings(for column: DestinationColumn) -> DestinationSettings { state.settings(forDestination: column.id) }

    func routeGain(from row: SourceRow, to column: DestinationColumn) -> Double? {
        state.routes(for: row.id, kind: row.kind)[column.id]
    }

    var inputRows: [SourceRow] {
        var rows: [SourceRow] = []
        let primary = plan.primaryInputUID.flatMap { uid in environment.inputs.first { $0.uid == uid } }
        rows.append(SourceRow(id: .primaryInput, kind: .input, name: "Primary Mic",
                              subtitle: primary?.name ?? "No microphone", symbol: "star.fill",
                              isOnline: primary != nil, isPlaying: false))
        for device in environment.inputs where !device.isCrosspointBus {
            rows.append(SourceRow(id: .device(device.uid), kind: .input, name: device.name,
                                  subtitle: nil, symbol: Self.symbol(for: device, input: true),
                                  isOnline: true, isPlaying: false))
        }
        // Configured microphones that are unplugged right now.
        for (id, settings) in state.sources.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            guard id.deviceUID != nil, settings.routes?.isEmpty == false,
                  !rows.contains(where: { $0.id == id })
            else { continue }
            rows.append(SourceRow(id: id, kind: .input, name: settings.lastKnownName ?? "Unknown input",
                                  subtitle: "Not connected", symbol: "mic.slash",
                                  isOnline: false, isPlaying: false))
        }
        return rows
    }

    var appRows: [SourceRow] {
        var rows = apps.map { app in
            SourceRow(id: app.id, kind: .app, name: app.name, subtitle: nil, symbol: nil,
                      bundlePath: app.bundlePath, iconPath: app.iconPath,
                      isOnline: true, isPlaying: app.isPlaying, tabs: tabs(for: app))
        }
        if apps.isEmpty {
            // Preview models describe apps only through the environment.
            rows = environment.apps.map {
                SourceRow(id: $0.id, kind: .app, name: $0.name, subtitle: nil, symbol: nil,
                          bundlePath: $0.id.appKey.flatMap {
                              NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)?.path
                          },
                          isOnline: true, isPlaying: $0.isPlaying, tabs: previewTabs(for: $0.id))
            }
        }
        for (id, settings) in state.sources.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            guard id.appKey != nil, let name = settings.lastKnownName,
                  !rows.contains(where: { $0.id == id })
            else { continue }
            rows.append(SourceRow(id: id, kind: .app, name: name, subtitle: "Not running", symbol: "app.dashed",
                                  isOnline: false, isPlaying: false))
        }
        return rows
    }

    private func tabs(for app: AudioApp) -> [TabRow] {
        sessions
            .filter { app.pids.contains($0.pid) || ($0.bundleID != nil && app.id == .app($0.bundleID!)) }
            .flatMap { session in session.tabs.map { tabRow($0, session: session.id) } }
    }

    private func previewTabs(for id: EndpointID) -> [TabRow] {
        sessions.filter { $0.bundleID.map(EndpointID.app) == id }
            .flatMap { session in session.tabs.map { tabRow($0, session: session.id) } }
    }

    private func tabRow(_ tab: BrowserTab, session: UUID) -> TabRow {
        TabRow(session: session, tabID: tab.id, title: tab.title, host: tab.host, favIconURL: tab.favIconURL,
               volume: tab.volume, muted: tab.muted, audible: tab.audible)
    }

    var columns: [DestinationColumn] {
        var columns: [DestinationColumn] = []
        let primary = plan.primaryOutputUID.flatMap { uid in environment.outputs.first { $0.uid == uid } }
        columns.append(DestinationColumn(id: .primaryOutput, name: "Primary",
                                         subtitle: primary?.name ?? "No output", symbol: "star.fill",
                                         isOnline: primary != nil, deviceUID: primary?.uid))
        for device in environment.outputs where !device.isCrosspointBus {
            columns.append(DestinationColumn(id: .device(device.uid), name: device.name, subtitle: nil,
                                             symbol: Self.symbol(for: device, input: false),
                                             isOnline: true, deviceUID: device.uid))
        }
        for bus in environment.buses {
            columns.append(DestinationColumn(id: .device(bus.feedUID), name: bus.name, subtitle: "Virtual mic",
                                             symbol: "mic.badge.plus", isOnline: true, deviceUID: bus.feedUID))
        }
        // Destinations that hold routes but are not connected.
        var offline: Set<EndpointID> = []
        for settings in state.sources.values {
            for destination in (settings.routes ?? [:]).keys
            where destination.deviceUID != nil && !columns.contains(where: { $0.id == destination }) {
                offline.insert(destination)
            }
        }
        for id in offline.sorted(by: { $0.rawValue < $1.rawValue }) {
            columns.append(DestinationColumn(
                id: id, name: state.destinations[id]?.lastKnownName ?? "Unknown device",
                subtitle: "Not connected", symbol: "bolt.horizontal.circle", isOnline: false, deviceUID: nil))
        }
        return columns
    }

    var outputPriority: [DeviceInfo] { priorityList(state.outputPriority, in: environment.outputs) }
    var inputPriority: [DeviceInfo] { priorityList(state.inputPriority, in: environment.inputs) }

    private func priorityList(_ priority: [String], in devices: [DeviceInfo]) -> [DeviceInfo] {
        priority.map { uid in
            devices.first { $0.uid == uid }
                ?? DeviceInfo(uid: uid, name: state.destinations[.device(uid)]?.lastKnownName
                    ?? state.sources[.device(uid)]?.lastKnownName ?? uid)
        }
    }

    func isAvailable(_ device: DeviceInfo, input: Bool) -> Bool {
        (input ? environment.inputs : environment.outputs).contains { $0.uid == device.uid }
    }

    func removeFromPriority(_ device: DeviceInfo, input: Bool) {
        mutate { state in
            if input {
                state.inputPriority.removeAll { $0 == device.uid }
            } else {
                state.outputPriority.removeAll { $0 == device.uid }
            }
        }
    }

    var hasVirtualMicrophones: Bool { !environment.buses.isEmpty }

    static func symbol(for device: DeviceInfo, input: Bool) -> String {
        let name = device.name.lowercased()
        if name.contains("airpods max") { return "airpods.max" }
        if name.contains("airpods pro") { return "airpods.pro" }
        if name.contains("airpods") { return "airpods" }
        if name.contains("beats") { return "beats.headphones" }
        if name.contains("homepod") { return "homepod.fill" }
        switch device.kind {
        case .builtIn: return input ? "mic.fill" : (name.contains("headphone") ? "headphones" : "laptopcomputer")
        case .bluetooth: return input ? "mic.fill" : "headphones"
        case .usb: return input ? "mic.fill" : "hifispeaker.fill"
        case .display: return "display"
        case .airPlay: return "airplayaudio"
        case .virtual, .aggregate: return "waveform"
        case .other: return input ? "mic.fill" : "speaker.wave.2.fill"
        }
    }
}
