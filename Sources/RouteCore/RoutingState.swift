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
    /// Remembered so an app that is not running can still be shown by
    /// name. Devices are remembered in `RoutingState.deviceNames`.
    public var lastKnownName: String?

    public init() {}

    // Decoding takes whatever is there and defaults the rest, so a document
    // written by an older version keeps loading when a field is added.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        volume = try values.decodeIfPresent(Double.self, forKey: .volume) ?? 1
        muted = try values.decodeIfPresent(Bool.self, forKey: .muted) ?? false
        channelMode = try values.decodeIfPresent(ChannelMode.self, forKey: .channelMode) ?? .stereo
        routes = try values.decodeIfPresent([EndpointID: Double].self, forKey: .routes)
        lastKnownName = try values.decodeIfPresent(String.self, forKey: .lastKnownName)
    }

    var isDefault: Bool {
        volume == 1 && !muted && channelMode == .stereo && routes == nil
    }
}

public struct DestinationSettings: Codable, Equatable, Sendable {
    public var volume: Double = 1
    public var muted = false
    public var lastKnownName: String?

    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        volume = try values.decodeIfPresent(Double.self, forKey: .volume) ?? 1
        muted = try values.decodeIfPresent(Bool.self, forKey: .muted) ?? false
        lastKnownName = try values.decodeIfPresent(String.self, forKey: .lastKnownName)
    }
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
    /// Device UIDs the user turned off. A turned-off device is never played
    /// to or recorded from, never becomes "Primary", and the system default
    /// is moved away from it. Outputs and inputs are separate, because one
    /// device can be a good speaker and an unwanted microphone.
    public var disabledOutputs: Set<String> = []
    public var disabledInputs: Set<String> = []
    /// Also keep every other app off a switched-off device, by holding it
    /// exclusively. This is what stops Bluetooth headphones from dropping
    /// into their low-quality call mode when some app opens their microphone.
    public var blockDisabledDevices = true
    /// Draw level meters. They need Crosspoint to listen to every playing
    /// app while the panel is open, and macOS puts its recording indicator
    /// back into the menu bar each time that starts. Off by default, so
    /// that just opening the panel records nothing.
    public var levelMeters = false
    /// Apps that have listened on the virtual mic before. A new listener is
    /// given the system microphone once, so an app that records Crosspoint
    /// Mic is never silent by surprise; what the user does with that pin
    /// afterwards is theirs.
    public var knownListeners: Set<String> = []
    /// Make the virtual microphone the macOS input, so apps set to "Default"
    /// become listeners too. It is not part of the microphone priority list;
    /// this switch is the only way it becomes the system input.
    public var virtualMicIsSystemInput = false
    /// Names of devices by UID, as last seen, so a device on a priority
    /// list is still shown by name while it is unplugged.
    public var deviceNames: [String: String] = [:]
    /// The output picked by hand in the panel while "keep the system output
    /// on the priority list" is on. It is the system output ahead of the
    /// list for as long as it stays connected and nothing the list ranks
    /// higher connects; then the list decides again.
    public var chosenOutputUID: String?
    /// The panel's accent colour as "#RRGGBB". `nil` is the system's own.
    public var accentColor: String?
    /// Ask GitHub once a day whether there is a newer release.
    public var checkForUpdates = true

    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        sources = try values.decodeIfPresent([EndpointID: SourceSettings].self, forKey: .sources) ?? [:]
        destinations = try values.decodeIfPresent([EndpointID: DestinationSettings].self, forKey: .destinations) ?? [:]
        outputPriority = try values.decodeIfPresent([String].self, forKey: .outputPriority) ?? []
        inputPriority = try values.decodeIfPresent([String].self, forKey: .inputPriority) ?? []
        enforceDefaultOutput = try values.decodeIfPresent(Bool.self, forKey: .enforceDefaultOutput) ?? false
        enforceDefaultInput = try values.decodeIfPresent(Bool.self, forKey: .enforceDefaultInput) ?? false
        disabledOutputs = try values.decodeIfPresent(Set<String>.self, forKey: .disabledOutputs) ?? []
        disabledInputs = try values.decodeIfPresent(Set<String>.self, forKey: .disabledInputs) ?? []
        blockDisabledDevices = try values.decodeIfPresent(Bool.self, forKey: .blockDisabledDevices) ?? true
        knownListeners = try values.decodeIfPresent(Set<String>.self, forKey: .knownListeners) ?? []
        levelMeters = try values.decodeIfPresent(Bool.self, forKey: .levelMeters) ?? false
        virtualMicIsSystemInput = try values.decodeIfPresent(Bool.self, forKey: .virtualMicIsSystemInput) ?? false
        deviceNames = try values.decodeIfPresent([String: String].self, forKey: .deviceNames) ?? [:]
        chosenOutputUID = try values.decodeIfPresent(String.self, forKey: .chosenOutputUID)
        accentColor = try values.decodeIfPresent(String.self, forKey: .accentColor)
        checkForUpdates = try values.decodeIfPresent(Bool.self, forKey: .checkForUpdates) ?? true
    }

    public func isEnabled(_ uid: String, input: Bool) -> Bool {
        !(input ? disabledInputs : disabledOutputs).contains(uid)
    }

    public mutating func setEnabled(_ enabled: Bool, uid: String, input: Bool) {
        if input {
            if enabled { disabledInputs.remove(uid) } else { disabledInputs.insert(uid) }
        } else {
            if enabled { disabledOutputs.remove(uid) } else { disabledOutputs.insert(uid) }
        }
    }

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

    /// The same for a row of the matrix, which can be stored under more
    /// than one endpoint.
    public mutating func resetSources(_ endpoints: [EndpointID]) {
        for id in endpoints { resetSource(id) }
    }

    /// The name a device had when it was last connected. Documents from
    /// before `deviceNames` kept it with the device's settings; those are
    /// still read, and nothing new is written there.
    public func deviceName(_ uid: String) -> String? {
        deviceNames[uid]
            ?? destinations[.device(uid)]?.lastKnownName
            ?? sources[.device(uid)]?.lastKnownName
    }

    /// Notes the names of connected devices. Returns `true` if anything
    /// changed.
    @discardableResult
    public mutating func rememberDeviceNames(_ devices: [DeviceInfo]) -> Bool {
        var changed = false
        for device in devices where !device.isCrosspointBus && deviceNames[device.uid] != device.name {
            deviceNames[device.uid] = device.name
            changed = true
        }
        return changed
    }

    /// Outputs that were connected before, are not connected now, and can
    /// be asked to connect: Bluetooth devices, which Core Audio names after
    /// their address. Switched-off ones are left out.
    public func connectableOutputs(connected: [String]) -> [DeviceInfo] {
        let known = outputPriority + deviceNames.keys.sorted().filter { !outputPriority.contains($0) }
        return known.compactMap { uid in
            guard Self.isBluetoothOutput(uid), !connected.contains(uid), isEnabled(uid, input: false),
                  let name = deviceName(uid)
            else { return nil }
            return DeviceInfo(uid: uid, name: name, kind: .bluetooth, outputChannels: 2)
        }
    }

    /// `AA-BB-CC-DD-EE-FF:output`
    static func isBluetoothOutput(_ uid: String) -> Bool {
        let parts = uid.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[1] == "output" else { return false }
        let bytes = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        return bytes.count == 6 && bytes.allSatisfy { $0.count == 2 && $0.allSatisfy(\.isHexDigit) }
    }

    /// Drops the output picked by hand once it no longer applies: it was
    /// disconnected or switched off, or something the priority list ranks
    /// higher has just connected (putting headphones in is a choice too).
    /// `appeared` are the outputs that were not connected a moment ago.
    /// Returns `true` if the choice was dropped.
    @discardableResult
    public mutating func reviewChosenOutput(connected: [String], appeared: Set<String>) -> Bool {
        guard let chosen = chosenOutputUID else { return false }
        let rank = outputPriority.firstIndex(of: chosen) ?? outputPriority.count
        let outranked = appeared.contains { uid in
            isEnabled(uid, input: false) && (outputPriority.firstIndex(of: uid) ?? outputPriority.count) < rank
        }
        guard !enforceDefaultOutput || !connected.contains(chosen) || !isEnabled(chosen, input: false) || outranked
        else { return false }
        chosenOutputUID = nil
        return true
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
