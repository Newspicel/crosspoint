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
    /// The microphone macOS currently uses. Its pins follow the system
    /// input when that moves to another device.
    var isSystemDefault = false
    /// Device behind an input row.
    var deviceUID: String?
    var tabs: [TabRow] = []
    /// Set for a row that stands for more than itself: the system's
    /// microphone, whose pins may be stored under either of its names.
    var pinEndpoints: [EndpointID]?

    /// Every endpoint a pin of this row may be stored under.
    var endpoints: [EndpointID] { pinEndpoints ?? [id] }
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
    /// Device the column plays on.
    var deviceUID: String?
    /// App icon to show instead of the symbol, for an app that listens on
    /// the virtual mic.
    var iconPath: String?
    /// Key of this column's level meter.
    var meterKey: String?
    /// The output macOS currently uses. Its pins follow the system output
    /// when that moves to another device.
    var isSystemDefault = false
    /// Set for a column that stands for more than itself: the system's
    /// output, whose pins may be stored under either of its names.
    var pinEndpoints: [EndpointID]?

    /// Every endpoint a pin of this column may be stored under.
    var endpoints: [EndpointID] { pinEndpoints ?? [id] }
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
    /// Goes up by one for every lamp test; the matrix lights every
    /// crosspoint when it changes.
    private(set) var lampTest = 0
    /// What the corner says while a lamp test runs.
    private(set) var lampTestNote: String?
    /// What the corner says about picking or connecting an output, while
    /// there is something to say.
    private(set) var outputNote: String?
    /// The output that is being asked to connect right now.
    private(set) var connectingOutput: String?
    @ObservationIgnored private var outputNotes = 0
    /// An output to make the system's as soon as it shows up, and how long
    /// to wait for it.
    @ObservationIgnored private var awaitedOutput: (uid: String, name: String, until: Date)?
    @ObservationIgnored private var panelVisible = false
    /// Headphone state shown in snapshots, where there is no Bluetooth.
    @ObservationIgnored var sampleHeadphones: HeadphoneStatus?
    /// Battery of the Bluetooth output the Mac plays on, by device UID.
    private(set) var battery: [String: HeadphoneStatus] = [:]
    @ObservationIgnored private var batteryTask: Task<Void, Never>?

    let meters = MeterStore()
    let updater = Updater()

    @ObservationIgnored private let engine: AudioEngine?
    @ObservationIgnored private let store: StateStore?
    @ObservationIgnored private let bridge: BrowserBridgeServer?

    nonisolated static var supportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Crosspoint", isDirectory: true)
    }

    init() {
        let store = StateStore(url: Self.supportDirectory.appendingPathComponent("state.json"))
        let engine = AudioEngine()
        self.store = store
        self.engine = engine
        // The extension folder is brought up to date first, so an extension
        // told to reload finds the new files.
        SystemIntegration.refreshBrowserSetup()
        self.bridge = BrowserBridgeServer(extensionVersion: SystemIntegration.bundledExtensionVersion)
        state = store.load()
        refreshPermissions()

        engine.onEnvironmentChanged = { [weak self] in self?.environmentDidChange() }
        engine.onLevelsChanged = { [weak self] in
            guard let self, let engine = self.engine else { return }
            self.meters.sources = engine.levels.sources
            self.meters.devices = engine.levels.devices
        }
        engine.start()
        updater.setAutomatic(state.checkForUpdates && SystemIntegration.isRunningFromBundle)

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
        panelVisible = visible
        if visible {
            refreshPermissions()
            engine?.refresh()   // what is shown should be current the moment it opens
            updateBatteryPolling()
        } else {
            // Nobody is looking: stop asking, rather than ask once more.
            batteryTask?.cancel()
            batteryTask = nil
        }
        updateMetering()
    }

    /// The self-test of a hardware routing matrix: every crosspoint lights
    /// up once, so a dead lamp would show. Here they cannot fail. Started by
    /// clicking the system output's icon ten times.
    func runLampTest() {
        let crosspoints = (inputRows.count + appRows.count) * columns.count
        lampTest += 1
        let run = lampTest
        lampTestNote = "Lamp test · \(crosspoints) of \(crosspoints)"
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, self.lampTest == run else { return }
            self.lampTestNote = nil
        }
    }

    /// Battery of a device, for showing next to its name.
    func battery(of device: DeviceInfo) -> HeadphoneStatus? {
        guard device.kind == .bluetooth else { return nil }
        return battery[device.uid] ?? sampleHeadphones
    }

    func battery(ofDeviceUID uid: String) -> HeadphoneStatus? {
        environment.outputs.first { $0.uid == uid }.flatMap(battery(of:)) ?? sampleHeadphones
    }

    /// Battery in a few words, for a column that has no room for more: the
    /// earbud that will run out first.
    func batterySummary(of device: DeviceInfo) -> String? {
        guard let status = battery(of: device) else { return nil }
        let levels = [status.batteryLeft, status.batteryRight].compactMap { $0 }
        guard let level = levels.min() ?? status.batterySingle else { return nil }
        return "Battery \(level) %"
    }

    /// Reads the battery of the Bluetooth outputs: once when the app starts,
    /// so the panel has it the first time it opens, then every half minute
    /// while the panel is open. It comes from the system's own Bluetooth
    /// report, which includes the charging case and needs no permission.
    private func updateBatteryPolling() {
        batteryTask?.cancel()
        batteryTask = nil
        guard engine != nil else { return }
        let once = !panelVisible
        batteryTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let uids = self.environment.outputs.filter { $0.kind == .bluetooth }.map(\.uid)
                if !uids.isEmpty {
                    let read = await Headphones.reportedBatteries(forDeviceUIDs: uids)
                    if Task.isCancelled { return }
                    if read != self.battery { self.battery = read }
                }
                if once { return }
                try? await Task.sleep(for: .seconds(uids.isEmpty ? 5 : 30))
            }
        }
    }

    /// Meters run only while someone can see them, and only if wanted: they
    /// are what makes macOS show its recording indicator when the panel opens.
    private func updateMetering() {
        engine?.setMetering(panelVisible && state.levelMeters)
    }

    /// The colour picked in Settings, `nil` for the system's own.
    var accent: Color? { state.accentColor.flatMap { Color(hex: $0) } }

    func setAccentColor(_ hex: String?) {
        mutate { $0.accentColor = hex }
    }

    func setCheckForUpdates(_ enabled: Bool) {
        mutate { $0.checkForUpdates = enabled }
        updater.setAutomatic(enabled && SystemIntegration.isRunningFromBundle)
    }

    func setLevelMeters(_ enabled: Bool) {
        mutate { $0.levelMeters = enabled }
        updateMetering()
    }

    /// Writes what the engine is doing right now next to the settings
    /// file. Triggered from outside with `Crosspoint --status`.
    func writeLiveReport() {
        guard let engine else { return }
        let text = "panel \(panelVisible ? "open" : "closed"), level meters \(state.levelMeters ? "on" : "off")\n"
            + engine.liveReport() + "\n"
        try? FileManager.default.createDirectory(at: Self.supportDirectory, withIntermediateDirectories: true)
        try? text.write(to: Self.supportDirectory.appendingPathComponent("status.txt"), atomically: true, encoding: .utf8)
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
        // Once allowed there is nothing to learn from asking again, and this
        // runs every time the panel opens: leave macOS's microphone
        // machinery alone unless there is a reason to touch it.
        if microphonePermission != .authorized {
            microphonePermission = MicrophonePermission.status
        }
    }

    func requestCapturePermission() {
        AudioCapturePermission.request { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refreshPermissions()
                self.updateMetering()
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
        let bluetoothBefore = environment.outputs.filter { $0.kind == .bluetooth }.map(\.uid)
        let outputsBefore = Set(environment.outputs.map(\.uid))
        environment = engine.environment
        apps = engine.apps
        // Headphones that just connected: read their battery now, so it is
        // there when the panel opens.
        let bluetooth = environment.outputs.filter { $0.kind == .bluetooth }.map(\.uid)
        if bluetooth != bluetoothBefore {
            battery = battery.filter { bluetooth.contains($0.key) }
            if !bluetooth.isEmpty { updateBatteryPolling() }
        }
        var next = state
        // Virtual mics used to sit in the microphone list. A document from
        // then that had one on top meant "use it as the system input".
        if next.inputPriority.first == CrosspointDriver.microphoneUID, next.enforceDefaultInput {
            next.virtualMicIsSystemInput = true
        }
        // Pins used to go to the virtual mic as a device. They now go to the
        // app that listens, so the old ones have nowhere to point.
        for (id, settings) in next.sources where settings.routes?.keys.contains(where: Self.isFeed) == true {
            next.updateSource(id) { $0.routes = $0.routes?.filter { !Self.isFeed($0.key) } }
        }
        next.inputPriority.removeAll { $0.hasPrefix("CrosspointMic:") }
        next.noteDevices(outputs: environment.outputs.filter { !$0.isCrosspointBus }.map(\.uid),
                         inputs: environment.inputs.filter { !$0.isCrosspointBus }.map(\.uid))
        next.rememberDeviceNames(environment.outputs + environment.inputs)
        // An output picked by hand gives way when it disconnects or when
        // something the list ranks higher connects. The first report after
        // launch is not "everything just connected".
        let connected = environment.outputs.filter { !$0.isCrosspointBus }.map(\.uid)
        next.reviewChosenOutput(connected: connected,
                                appeared: outputsBefore.isEmpty ? [] : Set(connected).subtracting(outputsBefore))
        rememberNames(in: &next)
        welcomeListeners(in: &next)
        if next != state {
            state = next
            store?.save(state)
        }
        applyPlan()
        // Headphones that were asked to connect have arrived.
        if let awaited = awaitedOutput {
            if connected.contains(awaited.uid) {
                awaitedOutput = nil
                connectingOutput = nil
                say("\(awaited.name) connected", for: 3)
                useAsSystemOutput(awaited.uid)
            } else if awaited.until < Date() {
                awaitedOutput = nil
            }
        }
    }

    // MARK: Picking the system output

    /// Connected outputs that can be the one macOS plays on.
    var selectableOutputs: [DeviceInfo] {
        environment.outputs.filter { !$0.isCrosspointBus && state.isEnabled($0.uid, input: false) }
    }

    /// Headphones this Mac knows that are not connected right now.
    var connectableOutputs: [DeviceInfo] {
        state.connectableOutputs(connected: environment.outputs.map(\.uid))
    }

    /// Makes a connected output the one macOS plays on. With "keep the
    /// system output on the priority list" on, the list would move it
    /// straight back, so the pick is remembered and goes ahead of the list
    /// until that device disconnects or a higher one connects.
    func useAsSystemOutput(_ uid: String) {
        guard selectableOutputs.contains(where: { $0.uid == uid }) else { return }
        if state.enforceDefaultOutput {
            mutate { $0.chosenOutputUID = uid }
        } else {
            engine?.setSystemOutput(uid: uid)
        }
    }

    /// Asks headphones to play for this Mac, connecting them first if they
    /// are not, and makes them the system output once they are there.
    func connectOutput(_ device: DeviceInfo) {
        guard connectingOutput == nil else { return }
        connectingOutput = device.uid
        // Core Audio lists the device a moment after it has been asked;
        // `environmentDidChange` takes it from there. A device that is still
        // missing after this long is not coming.
        let deadline = Date().addingTimeInterval(40)
        awaitedOutput = (device.uid, device.name, deadline)
        say("Connecting to \(device.name)…", for: 40)
        // macOS brings headphones over only after it saw the system output
        // on a real device; see `AudioEngine.showRealOutputBriefly`.
        engine?.showRealOutputBriefly()
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            let outcome = await BluetoothConnect.connect(deviceUID: device.uid)
            guard let self else { return }
            switch outcome {
            case .connected:
                self.engine?.refresh()
                try? await Task.sleep(for: .seconds(10))
                // Still waiting for this very attempt: say so, instead of
                // leaving the panel as if nothing had been asked.
                guard self.awaitedOutput?.until == deadline else { return }
                self.giveUpConnecting("\(device.name) did not switch to this Mac", for: 6)
            case .notAllowed:
                self.giveUpConnecting("Allow Bluetooth for Crosspoint, then try again", for: 8)
            case .failed:
                self.giveUpConnecting("\(device.name) did not answer", for: 6)
            }
        }
    }

    private func giveUpConnecting(_ note: String, for seconds: Double) {
        awaitedOutput = nil
        connectingOutput = nil
        say(note, for: seconds)
    }

    private func say(_ note: String, for seconds: Double) {
        outputNotes += 1
        let run = outputNotes
        outputNote = note
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, self.outputNotes == run else { return }
            self.outputNote = nil
        }
    }

    /// Keeps the names of configured apps, so they can still be shown when
    /// the app is not running. Devices are noted by `rememberDeviceNames`.
    private func rememberNames(in state: inout RoutingState) {
        for (id, settings) in state.sources {
            guard let name = apps.first(where: { $0.id == id })?.name, settings.lastKnownName != name else { continue }
            state.sources[id]?.lastKnownName = name
        }
    }

    private static func isFeed(_ id: EndpointID) -> Bool {
        id.deviceUID?.hasPrefix("CrosspointFeed:") == true
    }

    /// Remembers the apps that listen on the virtual mic, so their column
    /// keeps its name between calls. An app seen for the first time gets the
    /// system microphone pinned to it: someone who picks Crosspoint Mic in a
    /// call app expects to be heard.
    private func welcomeListeners(in state: inout RoutingState) {
        for listener in environment.listeners {
            if state.destinations[listener.id]?.lastKnownName != listener.name {
                state.updateDestination(listener.id) { $0.lastKnownName = listener.name }
            }
            guard let key = listener.id.listenerKey, !state.knownListeners.contains(key) else { continue }
            state.knownListeners.insert(key)
            if !state.isRouted(.primaryInput, kind: .input, to: listener.id) {
                state.toggleRoute(from: .primaryInput, kind: .input, to: listener.id)
            }
        }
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

    // The system's row and column each stand for two stored endpoints.
    // Which ones is decided in RouteCore's `Matrix`, next to the resolver;
    // the rows and columns here carry that answer as `endpoints`.

    func toggleRoute(from row: SourceRow, to column: DestinationColumn) {
        mutate { $0.togglePin(sources: row.endpoints, kind: row.kind, destinations: column.endpoints) }
        ensurePermission(for: row.kind)
    }

    func setRouteGain(_ gain: Double, from row: SourceRow, to column: DestinationColumn) {
        mutate { $0.setPinGain(gain, sources: row.endpoints, kind: row.kind, destinations: column.endpoints) }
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
        // The system microphone's row also shows the pins stored under the
        // device itself; a reset that left those would not look like one.
        mutate { $0.resetSources(row.endpoints) }
    }

    func setVolume(_ volume: Double, for column: DestinationColumn) {
        mutate { $0.updateDestination(column.id) { $0.volume = volume } }
    }

    func toggleMute(_ column: DestinationColumn) {
        mutate { $0.updateDestination(column.id) { $0.muted.toggle() } }
    }

    // MARK: System volume

    /// The device macOS plays on, the one the volume keys control.
    var systemOutput: DeviceInfo? {
        environment.outputs.first { $0.uid == environment.defaultOutputUID }
    }

    /// The real device behind a column, if it has its own volume control.
    func volumeDevice(for column: DestinationColumn) -> DeviceInfo? {
        environment.outputs.first { $0.uid == column.deviceUID && $0.volume != nil }
    }

    func setDeviceVolume(_ volume: Double, uid: String) {
        // Shown at once; Core Audio confirms a moment later.
        if let index = environment.outputs.firstIndex(where: { $0.uid == uid }) {
            environment.outputs[index].volume = min(max(volume, 0), 1)
        }
        engine?.setOutputVolume(volume, uid: uid)
    }

    func toggleDeviceMute(uid: String) {
        guard let index = environment.outputs.firstIndex(where: { $0.uid == uid }) else { return }
        environment.outputs[index].isMuted.toggle()
        engine?.setOutputMuted(environment.outputs[index].isMuted, uid: uid)
    }

    /// Whether this column is a Bluetooth device, which may be headphones
    /// with a listening mode.
    func isBluetooth(_ column: DestinationColumn) -> Bool {
        environment.outputs.first { $0.uid == column.deviceUID }?.kind == .bluetooth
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

    /// Both "keep the system on the list" switches at once.
    var keepsSystemOnList: Bool { state.enforceDefaultOutput && state.enforceDefaultInput }

    func setKeepsSystemOnList(_ enabled: Bool) {
        mutate {
            $0.enforceDefaultOutput = enabled
            $0.enforceDefaultInput = enabled
        }
    }

    /// The virtual microphone is the macOS input, so apps set to "Default"
    /// become listeners without any change in the app.
    var virtualMicIsSystemInput: Bool { state.virtualMicIsSystemInput }

    func setVirtualMicIsSystemInput(_ enabled: Bool) {
        mutate { $0.virtualMicIsSystemInput = enabled }
        if enabled { ensurePermission(for: .input) }
    }

    func setBlockDisabledDevices(_ enabled: Bool) { mutate { $0.blockDisabledDevices = enabled } }

    func setEnforceDefaultOutput(_ enabled: Bool) {
        mutate {
            $0.enforceDefaultOutput = enabled
            // The list decides again from here, in either direction.
            $0.chosenOutputUID = nil
        }
    }
    func setEnforceDefaultInput(_ enabled: Bool) { mutate { $0.enforceDefaultInput = enabled } }

    /// Whether this browser's extension is talking to us right now. The only
    /// real proof that the extension is installed and working.
    func isConnected(_ browser: NativeHostInstaller.Browser) -> Bool {
        sessions.contains { $0.bundleID == browser.bundleID }
    }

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
            break   // asked for only when an app plays past Crosspoint (appsPastCrosspoint)
        case .input:
            if microphonePermission == .notDetermined { requestMicrophonePermission() }
        }
    }

    // MARK: Derived content

    func settings(for row: SourceRow) -> SourceSettings { state.settings(for: row.id) }
    func settings(for column: DestinationColumn) -> DestinationSettings { state.settings(forDestination: column.id) }

    func routeGain(from row: SourceRow, to column: DestinationColumn) -> Double? {
        state.pinGain(sources: row.endpoints, kind: row.kind, destinations: column.endpoints)
    }

    /// Which rows there are is RouteCore's decision; here they get their
    /// icon and wording.
    var inputRows: [SourceRow] {
        Matrix.inputRows(state: state, environment: environment, plan: plan).map { row in
            let device = environment.inputs.first { $0.uid == row.deviceUID }
            guard row.isOnline, let device else {
                // A configured microphone that is unplugged right now.
                return SourceRow(id: row.id, kind: .input, name: row.name ?? "Unknown input",
                                 subtitle: "Not connected", symbol: "mic.slash",
                                 isOnline: false, isPlaying: false, deviceUID: row.deviceUID)
            }
            return SourceRow(id: row.id, kind: .input, name: device.name,
                             subtitle: row.isSystemDefault ? "System input" : nil,
                             symbol: Self.symbol(for: device, input: true),
                             isOnline: true, isPlaying: false,
                             isSystemDefault: row.isSystemDefault, deviceUID: device.uid,
                             pinEndpoints: row.endpoints)
        }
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
        // A browser whose tabs we know about gets a row even if it has not
        // made a sound since Crosspoint started: a tab turned down to 0 is
        // silent, and without the row there would be no slider to turn it
        // up again.
        for session in sessions where !session.tabs.isEmpty {
            guard let bundleID = session.bundleID, !rows.contains(where: { $0.id == .app(bundleID) }) else { continue }
            let path = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)?.path
            let name = path.map { FileManager.default.displayName(atPath: $0).replacingOccurrences(of: ".app", with: "") }
                ?? bundleID
            rows.append(SourceRow(id: .app(bundleID), kind: .app, name: name, subtitle: nil, symbol: nil,
                                  bundlePath: path, isOnline: true, isPlaying: false,
                                  tabs: session.tabs.map { tabRow($0, session: session.id) }))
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
        // Which columns there are is RouteCore's decision; here they get
        // their icon and wording.
        var columns: [DestinationColumn] = Matrix.deviceColumns(state: state, environment: environment, plan: plan)
            .compactMap { column in
                guard let device = environment.outputs.first(where: { $0.uid == column.deviceUID }) else { return nil }
                return DestinationColumn(id: column.id, name: device.name,
                                         subtitle: column.isSystemDefault ? "System output" : batterySummary(of: device),
                                         symbol: Self.symbol(for: device, input: false),
                                         isOnline: true, deviceUID: device.uid, meterKey: device.uid,
                                         isSystemDefault: column.isSystemDefault,
                                         pinEndpoints: column.endpoints)
            }
        columns += listenerColumns
        // Destinations that hold routes but are not connected.
        for column in Matrix.unpluggedColumns(state: state, shown: columns.map(\.id)) {
            columns.append(DestinationColumn(
                id: column.id, name: column.name ?? "Unknown device",
                subtitle: "Not connected", symbol: "bolt.horizontal.circle", isOnline: false, deviceUID: nil))
        }
        return columns
    }

    /// One column per app that hears the virtual mic: the ones listening
    /// now, and the ones that still hold pins from last time.
    private var listenerColumns: [DestinationColumn] {
        var columns: [DestinationColumn] = []
        let micName = environment.virtualMic?.name ?? "Crosspoint Mic"
        for listener in environment.listeners {
            columns.append(DestinationColumn(id: listener.id, name: listener.name, subtitle: "via \(micName)",
                                             symbol: "mic.badge.plus", isOnline: true, deviceUID: nil,
                                             iconPath: listener.iconPath, meterKey: listener.id.rawValue))
        }
        var remembered: Set<EndpointID> = []
        for settings in state.sources.values {
            for destination in (settings.routes ?? [:]).keys
            where destination.listenerKey != nil && !columns.contains(where: { $0.id == destination }) {
                remembered.insert(destination)
            }
        }
        for id in remembered.sorted(by: { $0.rawValue < $1.rawValue }) {
            let bundle = id.listenerKey.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)?.path }
            columns.append(DestinationColumn(
                id: id, name: state.destinations[id]?.lastKnownName ?? "An app",
                subtitle: "Not listening right now", symbol: "mic.badge.plus", isOnline: false, deviceUID: nil,
                iconPath: bundle, meterKey: nil))
        }
        return columns
    }

    var outputPriority: [DeviceInfo] { priorityList(state.outputPriority, in: environment.outputs) }
    var inputPriority: [DeviceInfo] { priorityList(state.inputPriority, in: environment.inputs) }

    private func priorityList(_ priority: [String], in devices: [DeviceInfo]) -> [DeviceInfo] {
        priority.map { uid in
            devices.first { $0.uid == uid }
                ?? DeviceInfo(uid: uid, name: state.deviceName(uid) ?? uid)
        }
    }

    func isEnabled(_ device: DeviceInfo, input: Bool) -> Bool {
        state.isEnabled(device.uid, input: input)
    }

    func setEnabled(_ enabled: Bool, device uid: String, input: Bool) {
        mutate { $0.setEnabled(enabled, uid: uid, input: input) }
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

    var hasVirtualMicrophones: Bool { environment.virtualMic != nil }
    /// An older driver is installed that cannot give each app its own mix.
    var driverNeedsUpdate: Bool { environment.driverNeedsUpdate }

    /// Apps play through Crosspoint's output device.
    var hasOutputDevice: Bool { environment.hasOutputDevice }

    /// Apps with settings of their own that play straight to a device they
    /// picked themselves. Crosspoint reaches them only with the permission
    /// to capture other apps' sound.
    var appsPastCrosspoint: [String] {
        let managed = Set(plan.sources.filter(\.managed).map(\.id))
        return environment.apps.filter { $0.playsDirect && managed.contains($0.id) }.map(\.name)
    }

    /// The icon says what the thing is (a laptop, a phone, earbuds) before
    /// it says which way the sound goes; the section already tells that.
    static func symbol(for device: DeviceInfo, input: Bool) -> String {
        let name = device.name.lowercased()
        if name.contains("airpods max") { return "airpods.max" }
        if name.contains("airpods pro") { return "airpods.pro" }
        if name.contains("airpods") { return "airpods" }
        if name.contains("beats") { return "beats.headphones" }
        if name.contains("homepod") { return "homepod.fill" }
        if name.contains("iphone") { return "iphone" }
        if name.contains("ipad") { return "ipad" }
        if name.contains("macbook") { return "laptopcomputer" }
        if name.contains("imac") || name.contains("studio display") { return "desktopcomputer" }
        if name.contains("mac mini") || name.contains("mac studio") { return "macmini.fill" }
        if device.isCrosspointBus { return "mic.badge.plus" }
        switch device.kind {
        case .builtIn:
            return name.contains("headphone") ? "headphones" : (input ? "mic.fill" : "speaker.wave.2.fill")
        case .bluetooth: return "headphones"
        case .usb: return input ? "mic.fill" : "hifispeaker.fill"
        case .display: return "display"
        case .airPlay: return "airplayaudio"
        case .virtual, .aggregate: return "waveform"
        case .other: return input ? "mic.fill" : "speaker.wave.2.fill"
        }
    }
}
