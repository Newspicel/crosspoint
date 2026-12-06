import Foundation

public struct RoutePlan: Equatable, Sendable {
    public var deviceUID: String
    /// Set when the route goes to an app listening on the virtual mic:
    /// `deviceUID` is then the feed device and this says whose mix it is.
    public var listener: EndpointID?
    /// Source volume x crosspoint gain x destination volume.
    public var gain: Float

    public init(deviceUID: String, listener: EndpointID? = nil, gain: Float) {
        self.deviceUID = deviceUID
        self.listener = listener
        self.gain = gain
    }
}

public struct SourcePlan: Equatable, Sendable {
    public var id: EndpointID
    public var kind: SourceKind
    /// Device to record from. Only set for inputs.
    public var captureDeviceUID: String?
    /// `false` means the source is left alone: an app keeps playing straight
    /// to the system default, an input is not opened.
    public var managed: Bool
    public var channelMode: ChannelMode
    public var routes: [RoutePlan]
}

/// The concrete work for the audio backend, derived from what the user
/// configured and what hardware is present right now.
public struct RoutingPlan: Equatable, Sendable {
    public var primaryOutputUID: String?
    public var primaryInputUID: String?
    public var sources: [SourcePlan] = []
    /// Set when the system default should be moved to this device.
    public var desiredDefaultOutputUID: String?
    public var desiredDefaultInputUID: String?
    /// Devices to hold exclusively so that no other app can open them.
    public var lockedDeviceUIDs: [String] = []

    public init() {}
}

public enum Resolver {
    /// First entry of `priority` that is in `available`, then `fallback`,
    /// then whatever is there.
    static func pick(priority: [String], available: [String], fallback: String?) -> String? {
        if let match = priority.first(where: available.contains) { return match }
        if let fallback, available.contains(fallback) { return fallback }
        return available.first
    }

    /// Where "Primary" plays. Unless the user asked to keep the system on
    /// the priority list, this is simply the macOS default output, so the
    /// volume keys and headphone controls always act on the device that is
    /// actually playing. The list decides when it is enforced, or when the
    /// default is not usable.
    public static func primaryOutput(state: RoutingState, environment: Environment) -> String? {
        let available = environment.outputs
            .filter { !$0.isCrosspointBus && state.isEnabled($0.uid, input: false) }.map(\.uid)
        if !state.enforceDefaultOutput, let system = environment.defaultOutputUID, available.contains(system) {
            return system
        }
        // An output picked by hand in the panel goes ahead of the list.
        if state.enforceDefaultOutput, let chosen = state.chosenOutputUID, available.contains(chosen) {
            return chosen
        }
        return pick(priority: state.outputPriority, available: available, fallback: environment.defaultOutputUID)
    }

    /// The best real microphone. Crosspoint's own virtual mics never count,
    /// otherwise "Primary Mic" could end up recording our own mix.
    public static func primaryInput(state: RoutingState, environment: Environment) -> String? {
        let available = environment.inputs
            .filter { !$0.isCrosspointBus && state.isEnabled($0.uid, input: true) }.map(\.uid)
        if !state.enforceDefaultInput, let system = environment.defaultInputUID, available.contains(system) {
            return system
        }
        return pick(priority: state.inputPriority, available: available, fallback: environment.defaultInputUID)
    }

    /// Which switched-off devices can be locked for everyone. A device is
    /// locked as a whole, so one that both plays and records (an audio
    /// interface) is only locked once both of its sides are switched off.
    /// Headphones show up as two devices, which is why their microphone can
    /// be locked while their speakers keep working.
    static func lockedDevices(state: RoutingState, environment: Environment) -> [String] {
        guard state.blockDisabledDevices else { return [] }
        let outputs = Set(environment.outputs.filter { !$0.isCrosspointBus }.map(\.uid))
        let inputs = Set(environment.inputs.filter { !$0.isCrosspointBus }.map(\.uid))
        return outputs.union(inputs).filter { uid in
            (!outputs.contains(uid) || !state.isEnabled(uid, input: false))
                && (!inputs.contains(uid) || !state.isEnabled(uid, input: true))
        }.sorted()
    }

    public static func resolve(state: RoutingState, environment: Environment) -> RoutingPlan {
        let locked = lockedDevices(state: state, environment: environment)

        // Turned-off devices do not exist as far as routing is concerned.
        var environment = environment
        environment.outputs.removeAll { !state.isEnabled($0.uid, input: false) }
        environment.inputs.removeAll { !state.isEnabled($0.uid, input: true) }
        let systemOutput = environment.defaultOutputUID
        let systemInput = environment.defaultInputUID

        var plan = RoutingPlan()
        plan.lockedDeviceUIDs = locked
        plan.primaryOutputUID = primaryOutput(state: state, environment: environment)
        plan.primaryInputUID = primaryInput(state: state, environment: environment)

        let playable = Set(environment.outputs.map(\.uid))
        let listening = Set(environment.listeners.map(\.id))

        // `alias` is a second name the same source is stored under: the
        // system microphone is also the device behind it.
        func deviceRoutes(for source: EndpointID, kind: SourceKind, alias: EndpointID? = nil) -> [RoutePlan] {
            let settings = state.settings(for: source)
            guard !settings.muted else { return [] }
            var stored = state.routes(for: source, kind: kind)
            if let alias { stored.merge(state.routes(for: alias, kind: kind)) { max($0, $1) } }
            struct Target: Hashable {
                var uid: String
                var listener: EndpointID?
            }
            var gains: [Target: Double] = [:]
            for (destination, routeGain) in stored {
                let target: Target
                // Volume and mute belong to the device, whichever way a
                // route got there: by name or as the system output.
                var settingsOfTarget = state.settings(forDestination: destination)
                if destination.listenerKey != nil {
                    // An app only hears us while it records the virtual mic.
                    guard let mic = environment.virtualMic, listening.contains(destination) else { continue }
                    target = Target(uid: mic.feedUID, listener: destination)
                } else {
                    let uid = destination == .primaryOutput ? plan.primaryOutputUID : destination.deviceUID
                    guard let uid, playable.contains(uid) else { continue }
                    target = Target(uid: uid, listener: nil)
                    settingsOfTarget = state.settings(forDestination: .device(uid))
                }
                let gain = settingsOfTarget.muted ? 0 : settings.volume * routeGain * settingsOfTarget.volume
                // The system output and an explicit pin can land on the same
                // device; that is one connection, not double volume.
                gains[target] = max(gains[target] ?? 0, gain)
            }
            return gains
                .map { RoutePlan(deviceUID: $0.key.uid, listener: $0.key.listener, gain: Float($0.value)) }
                .sorted { ($0.deviceUID, $0.listener?.rawValue ?? "") < ($1.deviceUID, $1.listener?.rawValue ?? "") }
        }

        for app in environment.apps {
            let settings = state.settings(for: app.id)
            let routes = deviceRoutes(for: app.id, kind: .app)
            let untouched = !settings.muted && settings.channelMode == .stereo
                && routes.count == 1 && routes[0].listener == nil
                && routes[0].deviceUID == environment.defaultOutputUID
                && routes[0].gain == 1
            plan.sources.append(SourcePlan(
                id: app.id, kind: .app, captureDeviceUID: nil, managed: !untouched,
                channelMode: settings.channelMode, routes: untouched ? [] : routes))
        }

        // Apps with settings of their own that are not listed right now. The
        // platform may hear one start before it is listed, and then already
        // knows where its sound belongs.
        let listed = Set(environment.apps.map(\.id))
        for (id, settings) in state.sources.sorted(by: { $0.key.rawValue < $1.key.rawValue })
        where id.appKey != nil && !listed.contains(id) && !settings.isDefault {
            let routes = deviceRoutes(for: id, kind: .app)
            let untouched = !settings.muted && settings.channelMode == .stereo
                && routes.count == 1 && routes[0].listener == nil
                && routes[0].deviceUID == environment.defaultOutputUID
                && routes[0].gain == 1
            plan.sources.append(SourcePlan(
                id: id, kind: .app, captureDeviceUID: nil, managed: !untouched,
                channelMode: settings.channelMode, routes: untouched ? [] : routes))
        }

        var inputSources: [(EndpointID, String?)] = [(.primaryInput, plan.primaryInputUID)]
        // The virtual mic is a way out, not a source: recording it back into
        // the matrix would only loop our own mixes. The system microphone
        // is already in the list: recording it a second time under its own
        // name would put it into a mix twice.
        inputSources += environment.inputs.filter { !$0.isCrosspointBus && $0.uid != plan.primaryInputUID }
            .map { (.device($0.uid), $0.uid) }
        let recordable = Set(environment.inputs.map(\.uid))
        for (id, capture) in inputSources {
            guard let capture, recordable.contains(capture) else { continue }
            let settings = state.settings(for: id)
            let routes = deviceRoutes(for: id, kind: .input, alias: id == .primaryInput ? .device(capture) : nil)
            plan.sources.append(SourcePlan(
                id: id, kind: .input, captureDeviceUID: capture, managed: !routes.isEmpty,
                channelMode: settings.channelMode, routes: routes))
        }

        // The system default is moved when the user asked to keep it on the
        // list, and always when macOS put it on a turned-off device.
        let outputIsOff = systemOutput.map { !state.isEnabled($0, input: false) } ?? false
        if state.enforceDefaultOutput || outputIsOff,
           let uid = plan.primaryOutputUID, uid != systemOutput {
            plan.desiredDefaultOutputUID = uid
        }
        let inputIsOff = systemInput.map { !state.isEnabled($0, input: true) } ?? false
        let real = environment.inputs.filter { !$0.isCrosspointBus }.map(\.uid)
        let inputUIDs = Set(environment.inputs.map(\.uid))
        if state.virtualMicIsSystemInput, let mic = environment.virtualMic, inputUIDs.contains(mic.microphoneUID) {
            // Apps left on "Default" become listeners. The real microphone
            // is still found through the list and pinned to them.
            if mic.microphoneUID != systemInput { plan.desiredDefaultInputUID = mic.microphoneUID }
        } else if state.enforceDefaultInput || inputIsOff {
            let uid = pick(priority: state.inputPriority, available: real,
                           fallback: inputIsOff ? nil : systemInput)
            if let uid, uid != systemInput {
                plan.desiredDefaultInputUID = uid
            }
        }
        return plan
    }
}

/// The platform side of the router. A port to another system implements
/// this; everything above it stays the same.
///
/// What the panel reads belongs to the main actor; `apply` may be called
/// from anywhere.
public protocol RoutingBackend: AnyObject, Sendable {
    @MainActor var environment: Environment { get }
    /// Called whenever devices or apps change.
    @MainActor var onEnvironmentChanged: (@MainActor () -> Void)? { get set }
    func apply(_ plan: RoutingPlan)
    /// Current peak level (0...1) of a source, for the meters.
    @MainActor func level(of source: EndpointID) -> Float
    @MainActor func level(ofDevice uid: String) -> Float
}
