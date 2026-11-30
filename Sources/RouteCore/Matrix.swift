import Foundation

// What the matrix shows, as far as routing is concerned: which rows and
// columns there are, and which stored routes a pin at a crossing stands for.
// The panel adds icons and wording on top; the rules live here, next to the
// resolver that has to agree with them.
//
// The device macOS is using stands for two things at once: itself, and
// "wherever the system goes". A pin made there follows the system; a pin on
// any other device stays on that device. So the system's row or column has
// two endpoints, and everything it shows or changes covers both.

/// A microphone row.
public struct MatrixRow: Equatable, Sendable, Identifiable {
    /// What the row's own volume, mute and channel mode are stored under.
    public let id: EndpointID
    /// `nil` for an unplugged device whose name was never noted.
    public var name: String?
    public var deviceUID: String?
    public var isOnline: Bool
    /// The microphone macOS currently uses.
    public var isSystemDefault: Bool

    /// Every endpoint a pin of this row may be stored under. New pins go to
    /// the first.
    public var endpoints: [EndpointID] {
        if isSystemDefault, let deviceUID { return [.primaryInput, .device(deviceUID)] }
        return [id]
    }
}

/// An output column.
public struct MatrixColumn: Equatable, Sendable, Identifiable {
    /// What the column's own volume and mute are stored under: always the
    /// device, also for the one the system plays on.
    public let id: EndpointID
    public var name: String?
    public var deviceUID: String?
    public var isOnline: Bool
    /// The output macOS currently uses.
    public var isSystemDefault: Bool

    /// As for a row: new pins go to the first.
    public var endpoints: [EndpointID] {
        if isSystemDefault, let deviceUID { return [.primaryOutput, .device(deviceUID)] }
        return [id]
    }
}

public enum Matrix {
    /// The connected microphones, then configured ones that are unplugged.
    public static func inputRows(state: RoutingState, environment: Environment, plan: RoutingPlan) -> [MatrixRow] {
        var rows: [MatrixRow] = []
        for device in environment.inputs where !device.isCrosspointBus && state.isEnabled(device.uid, input: true) {
            // The microphone macOS uses is the row whose pins follow the system.
            let isDefault = device.uid == plan.primaryInputUID
            rows.append(MatrixRow(id: isDefault ? .primaryInput : .device(device.uid), name: device.name,
                                  deviceUID: device.uid, isOnline: true, isSystemDefault: isDefault))
        }
        for (id, settings) in state.sources.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            guard let uid = id.deviceUID, settings.routes?.isEmpty == false,
                  state.isEnabled(uid, input: true),
                  !rows.contains(where: { $0.deviceUID == uid })
            else { continue }
            rows.append(MatrixRow(id: id, name: state.deviceName(uid), deviceUID: uid,
                                  isOnline: false, isSystemDefault: false))
        }
        return rows
    }

    /// The connected outputs, the system's first: that is where most pins are.
    public static func deviceColumns(state: RoutingState, environment: Environment, plan: RoutingPlan) -> [MatrixColumn] {
        let columns = environment.outputs
            .filter { !$0.isCrosspointBus && state.isEnabled($0.uid, input: false) }
            .map { device in
                MatrixColumn(id: .device(device.uid), name: device.name, deviceUID: device.uid,
                             isOnline: true, isSystemDefault: device.uid == plan.primaryOutputUID)
            }
        return columns.filter(\.isSystemDefault) + columns.filter { !$0.isSystemDefault }
    }

    /// Devices that hold pins but are not among the columns `shown`. A
    /// device that was switched off is hidden, not shown as unplugged.
    public static func unpluggedColumns(state: RoutingState, shown: [EndpointID]) -> [MatrixColumn] {
        var unplugged: Set<EndpointID> = []
        for settings in state.sources.values {
            for destination in (settings.routes ?? [:]).keys {
                guard let uid = destination.deviceUID, state.isEnabled(uid, input: false),
                      !shown.contains(destination)
                else { continue }
                unplugged.insert(destination)
            }
        }
        return unplugged.sorted { $0.rawValue < $1.rawValue }.map { id in
            MatrixColumn(id: id, name: id.deviceUID.flatMap(state.deviceName), deviceUID: id.deviceUID,
                         isOnline: false, isSystemDefault: false)
        }
    }
}

// MARK: Pins

extension RoutingState {
    /// One stored route.
    public struct Pin: Equatable, Sendable {
        public var source: EndpointID
        public var destination: EndpointID
        public var gain: Double
    }

    /// Every stored route that the pin between these endpoints stands for.
    public func pins(sources: [EndpointID], kind: SourceKind, destinations: [EndpointID]) -> [Pin] {
        var found: [Pin] = []
        for source in sources {
            let routes = routes(for: source, kind: kind)
            for destination in destinations {
                if let gain = routes[destination] {
                    found.append(Pin(source: source, destination: destination, gain: gain))
                }
            }
        }
        return found
    }

    /// The level the crossing shows, `nil` when there is no pin. Two routes
    /// that land on the same device are one connection at the louder level,
    /// which is how the resolver plays them.
    public func pinGain(sources: [EndpointID], kind: SourceKind, destinations: [EndpointID]) -> Double? {
        pins(sources: sources, kind: kind, destinations: destinations).map(\.gain).max()
    }

    /// Sets a pin where there is none, under the first endpoint of each
    /// side; takes away every route the pin stands for where there is one.
    public mutating func togglePin(sources: [EndpointID], kind: SourceKind, destinations: [EndpointID]) {
        let existing = pins(sources: sources, kind: kind, destinations: destinations)
        if existing.isEmpty {
            guard let source = sources.first, let destination = destinations.first else { return }
            toggleRoute(from: source, kind: kind, to: destination)
        } else {
            for pin in existing { toggleRoute(from: pin.source, kind: kind, to: pin.destination) }
        }
    }

    public mutating func setPinGain(_ gain: Double, sources: [EndpointID], kind: SourceKind, destinations: [EndpointID]) {
        for pin in pins(sources: sources, kind: kind, destinations: destinations) {
            setRouteGain(gain, from: pin.source, kind: kind, to: pin.destination)
        }
    }
}
