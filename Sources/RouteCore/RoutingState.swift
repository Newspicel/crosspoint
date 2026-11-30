import Foundation

/// How a stereo source is folded before it is sent anywhere.
public enum ChannelMode: String, Codable, Sendable, CaseIterable {
    case stereo
    /// Both channels summed at half gain to both sides.
    case mono
    /// Left channel to both sides (a mic on input 1 of an interface).
    case left
    /// Right channel to both sides.
    case right
}

public enum SourceKind: String, Codable, Sendable {
    case app
    case input
}

public struct SourceSettings: Codable, Equatable, Sendable {
    /// Linear gain, 0...`RoutingState.maxVolume`.
    public var volume: Double = 1
    public var muted = false
    public var channelMode: ChannelMode = .stereo
    /// Destination and crosspoint gain. `nil` means the user never touched
    /// this row and it follows the default for its kind.
    public var routes: [EndpointID: Double]?
    /// Remembered so an offline source can still be shown by name.
    public var lastKnownName: String?
    public var hidden = false

    public init() {}

    var isDefault: Bool {
        volume == 1 && !muted && channelMode == .stereo && routes == nil && !hidden
    }
}

public struct DestinationSettings: Codable, Equatable, Sendable {
    public var volume: Double = 1
    public var muted = false
    public var lastKnownName: String?
    public var hidden = false

    public init() {}
}

/// Everything the user configured. This is the whole persisted document.
public struct RoutingState: Codable, Equatable, Sendable {
    public static let maxVolume: Double = 1.5

    public var sources: [EndpointID: SourceSettings] = [:]
    public var destinations: [EndpointID: DestinationSettings] = [:]
    /// Device UIDs, most preferred first.
    public var outputPriority: [String] = []
    public var inputPriority: [String] = []
    /// Keep the macOS default output on the best device of the priority list.
    public var enforceDefaultOutput = false
    /// Keep the macOS default input on the best device of the priority list.
    public var enforceDefaultInput = false

    public init() {}

    // MARK: Reading

    public func settings(for source: EndpointID) -> SourceSettings {
        sources[source] ?? SourceSettings()
    }

    public func settings(forDestination destination: EndpointID) -> DestinationSettings {
        destinations[destination] ?? DestinationSettings()
    }

    /// Apps play on the primary output until told otherwise; inputs go nowhere.
    public static func defaultRoutes(for kind: SourceKind) -> [EndpointID: Double] {
        switch kind {
        case .app: [.primaryOutput: 1]
        case .input: [:]
        }
    }

    public func routes(for source: EndpointID, kind: SourceKind) -> [EndpointID: Double] {
        sources[source]?.routes ?? Self.defaultRoutes(for: kind)
    }

    public func isRouted(_ source: EndpointID, kind: SourceKind, to destination: EndpointID) -> Bool {
        routes(for: source, kind: kind)[destination] != nil
    }

    // MARK: Editing

    public mutating func updateSource(_ source: EndpointID, _ change: (inout SourceSettings) -> Void) {
        var settings = sources[source] ?? SourceSettings()
        change(&settings)
        settings.volume = min(max(settings.volume, 0), Self.maxVolume)
        // Keep the document small: rows back in their default state are dropped.
        sources[source] = settings.isDefault ? nil : settings
    }

    public mutating func updateDestination(_ destination: EndpointID, _ change: (inout DestinationSettings) -> Void) {
        var settings = destinations[destination] ?? DestinationSettings()
        change(&settings)
        settings.volume = min(max(settings.volume, 0), Self.maxVolume)
        destinations[destination] = settings
    }

    public mutating func toggleRoute(from source: EndpointID, kind: SourceKind, to destination: EndpointID) {
        var routes = routes(for: source, kind: kind)
        if routes[destination] != nil {
            routes[destination] = nil
        } else {
            routes[destination] = 1
        }
        setRoutes(routes, for: source, kind: kind)
    }

    public mutating func setRouteGain(_ gain: Double, from source: EndpointID, kind: SourceKind, to destination: EndpointID) {
        var routes = routes(for: source, kind: kind)
        routes[destination] = min(max(gain, 0), Self.maxVolume)
        setRoutes(routes, for: source, kind: kind)
    }

    private mutating func setRoutes(_ routes: [EndpointID: Double], for source: EndpointID, kind: SourceKind) {
        updateSource(source) { settings in
            settings.routes = routes == Self.defaultRoutes(for: kind) ? nil : routes
        }
    }

    /// Puts a source back to its untouched state.
    public mutating func resetSource(_ source: EndpointID) {
        sources[source] = nil
    }

    /// Appends devices seen for the first time to the end of the priority
    /// lists. Returns `true` if anything changed.
    @discardableResult
    public mutating func noteDevices(outputs: [String], inputs: [String]) -> Bool {
        var changed = false
        for uid in outputs where !outputPriority.contains(uid) {
            outputPriority.append(uid)
            changed = true
        }
        for uid in inputs where !inputPriority.contains(uid) {
            inputPriority.append(uid)
            changed = true
        }
        return changed
    }
}
