import CoreAudio
import Foundation
import RTAudio
import RouteCore

/// Peak levels, 0...1, published about 30 times a second while metering.
public struct Levels: Sendable {
    public var sources: [EndpointID: Float] = [:]
    public var devices: [String: Float] = [:]
    public init() {}
}

/// The Core Audio backend: watches devices and apps, and turns a
/// `RoutingPlan` into taps, IOProcs and routes.
///
/// All Core Audio work happens on one private queue. The public properties
/// are main-thread mirrors.
public final class AudioEngine: RoutingBackend, @unchecked Sendable {
    // MARK: Main-actor state (the compiler checks this half)

    @MainActor public private(set) var environment = Environment()
    @MainActor public private(set) var apps: [AudioApp] = []
    @MainActor public private(set) var levels = Levels()
    @MainActor public var onEnvironmentChanged: (@MainActor () -> Void)?
    @MainActor public var onLevelsChanged: (@MainActor () -> Void)?

    // MARK: Engine-queue state
    //
    // Only touched on `queue`. This half is kept by this file, not by the
    // compiler, which is what `@unchecked Sendable` above stands for.

    private let queue = DispatchQueue(label: "crosspoint.engine", qos: .userInitiated)
    private var processes = ProcessCatalog()
    private var currentApps: [AudioApp] = []
    private var plan = RoutingPlan()
    private var sinks: [String: SinkUnit] = [:]
    private var captures: [EndpointID: CaptureUnit] = [:]
    /// Taps of managed apps that nothing captures right now: apps that are
    /// quiet, and apps without a single pin. A running capture keeps Core
    /// Audio busy on every cycle and the Mac from sleeping, so it only runs
    /// while the app plays. An idle tap silences only an app without pins;
    /// any other app plays through its own output for the moment until the
    /// capture is back.
    private var idleTaps: [EndpointID: ProcessTap] = [:]
    /// When each managed app was last seen playing, for `idleGrace`.
    private var lastPlaying: [EndpointID: DispatchTime] = [:]
    private var graceCheckScheduled = false
    /// How long a capture keeps running after its app went quiet, so a run
    /// of short sounds does not stop and start it for each one.
    private let idleGrace: DispatchTimeInterval = .seconds(15)
    /// Core Audio does not report a process starting to play, so quiet apps
    /// are looked at this often, and whenever an output starts running.
    private var wakeTimer: DispatchSourceTimer?
    private var runningListeners: [AudioObjectID: PropertyListener] = [:]
    private var metering = false
    private var meterTimer: DispatchSourceTimer?
    private var activityTimer: DispatchSourceTimer?
    private var lastActivity: [UInt64] = []
    private var systemListeners: [PropertyListener] = []
    private var processListeners: [AudioObjectID: [PropertyListener]] = [:]
    private var rateListeners: [AudioObjectID: [PropertyListener]] = [:]
    private var volumeListeners: [AudioObjectID: [PropertyListener]] = [:]
    /// Switched-off devices we hold exclusively, by UID.
    private var locks: [String: AudioObjectID] = [:]
    /// Which slot of the virtual mic each listening app reads.
    private var slots: [EndpointID: Int] = [:]
    /// The slot map last given to the driver, to avoid repeating it.
    private var sentSlotMap: [pid_t: Int] = [:]
    private var refreshScheduled = false
    private var started = false
    /// Set by `shutdown`. A refresh that was already scheduled must not
    /// build taps and locks again after everything was released.
    private var stopped = false
    private var defaultOutputUID: String?
    /// Set when a tap-only aggregate turned out not to run on this system.
    /// Taps then borrow the default output device as their clock.
    private var tapsNeedClock = false

    // The output device ("Crosspoint"), when the driver has one.
    private var bus: OutputBus?
    /// The output device while the driver offers it.
    private var busOutput: AudioObjectID?
    /// The real output behind it: where an app without settings of its own
    /// plays, and what the panel shows as the system output.
    private var mainOutputUID: String?
    /// Earlier main outputs, newest first, to fall back on.
    private var mainOutputHistory: [String]
    private static let mainOutputKey = "MainOutputHistory"
    /// Set while Crosspoint's output device is the system output, cleared
    /// on a clean quit. Found set at launch, the last run ended without
    /// handing the output back, and macOS picked some device on its own.
    private static let busActiveKey = "OutputDeviceActive"
    private var recovering: Bool
    private var markedActive = false
    /// Who plays into the output device, as the driver last said.
    private var busSlots: [BusSlot] = []
    /// What each playing slot of the Return is recorded with.
    private var slotCaptures: [Int: CaptureUnit] = [:]
    private var slotLastPlaying: [Int: DispatchTime] = [:]
    /// What each slot's capture last said it heard (`CaptureUnit.heard`),
    /// and when that last changed. A slot that only carries silence lets its
    /// outputs stop: an output that runs makes macOS count the Mac as
    /// playing, which keeps AirPods from switching to the iPhone, pulls them
    /// back from it, and has macOS hide them as soon as they hear nothing.
    private var slotHeard: [Int: UInt64] = [:]
    private var slotLastHeard: [Int: DispatchTime] = [:]
    /// How long a slot's outputs keep running after its last sound, so a
    /// pause in speech or between tracks does not stop and start them.
    private let audibleHold: DispatchTimeInterval = .seconds(8)
    private var soundWatchScheduled = false
    private var microphoneCheckScheduled = false
    private var microphoneRequested = false
    private var microphoneWaitLogged = false
    /// IO cycles each running unit had at the last look, for `checkForStalls`.
    private var ioCycles: [ObjectIdentifier: UInt64] = [:]
    private var stallTimer: DispatchSourceTimer?
    /// A latency held back until nothing plays on the output device.
    private var waitingLatency: Int?
    /// The recording of the Return that every slot capture borrows from.
    /// Runs while any slot is captured.
    private var returnCapture: ReturnCapture?
    private var busListeners: [PropertyListener] = []
    /// Apps seen playing straight to a device instead: only they need taps.
    private var directApps: Set<EndpointID> = []
    /// The volume both the output device and the main output had when last
    /// in step.
    private var mirrored: (uid: String, volume: Float32, muted: Bool)?
    /// Crosspoint's own gain on the main output, for one without a volume.
    private var mainGain: Float = 1
    private var sentLatency: Int?
    /// The real output `sentLatency` was worked out for.
    private var sentLatencyOutputUID: String?
    /// The capture of the slot shared by everything the driver could not
    /// tell apart.
    private static let sharedSlotID = EndpointID(rawValue: "bus:shared")

    public init() {
        mainOutputHistory = UserDefaults.standard.stringArray(forKey: Self.mainOutputKey) ?? []
        recovering = UserDefaults.standard.bool(forKey: Self.busActiveKey)
        mainOutputUID = mainOutputHistory.first
    }

    // MARK: Public API (any thread)

    public func start() {
        queue.async { [self] in
            guard !started, !stopped else { return }
            started = true
            let refresh: () -> Void = { [weak self] in self?.scheduleRefresh() }
            for selector in [kAudioHardwarePropertyDevices,
                             kAudioHardwarePropertyDefaultOutputDevice,
                             kAudioHardwarePropertyDefaultInputDevice,
                             kAudioHardwarePropertyProcessObjectList] {
                if let listener = PropertyListener(object: .system, selector: selector, queue: queue, handler: refresh) {
                    systemListeners.append(listener)
                }
            }
            refreshEnvironment()

            // Core Audio's "this process started playing" notifications do
            // not arrive reliably, so an app could start playing, or start
            // recording Crosspoint Mic, without ever getting its row. A
            // cheap look every second and a half catches what they miss.
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1.5, repeating: 1.5, leeway: .milliseconds(300))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let activity = ProcessCatalog.activitySignature()
                if activity != self.lastActivity {
                    self.lastActivity = activity
                    self.refreshEnvironment()
                }
            }
            timer.resume()
            activityTimer = timer

            let stalls = DispatchSource.makeTimerSource(queue: queue)
            stalls.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(500))
            stalls.setEventHandler { [weak self] in self?.checkForStalls() }
            stalls.resume()
            stallTimer = stalls
        }
    }

    public func apply(_ plan: RoutingPlan) {
        queue.async { [self] in
            self.plan = plan
            reconcile()
        }
    }

    /// Level meters need taps on apps that are otherwise left alone, so they
    /// only run while something is looking at them.
    public func setMetering(_ enabled: Bool) {
        queue.async { [self] in
            guard metering != enabled else { return }
            metering = enabled
            if enabled {
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now(), repeating: .milliseconds(33), leeway: .milliseconds(5))
                timer.setEventHandler { [weak self] in self?.publishLevels() }
                timer.resume()
                meterTimer = timer
            } else {
                meterTimer?.cancel()
                meterTimer = nil
                DispatchQueue.main.async { [self] in
                    levels = Levels()
                    onLevelsChanged?()
                }
            }
            reconcile()
        }
    }

    /// Sets the device's own volume, the one the volume keys move. For the
    /// main output without a volume of its own that is Crosspoint's.
    public func setOutputVolume(_ volume: Double, uid: String) {
        queue.async { [self] in
            guard let id = AudioObjectID.device(forUID: uid) else { return }
            if let output = busOutput, uid == mainOutputUID, DeviceVolume.volume(of: id) == nil {
                DeviceVolume.setVolume(Float32(volume), of: output)
            } else {
                DeviceVolume.setVolume(Float32(volume), of: id)
            }
        }
    }

    public func setOutputMuted(_ muted: Bool, uid: String) {
        queue.async { [self] in
            guard let id = AudioObjectID.device(forUID: uid) else { return }
            if let output = busOutput, uid == mainOutputUID, !DeviceVolume.hasMute(id) {
                DeviceVolume.setMuted(muted, of: output)
            } else {
                DeviceVolume.setMuted(muted, of: id)
            }
        }
    }

    /// Re-reads devices and apps. Call after a permission was granted.
    public func refresh() {
        queue.async { [self] in refreshEnvironment() }
    }

    /// Lets the real device behind Crosspoint's output hold the system
    /// output for a moment; the next refresh gives it back. See
    /// `showRealOutput`. Call before asking headphones to come over.
    public func showRealOutputBriefly() {
        queue.async { [self] in
            guard !stopped, busOutput != nil, let main = mainOutputUID else { return }
            showRealOutput(main)
        }
    }

    /// macOS moves AirPods between the Mac and the iPhone by itself, and
    /// keeps track of where the Mac's system output is while doing so. On
    /// a virtual device (Crosspoint's) it takes the AirPods for gone for
    /// good: once they left, they stay hidden until picked in Control
    /// Center. Seen on a real device for a moment, it brings them back as
    /// soon as the Mac plays again, as it does without Crosspoint. Changing
    /// the default output refreshes, which hands it back to Crosspoint's.
    private func showRealOutput(_ uid: String) {
        guard DeviceCatalog.defaultDevice(kAudioHardwarePropertyDefaultOutputDevice) == CrosspointDriver.outputUID,
              AudioObjectID.device(forUID: uid) != nil
        else { return }
        DeviceCatalog.setDefault(kAudioHardwarePropertyDefaultOutputDevice, uid: uid)
    }

    /// Makes a connected device the output macOS plays on. With
    /// Crosspoint's output device in front of it, that is the device behind.
    public func setSystemOutput(uid: String) {
        queue.async { [self] in
            guard !stopped else { return }
            if busOutput != nil {
                setMainOutput(uid)
                syncVolume()
                updateLatency()
            } else {
                DeviceCatalog.setDefault(kAudioHardwarePropertyDefaultOutputDevice, uid: uid)
            }
            scheduleRefresh()
        }
    }

    /// Releases every tap so no app stays muted, and gives the system output
    /// back to the real device. Blocks until done.
    public func shutdown() {
        queue.sync {
            stopped = true
            restoreSystemOutput()
            if markedActive { UserDefaults.standard.set(false, forKey: Self.busActiveKey) }
            dropBusCaptures()
            busListeners.removeAll()
            bus = nil
            busOutput = nil
            meterTimer?.cancel()
            meterTimer = nil
            activityTimer?.cancel()
            activityTimer = nil
            stallTimer?.cancel()
            stallTimer = nil
            captures.removeAll()
            idleTaps.removeAll()
            wakeTimer?.cancel()
            wakeTimer = nil
            runningListeners.removeAll()
            sinks.removeAll()
            for id in locks.values { DeviceLock.release(id) }
            locks.removeAll()
            rateListeners.removeAll()
            volumeListeners.removeAll()
            processListeners.removeAll()
            systemListeners.removeAll()
        }
    }

    @MainActor public func level(of source: EndpointID) -> Float { levels.sources[source] ?? 0 }
    @MainActor public func level(ofDevice uid: String) -> Float { levels.devices[uid] ?? 0 }

    /// What the running engine is recording and playing right now, as
    /// plain text. Unlike `diagnosticReport` this is the live state of this
    /// instance, including the private taps no other process can see.
    public func liveReport() -> String {
        queue.sync {
            var lines = ["metering: \(metering ? "on" : "off")"]
            if busOutput != nil {
                lines.append("system output: Crosspoint, playing on \(mainOutputUID ?? "nothing")"
                    + (mainGain != 1 ? ", turned down by Crosspoint to \(Int((mainGain * 100).rounded())) %" : ""))
                lines.append("carrying \(slotCaptures.count) app(s) from the output device:")
                for (slot, capture) in slotCaptures.sorted(by: { $0.key < $1.key }) {
                    let pid = busSlots.first { $0.slot == slot && slot != 0 }.map { " (pid \($0.pid))" } ?? ""
                    let state = busSlots.contains { $0.slot == slot && $0.playing } ? "playing" : "quiet"
                    lines.append("  slot \(slot): \(capture.id.rawValue)\(pid), \(state), \(capture.routes.count) route(s)")
                    lines += capture.routeReport.map { "    " + $0 }
                }
            } else {
                lines.append(bus != nil ? "output device: installed, not offered yet"
                    : "output device: not installed, apps are not carried")
            }
            let taps = captures.values.filter { $0.tap != nil }
            lines.append("recording \(taps.count) app(s) through taps:")
            for capture in taps.sorted(by: { $0.id.rawValue < $1.id.rawValue }) {
                let purpose = capture.tap?.mute != .unmuted ? "managed (its own output is silenced)" : "meter only"
                lines.append("  \(capture.id.rawValue): \(purpose), \(capture.routes.count) route(s)")
                lines += capture.routeReport.map { "    " + $0 }
            }
            let inputs = captures.values.filter { $0.tap == nil }
            lines.append("recording \(inputs.count) microphone(s):")
            for capture in inputs.sorted(by: { $0.id.rawValue < $1.id.rawValue }) {
                lines.append("  \(capture.id.rawValue): \(capture.routes.count) route(s)")
                lines += capture.routeReport.map { "    " + $0 }
            }
            if !idleTaps.isEmpty { lines.append("not capturing \(idleTaps.count) app(s) right now:") }
            for (id, tap) in idleTaps.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                lines.append("  \(id.rawValue): not captured, " + (tap.mute == .muted ? "muted (no pins)" : "quiet"))
            }
            if busOutput != nil {
                lines.append("output latency: " + (sentLatency.map { "\($0) frames" } ?? "as the driver had it")
                    + (waitingLatency.map { ", \($0) frames once nothing plays" } ?? ""))
            }
            lines.append("microphone permission: \(MicrophonePermission.status)")
            let listening = slots.sorted { $0.value < $1.value }.map { "\($0.key.rawValue) on slot \($0.value)" }
            lines.append("apps recording Crosspoint Mic: " + (listening.isEmpty ? "none" : listening.joined(separator: ", ")))
            for source in plan.sources where source.kind == .input {
                lines.append("  input \(source.id.rawValue) from \(source.captureDeviceUID ?? "-"): "
                    + (captures[source.id] != nil ? "recorded" : source.managed ? "not recorded yet" : "not recorded") + ", "
                    + (source.routes.isEmpty ? "no routes"
                        : source.routes.map { $0.listener?.rawValue ?? $0.deviceUID }.joined(separator: ", ")))
            }
            lines.append("playing into \(sinks.count) output(s), holding \(locks.count) switched-off device(s)")
            lines.append("apps in the matrix: " + (currentApps.isEmpty ? "none"
                : currentApps.map { $0.name + ($0.isPlaying ? " (playing)" : "") }.joined(separator: ", ")))
            return lines.joined(separator: "\n")
        }
    }

    /// Plain-text listing of what Core Audio reports. For `--diagnose`.
    public static func diagnosticReport() -> String {
        let devices = DeviceCatalog.snapshot()
        var catalog = ProcessCatalog()
        _ = catalog.snapshot()
        var lines: [String] = []
        lines.append("Capture permission: \(AudioCapturePermission.status), microphone: \(MicrophonePermission.status)")
        lines.append("Default output: \(devices.defaultOutputUID ?? "-"), default input: \(devices.defaultInputUID ?? "-")")
        lines.append("Outputs:")
        for device in devices.outputs {
            let volume = device.volume.map { "volume \(Int(($0 * 100).rounded())) %\(device.isMuted ? ", muted" : "")" }
                ?? "no volume control"
            lines.append("  \(device.name) [\(device.kind.rawValue)] \(device.outputChannels) ch, \(Int(device.sampleRate)) Hz, \(volume)")
            if device.kind == .bluetooth, let battery = Headphones.reportedBatteriesBlocking(forDeviceUIDs: [device.uid])[device.uid] {
                let parts = [("left", battery.batteryLeft), ("right", battery.batteryRight),
                             ("case", battery.batteryCase), ("battery", battery.batterySingle)]
                    .compactMap { name, value in value.map { "\(name) \($0) %" } }
                lines.append("    battery: " + parts.joined(separator: ", "))
            }
        }
        lines.append("Inputs:")
        for device in devices.inputs {
            lines.append("  \(device.name) [\(device.kind.rawValue)] \(device.inputChannels) ch, \(Int(device.sampleRate)) Hz")
        }
        if let mic = devices.virtualMic, let microphone = AudioObjectID.device(forUID: mic.microphoneUID) {
            let recorders = catalog.recorders(of: microphone)
            lines.append("Virtual microphone: \(mic.name), \(mic.slots) separate mixes, "
                + (recorders.isEmpty ? "nobody is recording it" : "recorded by " + recorders.map(\.name).joined(separator: ", ")))
        } else {
            lines.append("Virtual microphone: \(devices.driverNeedsUpdate ? "an older driver is installed" : "driver not loaded")")
        }
        let output = AudioObjectID.device(forUID: CrosspointDriver.outputUID)
        lines.append("Crosspoint output: " + (output != nil ? "offered" + (devices.defaultOutputUID == CrosspointDriver.outputUID ? ", the system output" : "")
            : devices.returnID != nil ? "installed, offered while Crosspoint runs" : "not installed"))
        if let output {
            let slots = CrosspointDriver.appSlots(of: output)
            lines.append("  apps on it: " + (slots.isEmpty ? "none" : slots.map { "pid \($0.pid) slot \($0.slot)\($0.playing ? " playing" : "")" }.joined(separator: ", ")))
        }
        lines.append("Audio processes (\(ProcessCatalog.processObjects().count) known to the system):")
        for app in catalog.everything() {
            lines.append("  \(app.isPlaying ? "▶" : " ") \(app.name)  <\(app.id.rawValue)>  pids \(app.pids)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Environment

    private func scheduleRefresh() {
        // Device changes arrive in bursts; settle before rebuilding.
        guard !refreshScheduled else { return }
        refreshScheduled = true
        queue.asyncAfter(deadline: .now() + .milliseconds(60)) { [self] in
            refreshScheduled = false
            refreshEnvironment()
        }
    }

    private func refreshEnvironment() {
        guard !stopped else { return }
        lastActivity = ProcessCatalog.activitySignature()
        let devices = DeviceCatalog.snapshot()
        updateBus(devices)
        updateMainOutput(devices)
        // What macOS plays on: the system output, or with Crosspoint's in
        // front of it, the real device behind that.
        let systemOutput = busOutput != nil ? mainOutputUID : devices.defaultOutputUID
        defaultOutputUID = systemOutput
        currentApps = processes.snapshot()
        updateDirectApps()
        watchProcesses()
        watchVolumes(of: devices.outputIDs)
        watchRunning(devices.outputIDs)
        if busOutput != nil {
            syncVolume()
            updateLatency()
        }

        var environment = Environment()
        environment.outputs = devices.outputs
        if let output = busOutput, let index = environment.outputs.firstIndex(where: { $0.uid == systemOutput }),
           environment.outputs[index].volume == nil {
            // Turned down by Crosspoint: the panel shows and moves that volume.
            environment.outputs[index].volume = Double(DeviceVolume.volume(of: output) ?? 1)
            environment.outputs[index].isMuted = DeviceVolume.isMuted(output)
        }
        environment.inputs = devices.inputs
        environment.virtualMic = devices.virtualMic
        environment.driverNeedsUpdate = devices.driverNeedsUpdate
        environment.listeners = updateListeners(devices.virtualMic)
        environment.defaultOutputUID = systemOutput
        environment.defaultInputUID = devices.defaultInputUID
        environment.hasOutputDevice = busOutput != nil
        environment.apps = currentApps.map {
            AppDescriptor(id: $0.id, name: $0.name, isPlaying: $0.isPlaying, playsDirect: directApps.contains($0.id))
        }

        let apps = currentApps
        DispatchQueue.main.async { [self] in
            let changed = self.environment != environment || self.apps != apps
            self.environment = environment
            self.apps = apps
            if changed { onEnvironmentChanged?() }
        }
        // Devices may have come or gone under the current plan.
        reconcile()
    }

    /// Finds the apps recording the virtual mic, gives each a slot of its
    /// own, and tells the driver which process reads which slot.
    private func updateListeners(_ mic: VirtualMic?) -> [ListeningApp] {
        guard let mic,
              let microphone = AudioObjectID.device(forUID: mic.microphoneUID),
              let feed = AudioObjectID.device(forUID: mic.feedUID)
        else {
            slots.removeAll()
            sentSlotMap.removeAll()
            return []
        }
        let recorders = processes.recorders(of: microphone)
        let present = Set(recorders.map { EndpointID.listener($0.key) })
        slots = slots.filter { present.contains($0.key) }

        var listeners: [ListeningApp] = []
        var map: [pid_t: Int] = [:]
        for recorder in recorders {
            let id = EndpointID.listener(recorder.key)
            if slots[id] == nil {
                // An app keeps its slot for as long as it listens.
                guard let free = (0..<mic.slots).first(where: { !slots.values.contains($0) }) else {
                    log.notice("No free slot for \(recorder.name, privacy: .public)")
                    continue
                }
                slots[id] = free
            }
            guard let slot = slots[id] else { continue }
            for pid in recorder.pids { map[pid] = slot }
            listeners.append(ListeningApp(id: id, name: recorder.name, iconPath: recorder.iconPath))
        }
        if map != sentSlotMap,
           CrosspointDriver.setSlotMap(map.map { ($0.key, $0.value) }.sorted { $0.0 < $1.0 }, feed: feed) {
            sentSlotMap = map
        }
        return listeners
    }

    /// Follows volume and mute of every output, so a press on the volume
    /// keys or on the headphones shows up in the panel.
    private func watchVolumes(of devices: [AudioObjectID]) {
        let current = Set(devices)
        volumeListeners = volumeListeners.filter { current.contains($0.key) }
        for device in devices where volumeListeners[device] == nil {
            volumeListeners[device] = DeviceVolume.watched.compactMap { selector, element in
                PropertyListener(object: device, selector: selector, scope: kAudioObjectPropertyScopeOutput,
                                 element: element, queue: queue) { [weak self] in self?.scheduleRefresh() }
            }
        }
    }

    /// Follows every audio process so a row lights up the moment it plays.
    private func watchProcesses() {
        let objects = Set(ProcessCatalog.processObjects())
        processListeners = processListeners.filter { objects.contains($0.key) }
        // Output for the rows, input to know who is listening on a virtual mic.
        for object in objects where processListeners[object] == nil {
            processListeners[object] = [kAudioProcessPropertyIsRunningOutput, kAudioProcessPropertyIsRunningInput,
                                        kAudioProcessPropertyDevices].compactMap { selector in
                PropertyListener(object: object, selector: selector, queue: queue) { [weak self] in
                    self?.scheduleRefresh()
                }
            }
        }
    }

    // MARK: Reconciliation

    private func reconcile() {
        guard started, !stopped else { return }
        let appsByID = Dictionary(currentApps.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let canCapture = AudioCapturePermission.status != .denied
            && AudioCapturePermission.status != .notDetermined

        // Drop anything whose device was replaced or changed its sample rate.
        for (key, sink) in sinks where !sink.isCurrent { removeSink(key) }
        for (id, capture) in captures where capture.lostClock { captures[id] = nil }
        for (id, tap) in idleTaps where tap.lostClock { idleTaps[id] = nil }
        for (id, capture) in captures where !capture.isCurrent {
            if capture.tap != nil {
                capture.refreshFormat()
            } else {
                captures[id] = nil
            }
        }
        for (slot, capture) in slotCaptures where !capture.isCurrent { slotCaptures[slot] = nil }

        // The priority list picks the real output behind Crosspoint's own.
        if busOutput != nil, let uid = plan.desiredDefaultOutputUID, uid != mainOutputUID,
           AudioObjectID.device(forUID: uid) != nil {
            setMainOutput(uid)
            syncVolume()
            updateLatency()
            scheduleRefresh()   // the panel shows the new one
        }

        if let output = busOutput { busSlots = CrosspointDriver.appSlots(of: output) }

        var wanted: [EndpointID: SourcePlan] = [:]
        var microphoneWanted = false
        // Managed apps with a tap but no capture running on it.
        var idle: [EndpointID: (app: AudioApp, source: SourcePlan)] = [:]
        let now = DispatchTime.now()
        var graceEnds: DispatchTime?
        for source in plan.sources {
            switch source.kind {
            case .app:
                // Apps play into Crosspoint's output device and are carried
                // below. Only one that plays straight to a device of its own
                // choice needs a tap.
                guard busOutput != nil, directApps.contains(source.id), canCapture,
                      let app = appsByID[source.id], !app.objectIDs.isEmpty else { continue }
                if app.isPlaying { lastPlaying[source.id] = now }
                let metered = metering && app.isPlaying
                if !source.managed {
                    if metered { wanted[source.id] = source }
                } else if source.routes.isEmpty, !metered {
                    // No pins: the tap alone silences it, nothing to carry.
                    idle[source.id] = (app, source)
                } else if app.isPlaying {
                    wanted[source.id] = source
                } else if captures[source.id] != nil, let last = lastPlaying[source.id], now < last + idleGrace {
                    // Went quiet a moment ago: keep capturing for a while.
                    graceEnds = min(graceEnds ?? .distantFuture, last + idleGrace)
                    wanted[source.id] = source
                } else {
                    idle[source.id] = (app, source)
                }
            case .input:
                guard source.managed else { continue }
                if MicrophonePermission.status == .authorized {
                    wanted[source.id] = source
                } else {
                    microphoneWanted = true
                }
            }
        }
        if microphoneWanted { waitForMicrophonePermission() }
        lastPlaying = lastPlaying.filter { appsByID[$0.key] != nil }

        for (id, capture) in captures where wanted[id] == nil {
            // Keep the tap of a managed app, so it can come back quickly.
            if idle[id] != nil, let tap = capture.tap { idleTaps[id] = tap }
            captures[id] = nil
        }
        updateIdleTaps(idle, keeping: Set(wanted.keys))

        for (id, source) in wanted {
            guard let capture = ensureCapture(for: source, app: appsByID[id]) else { continue }
            connect(capture, to: source.routes, channelMode: source.channelMode)
        }

        if let busGrace = reconcileBus(now: now) { graceEnds = min(graceEnds ?? .distantFuture, busGrace) }
        if let graceEnds, !graceCheckScheduled {
            graceCheckScheduled = true
            queue.asyncAfter(deadline: graceEnds + .milliseconds(50)) { [self] in
                graceCheckScheduled = false
                reconcile()
            }
        }

        // Stop devices nothing plays into any more.
        var used = Set(captures.values.flatMap { $0.routes.keys })
        used.formUnion(slotCaptures.values.flatMap { $0.routes.keys })
        for key in sinks.keys where !used.contains(key) { removeSink(key) }

        watchSampleRates()

        // With Crosspoint's output as the system output, the list picks
        // the device behind it instead (above).
        if busOutput == nil, let uid = plan.desiredDefaultOutputUID {
            DeviceCatalog.setDefault(kAudioHardwarePropertyDefaultOutputDevice, uid: uid)
        }
        if let uid = plan.desiredDefaultInputUID {
            DeviceCatalog.setDefault(kAudioHardwarePropertyDefaultInputDevice, uid: uid)
        }
        updateLocks()
    }

    /// A microphone has somewhere to go, but macOS did not say it may be
    /// recorded. It can say "not yet" for a while, as right after an update
    /// replaced the app, and nothing else would look again: Crosspoint Mic
    /// would stay silent until the next launch. So this looks again every
    /// few seconds, and asks once when macOS never asked. A refusal is left
    /// alone; the panel offers to change it.
    private func waitForMicrophonePermission() {
        let status = MicrophonePermission.status
        guard status != .denied, !microphoneCheckScheduled else { return }
        if !microphoneWaitLogged {
            microphoneWaitLogged = true
            log.notice("A microphone is routed but not allowed yet (\(String(describing: status), privacy: .public)); looking again")
        }
        if status == .notDetermined, !microphoneRequested {
            microphoneRequested = true
            MicrophonePermission.request { [weak self] _ in
                guard let self else { return }
                queue.async { self.reconcile() }
            }
        }
        microphoneCheckScheduled = true
        queue.asyncAfter(deadline: .now() + 3) { [self] in
            microphoneCheckScheduled = false
            if MicrophonePermission.status == .authorized {
                reconcile()
            } else {
                waitForMicrophonePermission()
            }
        }
    }

    /// Rebuilds a device's IOProc that stopped being called while it should
    /// run. Core Audio pauses everything on a device to reconfigure it, as it
    /// does when an app turns on voice processing or a microphone mode, and
    /// a restart that fails then ("StartAndWaitForState returned error 35"
    /// in the log) is not reported anywhere: the sound just stops. For the
    /// microphone or the feed device that means silence for every app
    /// listening to Crosspoint Mic, for as long as Crosspoint runs.
    private func checkForStalls() {
        guard started, !stopped else { return }
        var seen: [ObjectIdentifier: UInt64] = [:]
        func stalled(_ unit: IOUnit) -> Bool {
            let id = ObjectIdentifier(unit)
            let cycles = cp_io_cycles(unit.io)
            defer { seen[id] = cycles }
            // One that never ran is not stalled: it is still starting, or its
            // device cannot run, which the rest of the engine deals with.
            guard cycles > 0, let before = ioCycles[id] else { return false }
            return cycles == before
        }
        var rebuilt = false
        for (key, sink) in sinks where stalled(sink.unit) {
            log.error("Output \(key, privacy: .public) stopped running; starting it again")
            removeSink(key)
            rebuilt = true
        }
        for (id, capture) in captures where stalled(capture.unit) {
            log.error("Capture of \(id.rawValue, privacy: .public) stopped running; starting it again")
            captures[id] = nil
            rebuilt = true
        }
        if let shared = returnCapture, stalled(shared.unit) {
            log.error("The output device's recording stopped running; starting it again")
            dropBusCaptures()
            rebuilt = true
        }
        ioCycles = seen
        if rebuilt { reconcile() }
    }

    /// Sends a capture where its routes say, and nowhere else.
    private func connect(_ capture: CaptureUnit, to routes: [RoutePlan], channelMode: ChannelMode) {
        capture.setChannelMode(channelMode)
        // A route to a listening app is told apart by the app, since all of
        // them share the feed device.
        var targets: [String: RoutePlan] = [:]
        for route in routes { targets[route.listener?.rawValue ?? route.deviceUID] = route }
        for key in capture.routes.keys where targets[key] == nil { capture.disconnect(key) }
        for (key, route) in targets {
            if let sink = ensureSink(key: key, route: route) {
                capture.connect(to: sink, gain: route.gain * (key == mainOutputUID && busOutput != nil ? mainGain : 1))
            } else {
                capture.disconnect(key)
            }
        }
    }

    /// Holds the switched-off devices so nothing else can open them, and
    /// lets go of the ones that were switched back on.
    private func updateLocks() {
        let wanted = Set(plan.lockedDeviceUIDs)
        for (uid, id) in locks where !wanted.contains(uid) {
            DeviceLock.release(id)
            locks[uid] = nil
        }
        // Never lock what macOS is still using as its default: that would cut
        // all sound. The default is moved first; the lock follows on the
        // refresh that move causes.
        let defaults: Set<AudioObjectID> = [
            AudioObjectID.system.read(kAudioHardwarePropertyDefaultOutputDevice, default: AudioObjectID.unknown),
            AudioObjectID.system.read(kAudioHardwarePropertyDefaultInputDevice, default: AudioObjectID.unknown),
        ]
        for uid in wanted {
            guard let id = AudioObjectID.device(forUID: uid) else {
                locks[uid] = nil   // unplugged; taken again when it returns
                continue
            }
            if defaults.contains(id) { continue }
            if DeviceLock.take(id) {
                locks[uid] = id
            } else {
                log.notice("Could not lock \(uid, privacy: .public): another app holds it")
            }
        }
    }

    /// Keeps a tap, and nothing running on it, for every managed app that
    /// is not captured, and lets go of the rest. The tap of an app that is
    /// about to be captured again (`keeping`) is left for the capture to take.
    private func updateIdleTaps(_ idle: [EndpointID: (app: AudioApp, source: SourcePlan)],
                                keeping: Set<EndpointID>) {
        for id in idleTaps.keys where idle[id] == nil && !keeping.contains(id) { idleTaps[id] = nil }
        for (id, entry) in idle where captures[id] == nil {
            let mute = Self.mute(for: entry.source)
            if let tap = idleTaps[id], tap.update(processes: entry.app.objectIDs, mute: mute) { continue }
            idleTaps[id] = makeTap(name: entry.app.name, processes: entry.app.objectIDs, mute: mute)
        }
        updateWakeTimer()
    }

    /// An app without pins is always silent. Any other managed app is
    /// silenced while its capture runs and plays on its own while it does not.
    private static func mute(for source: SourcePlan) -> CATapMuteBehavior {
        guard source.managed else { return .unmuted }
        return source.routes.isEmpty ? .muted : .mutedWhenTapped
    }

    private func makeTap(name: String, processes: [AudioObjectID], mute: CATapMuteBehavior) -> ProcessTap? {
        let clock = tapsNeedClock ? defaultOutputUID : nil
        if tapsNeedClock, clock == nil { return nil }
        return ProcessTap(name: name, processes: processes, mute: mute, clockUID: clock)
    }

    /// The process objects of quiet apps whose sound should be carried the
    /// moment they play.
    private var waitingProcesses: [AudioObjectID] {
        idleTaps.values.filter { $0.mute == .mutedWhenTapped }.flatMap(\.processes)
    }

    /// Looks at the quiet apps ten times a second while there are any. Far
    /// cheaper than a running capture: a few property reads, no audio.
    private func updateWakeTimer() {
        if waitingProcesses.isEmpty {
            wakeTimer?.cancel()
            wakeTimer = nil
            return
        }
        guard wakeTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100), leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in self?.wakeIfPlaying() }
        timer.resume()
        wakeTimer = timer
    }

    private func wakeIfPlaying() {
        guard !stopped else { return }
        let playing = waitingProcesses.contains {
            $0.read(kAudioProcessPropertyIsRunningOutput, default: UInt32(0)) != 0
        }
        if playing { refreshEnvironment() }
    }

    /// An output that starts running is the earliest sign that a quiet app
    /// plays. Unlike the processes' own, this notification does arrive.
    private func watchRunning(_ devices: [AudioObjectID]) {
        let current = Set(devices)
        runningListeners = runningListeners.filter { current.contains($0.key) }
        for device in devices where runningListeners[device] == nil {
            runningListeners[device] = PropertyListener(
                object: device, selector: kAudioDevicePropertyDeviceIsRunningSomewhere, queue: queue
            ) { [weak self] in self?.wakeIfPlaying() }
        }
    }

    private func ensureCapture(for source: SourcePlan, app: AudioApp?) -> CaptureUnit? {
        if let existing = captures[source.id] {
            switch source.kind {
            case .app:
                guard let app, let tap = existing.tap else { return existing }
                if tap.update(processes: app.objectIDs, mute: Self.mute(for: source)) { return existing }
                captures[source.id] = nil   // could not be updated in place: rebuild below
            case .input:
                if existing.inputUID == source.captureDeviceUID { return existing }
                captures[source.id] = nil
            }
        }
        switch source.kind {
        case .app:
            guard let app else { return nil }
            var capture = makeTapCapture(source, app)
            if capture == nil, !tapsNeedClock {
                log.notice("Tap without a clock device failed, retrying with one")
                tapsNeedClock = true
                capture = makeTapCapture(source, app)
            }
            guard let capture else { return nil }
            captures[source.id] = capture
            watch(capture)
            return capture
        case .input:
            guard let uid = source.captureDeviceUID,
                  let capture = CaptureUnit(id: source.id, inputUID: uid), capture.start()
            else { return nil }
            captures[source.id] = capture
            return capture
        }
    }

    private func makeTapCapture(_ source: SourcePlan, _ app: AudioApp) -> CaptureUnit? {
        // The tap a quiet app kept: quicker than a new one.
        let mute = Self.mute(for: source)
        var tap = idleTaps.removeValue(forKey: source.id)
        if let idle = tap, !idle.update(processes: app.objectIDs, mute: mute) { tap = nil }
        guard let tap = tap ?? makeTap(name: app.name, processes: app.objectIDs, mute: mute),
              let capture = CaptureUnit(id: source.id, tap: tap),
              capture.start()
        else { return nil }
        return capture
    }

    /// A tap that was created fine but never delivers a single cycle would
    /// leave its app muted and silent. Catch that and rebuild with a clock.
    private func watch(_ capture: CaptureUnit) {
        guard !tapsNeedClock else { return }
        queue.asyncAfter(deadline: .now() + 1) { [self, weak capture] in
            guard let capture, captures[capture.id] === capture, capture.cycles == 0, !tapsNeedClock else { return }
            log.notice("Tap delivered no audio cycles, switching to clocked taps")
            tapsNeedClock = true
            for (id, unit) in captures where unit.tap != nil { captures[id] = nil }
            idleTaps.removeAll()
            reconcile()
        }
    }

    private func ensureSink(key: String, route: RoutePlan) -> SinkUnit? {
        var slot: Int?
        if let listener = route.listener {
            guard let assigned = slots[listener] else { return nil }
            slot = assigned
        }
        if let sink = sinks[key] { return sink }
        guard let sink = SinkUnit(key: key, uid: route.deviceUID, slot: slot), sink.start() else { return nil }
        sinks[key] = sink
        return sink
    }

    private func removeSink(_ key: String) {
        for capture in captures.values { capture.disconnect(key) }
        for capture in slotCaptures.values { capture.disconnect(key) }
        sinks[key] = nil
    }

    /// A device that switches sample rate (AirPods going into call mode)
    /// needs its routes rebuilt, or everything on it changes pitch. One
    /// whose buffer size another app raised needs them rebuilt with a
    /// larger cushion, or they run dry.
    private func watchSampleRates() {
        var devices = Set(sinks.values.map(\.unit.deviceID))
        devices.formUnion(captures.values.map(\.unit.deviceID))
        devices.formUnion(slotCaptures.values.map(\.unit.deviceID))
        rateListeners = rateListeners.filter { devices.contains($0.key) }
        for device in devices where rateListeners[device] == nil {
            rateListeners[device] = [kAudioDevicePropertyNominalSampleRate,
                                     kAudioDevicePropertyBufferFrameSize].compactMap { selector in
                PropertyListener(object: device, selector: selector, queue: queue) { [weak self] in
                    self?.reconcile()
                }
            }
        }
    }

    // MARK: Output device

    /// Registers on the driver's Return while there is one, which makes the
    /// driver offer its output device, and follows that device.
    private func updateBus(_ devices: DeviceSnapshot) {
        if let returnID = devices.returnID {
            if bus?.returnID != returnID {
                dropBusCaptures()
                bus = nil
                bus = OutputBus(returnID: returnID)
            }
        } else if bus != nil {
            dropBusCaptures()
            bus = nil
        }
        let output = bus?.outputID
        guard output != busOutput else { return }
        busOutput = output
        dropBusCaptures()
        busSlots = []
        mirrored = nil
        mainGain = 1
        sentLatency = nil
        sentLatencyOutputUID = nil
        waitingLatency = nil
        busListeners = []
        guard let output else { return }
        // A process that starts playing is announced at once: it gets its
        // route before it has played much more than its first buffer.
        for selector in [CrosspointDriver.appSlotsSelector, kAudioDevicePropertyDeviceIsRunningSomewhere] {
            if let listener = PropertyListener(object: output, selector: selector, queue: queue,
                                               handler: { [weak self] in self?.refreshEnvironment() }) {
                busListeners.append(listener)
            }
        }
        for (selector, element) in DeviceVolume.watched {
            if let listener = PropertyListener(object: output, selector: selector, scope: kAudioObjectPropertyScopeOutput,
                                               element: element, queue: queue, handler: { [weak self] in
                                                   self?.busVolumeChanged()
                                               }) {
                busListeners.append(listener)
            }
        }
    }

    /// Keeps Crosspoint's output device the system output and decides which
    /// real device it plays on. A real device that becomes the system output
    /// (headphones connecting, a pick in Control Center or System Settings)
    /// takes over as that device, as it would have taken over from macOS.
    private func updateMainOutput(_ devices: DeviceSnapshot) {
        guard busOutput != nil else { return }
        let outputs = devices.outputs.map(\.uid)
        if let current = devices.defaultOutputUID, current != CrosspointDriver.outputUID, outputs.contains(current) {
            // After a crash, macOS fell back to a device of its choosing: the
            // one played on before stays, if it is still there.
            if !(recovering && mainOutputUID.map(outputs.contains) == true) {
                setMainOutput(current)
            }
        }
        recovering = false
        if !markedActive {
            markedActive = true
            UserDefaults.standard.set(true, forKey: Self.busActiveKey)
        }
        if mainOutputUID.map({ !outputs.contains($0) }) ?? true {
            // Gone: the one used before it, else the Mac's own speakers.
            let lost = mainOutputUID != nil
            let fallback = mainOutputHistory.first(where: outputs.contains)
                ?? devices.outputs.first(where: { $0.kind == .builtIn })?.uid ?? outputs.first
            if let fallback {
                setMainOutput(fallback)
                // Where macOS itself would have gone; AirPods that left
                // for the iPhone come back from there.
                if lost { showRealOutput(fallback) }
            }
        }
        guard let main = mainOutputUID else { return }
        if devices.defaultOutputUID != CrosspointDriver.outputUID {
            DeviceCatalog.setDefault(kAudioHardwarePropertyDefaultOutputDevice, uid: CrosspointDriver.outputUID)
        }
        // Alert sounds go through Crosspoint too if they went to that device.
        if DeviceCatalog.defaultDevice(kAudioHardwarePropertyDefaultSystemOutputDevice) == main {
            DeviceCatalog.setDefault(kAudioHardwarePropertyDefaultSystemOutputDevice, uid: CrosspointDriver.outputUID)
        }
    }

    private func setMainOutput(_ uid: String) {
        guard uid != CrosspointDriver.outputUID else { return }
        if mainOutputUID != uid {
            mainOutputUID = uid
            mirrored = nil
        }
        guard mainOutputHistory.first != uid else { return }
        mainOutputHistory = [uid] + mainOutputHistory.filter { $0 != uid }.prefix(9)
        UserDefaults.standard.set(mainOutputHistory, forKey: Self.mainOutputKey)
    }

    /// Hands the system output back to the real device, so macOS plays on
    /// without Crosspoint.
    private func restoreSystemOutput() {
        guard busOutput != nil, let main = mainOutputUID, AudioObjectID.device(forUID: main) != nil else { return }
        for selector in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultSystemOutputDevice]
        where DeviceCatalog.defaultDevice(selector) == CrosspointDriver.outputUID {
            DeviceCatalog.setDefault(selector, uid: main)
        }
    }

    private func busVolumeChanged() {
        guard !stopped else { return }
        let gain = mainGain
        syncVolume()
        if mainGain != gain { reconcile() }
        scheduleRefresh()
    }

    /// The volume keys move the volume of Crosspoint's output device; the
    /// real device behind it has to follow, and the other way round for its
    /// own buttons and the panel. Whichever of the two changed since they
    /// were last in step wins. A real device without a volume of its own is
    /// turned down by Crosspoint instead.
    private func syncVolume() {
        guard let output = busOutput, let uid = mainOutputUID, let main = AudioObjectID.device(forUID: uid) else { return }
        let busVolume = DeviceVolume.volume(of: output) ?? 1
        let busMuted = DeviceVolume.isMuted(output)
        guard let mainVolume = DeviceVolume.volume(of: main) else {
            mirrored = (uid, busVolume, busMuted)
            // The same curve the driver shows in decibels.
            mainGain = busMuted ? 0 : busVolume * busVolume
            return
        }
        let canMute = DeviceVolume.hasMute(main)
        let mainMuted = canMute ? DeviceVolume.isMuted(main) : busMuted
        if let last = mirrored, last.uid == uid, abs(busVolume - last.volume) > 0.001 || busMuted != last.muted {
            if abs(busVolume - mainVolume) > 0.001 { DeviceVolume.setVolume(busVolume, of: main) }
            if canMute, busMuted != mainMuted { DeviceVolume.setMuted(busMuted, of: main) }
            mirrored = (uid, busVolume, busMuted)
        } else {
            if abs(busVolume - mainVolume) > 0.001 { DeviceVolume.setVolume(mainVolume, of: output) }
            if mainMuted != busMuted { DeviceVolume.setMuted(mainMuted, of: output) }
            mirrored = (uid, mainVolume, mainMuted)
        }
        mainGain = !canMute && busMuted ? 0 : 1
    }

    /// Tells the apps how late their sound reaches the real output: its own
    /// latency plus what Crosspoint adds on the way (a buffer of the Return
    /// and the cushion of a route).
    private func updateLatency() {
        guard let output = busOutput, let bus, let uid = mainOutputUID,
              let main = AudioObjectID.device(forUID: uid) else { return }
        let scope = kAudioObjectPropertyScopeOutput
        let rate = main.read(kAudioDevicePropertyNominalSampleRate, default: Float64(48_000))
        let buffer = Double(main.read(kAudioDevicePropertyBufferFrameSize, default: UInt32(512)))
        var frames = Double(main.read(kAudioDevicePropertyLatency, scope: scope, default: UInt32(0)))
            + Double(main.read(kAudioDevicePropertySafetyOffset, scope: scope, default: UInt32(0)))
            + 2 * buffer
        if let stream = main.readArray(kAudioDevicePropertyStreams, scope: scope, of: AudioObjectID.self).first {
            frames += Double(stream.read(kAudioStreamPropertyLatency, default: UInt32(0)))
        }
        let busRate = output.read(kAudioDevicePropertyNominalSampleRate, default: Float64(48_000))
        if rate > 0 { frames *= busRate / rate }
        frames += 2 * Double(bus.returnID.read(kAudioDevicePropertyBufferFrameSize, default: UInt32(512))) + busRate * 0.005
        let latency = Int(frames.rounded())
        // The driver takes a new latency as a configuration change, for which
        // Core Audio stops and restarts every app playing on the device, and
        // not every app comes back from that (TeamSpeak loses its sound now
        // and then). Headphones change their buffer size when a call starts,
        // so a change on the same device waits until nothing plays: the
        // output stopping refreshes, which comes back here. Sound moved to
        // another device takes its latency on at once, or a video stays out
        // of step for as long as it plays.
        let reported = sentLatency
            ?? Int(output.read(kAudioDevicePropertyLatency, scope: kAudioObjectPropertyScopeOutput, default: UInt32(0)))
        let playing = output.read(kAudioDevicePropertyDeviceIsRunningSomewhere, default: UInt32(0)) != 0
        switch OutputLatency.decide(latency: latency, reported: reported, reportedFor: sentLatencyOutputUID,
                                    output: uid, playing: playing, sampleRate: busRate) {
        case .keep:
            waitingLatency = nil
            sentLatencyOutputUID = uid
        case .waitUntilQuiet:
            waitingLatency = latency
        case .apply:
            waitingLatency = nil
            if CrosspointDriver.setLatency(latency, of: output) {
                sentLatency = latency
                sentLatencyOutputUID = uid
            }
        }
    }

    /// Notes which apps play straight to a device instead of into
    /// Crosspoint's output. One stays on the list while it is quiet, until
    /// it is heard on the output device instead.
    private func updateDirectApps() {
        guard let output = busOutput else {
            directApps.removeAll()
            return
        }
        busSlots = CrosspointDriver.appSlots(of: output)
        let players = Set(busSlots.filter(\.playing).map(\.pid))
        let present = Set(currentApps.map(\.id))
        directApps = directApps.filter(present.contains)
        for app in currentApps {
            if playsIntoBus(app, players: players) {
                directApps.remove(app.id)
            } else if app.isPlaying {
                directApps.insert(app.id)
            }
        }
    }

    /// Whether an app plays into Crosspoint's output device rather than
    /// straight to a device.
    private func playsIntoBus(_ app: AudioApp, players: Set<pid_t>) -> Bool {
        if app.pids.contains(where: players.contains) { return true }
        guard let output = busOutput else { return false }
        return app.objectIDs.contains {
            $0.readArray(kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput, of: AudioObjectID.self)
                .contains(output)
        }
    }

    /// One capture for every slot of the Return that carries sound. Each
    /// goes where its app's row says; an app without settings of its own, or
    /// one that is not even listed yet, plays on the main output, as it would
    /// without Crosspoint. Returns when a quiet slot's grace runs out.
    private func reconcileBus(now: DispatchTime) -> DispatchTime? {
        guard let bus, let output = busOutput else {
            dropBusCaptures()
            return nil
        }
        let running = output.read(kAudioDevicePropertyDeviceIsRunningSomewhere, default: UInt32(0)) != 0
        var live = Set(busSlots.filter(\.playing).map(\.slot))
        // Whoever the driver could not tell apart.
        if running { live.insert(0) }
        for slot in live { slotLastPlaying[slot] = now }
        var wanted = live
        var graceEnds: DispatchTime?
        for slot in slotCaptures.keys where !live.contains(slot) {
            // Went quiet a moment ago: keep it ready for a while.
            if let last = slotLastPlaying[slot], now < last + idleGrace {
                wanted.insert(slot)
                graceEnds = min(graceEnds ?? .distantFuture, last + idleGrace)
            }
        }
        for slot in slotCaptures.keys where !wanted.contains(slot) { slotCaptures[slot] = nil }
        slotLastPlaying = slotLastPlaying.filter { wanted.contains($0.key) }
        if let shared = returnCapture, !shared.isCurrent { dropBusCaptures() }
        if wanted.isEmpty {
            // Nothing plays into the output device: the Return stops, and
            // Core Audio can idle.
            returnCapture = nil
        } else if returnCapture == nil {
            let shared = ReturnCapture(returnID: bus.returnID, slots: bus.slotCount)
            returnCapture = shared?.start() == true ? shared : nil
        }

        let sources = Dictionary(plan.sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for slot in wanted.sorted() where slot < bus.slotCount {
            let pid = slot == 0 ? nil : busSlots.first(where: { $0.slot == slot })?.pid
            let id = pid.flatMap { processes.appID(forPID: $0) } ?? Self.sharedSlotID
            let source = sources[id]
            let routes: [RoutePlan] = if let source, source.managed {
                source.routes
            } else {
                mainOutputUID.map { [RoutePlan(deviceUID: $0, gain: 1)] } ?? []
            }
            if let capture = slotCaptures[slot], capture.id != id {
                slotCaptures[slot] = nil    // the slot went to another app
            }
            if slotCaptures[slot] == nil {
                // The slot has been recorded all along. Connecting starts its
                // outputs, which can take a moment; each route then starts
                // with the sound they missed.
                guard let shared = returnCapture, let capture = CaptureUnit(id: id, shared: shared, slot: slot) else { continue }
                connect(capture, to: routes, channelMode: source?.channelMode ?? .stereo)
                slotCaptures[slot] = capture
            }
            guard let capture = slotCaptures[slot] else { continue }
            let heard = capture.heard
            if slotHeard[slot] != heard || slotLastHeard[slot] == nil {
                // Also a capture that just started: its app began to play.
                slotHeard[slot] = heard
                slotLastHeard[slot] = now
            }
            if let last = slotLastHeard[slot], now < last + audibleHold {
                connect(capture, to: routes, channelMode: source?.channelMode ?? .stereo)
                graceEnds = min(graceEnds ?? .distantFuture, last + audibleHold)
            } else if !capture.routes.isEmpty {
                // Only silence for a while: its outputs stop below, unless
                // something else plays on them.
                capture.disconnectAll()
            }
        }
        slotHeard = slotHeard.filter { slotCaptures[$0.key] != nil }
        slotLastHeard = slotLastHeard.filter { slotCaptures[$0.key] != nil }
        if slotCaptures.values.contains(where: \.routes.isEmpty) { watchForSound() }
        return graceEnds
    }

    private func dropBusCaptures() {
        slotCaptures.removeAll()
        returnCapture = nil
    }

    /// Looks often at the slots whose outputs were stopped for silence, so
    /// they start again as soon as there is sound. Nothing of the sound is
    /// lost meanwhile: the new routes start with what the slot played
    /// before they were made.
    private func watchForSound() {
        guard !soundWatchScheduled else { return }
        soundWatchScheduled = true
        queue.asyncAfter(deadline: .now() + .milliseconds(20)) { [self] in
            soundWatchScheduled = false
            guard !stopped else { return }
            let silenced = slotCaptures.filter { $0.value.routes.isEmpty }
            guard !silenced.isEmpty else { return }
            if silenced.contains(where: { $0.value.heard != slotHeard[$0.key] }) {
                reconcile()
            } else {
                watchForSound()
            }
        }
    }

    // MARK: Meters

    private func publishLevels() {
        var levels = Levels()
        for (id, capture) in captures { levels.sources[id] = capture.peak }
        for capture in slotCaptures.values {
            levels.sources[capture.id] = max(levels.sources[capture.id] ?? 0, capture.peak)
        }
        for (key, sink) in sinks { levels.devices[key] = cp_sink_take_peak(sink.sink) }
        DispatchQueue.main.async { [self] in
            self.levels = levels
            onLevelsChanged?()
        }
    }
}
