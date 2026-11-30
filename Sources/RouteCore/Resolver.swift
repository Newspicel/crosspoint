import Foundation

public struct RoutePlan: Equatable, Sendable {
    public var deviceUID: String
    /// Source volume x crosspoint gain x destination volume.
    public var gain: Float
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
        environment.buses.removeAll { !state.isEnabled($0.feedUID, input: false) }
        let systemOutput = environment.defaultOutputUID
        let systemInput = environment.defaultInputUID

        var plan = RoutingPlan()
        plan.lockedDeviceUIDs = locked
        plan.primaryOutputUID = primaryOutput(state: state, environment: environment)
        plan.primaryInputUID = primaryInput(state: state, environment: environment)

        let playable = Set(environment.outputs.map(\.uid)).union(environment.buses.map(\.feedUID))
        let recordable = Set(environment.inputs.map(\.uid))
        let feedForMicrophone = Dictionary(
            environment.buses.map { ($0.microphoneUID, $0.feedUID) }, uniquingKeysWith: { first, _ in first })

        func deviceRoutes(for source: EndpointID, kind: SourceKind, capture: String?) -> [RoutePlan] {
            let settings = state.settings(for: source)
            guard !settings.muted else { return [] }
            var gains: [String: Double] = [:]
            for (destination, routeGain) in state.routes(for: source, kind: kind) {
                let uid = destination == .primaryOutput ? plan.primaryOutputUID : destination.deviceUID
                guard let uid, playable.contains(uid) else { continue }
                // Recording a virtual mic back into itself would howl.
                if let capture, feedForMicrophone[capture] == uid { continue }
                let target = state.settings(forDestination: destination)
                let gain = target.muted ? 0 : settings.volume * routeGain * target.volume
                // Primary and an explicit crosspoint can land on the same
                // device; that is one connection, not double volume.
                gains[uid] = max(gains[uid] ?? 0, gain)
            }
            return gains
                .map { RoutePlan(deviceUID: $0.key, gain: Float($0.value)) }
                .sorted { $0.deviceUID < $1.deviceUID }
        }

        for app in environment.apps {
            let settings = state.settings(for: app.id)
            let routes = deviceRoutes(for: app.id, kind: .app, capture: nil)
            let untouched = !settings.muted && settings.channelMode == .stereo
                && routes.count == 1
                && routes[0].deviceUID == environment.defaultOutputUID
                && routes[0].gain == 1
            plan.sources.append(SourcePlan(
                id: app.id, kind: .app, captureDeviceUID: nil, managed: !untouched,
                channelMode: settings.channelMode, routes: untouched ? [] : routes))
        }

        var inputSources: [(EndpointID, String?)] = [(.primaryInput, plan.primaryInputUID)]
        inputSources += environment.inputs.map { (.device($0.uid), $0.uid) }
        for (id, capture) in inputSources {
            guard let capture, recordable.contains(capture) else { continue }
            let settings = state.settings(for: id)
            let routes = deviceRoutes(for: id, kind: .input, capture: capture)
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
        if state.virtualMicIsSystemInput,
           let bus = environment.buses.first(where: { inputUIDs.contains($0.microphoneUID) }) {
            // Apps left on "Default" record the mix. The real microphone is
            // still found through the list and pinned into it.
            if bus.microphoneUID != systemInput { plan.desiredDefaultInputUID = bus.microphoneUID }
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
public protocol RoutingBackend: AnyObject {
    var environment: Environment { get }
    /// Called on the main thread whenever devices or apps change.
    var onEnvironmentChanged: (() -> Void)? { get set }
    func apply(_ plan: RoutingPlan)
    /// Current peak level (0...1) of a source, for the meters.
    func level(of source: EndpointID) -> Float
    func level(ofDevice uid: String) -> Float
}
