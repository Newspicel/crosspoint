import Foundation

public enum DeviceKind: String, Codable, Sendable {
    case builtIn, bluetooth, usb, display, airPlay, virtual, aggregate, other
}

public struct DeviceInfo: Equatable, Sendable, Identifiable {
    public var uid: String
    public var name: String
    public var kind: DeviceKind
    public var inputChannels: Int
    public var outputChannels: Int
    public var sampleRate: Double
    /// One of Crosspoint's own virtual microphones (either side of the pair).
    public var isCrosspointBus: Bool
    /// The device's own output volume, 0...1: the one the volume keys move.
    /// `nil` when the device has no volume control (many displays).
    public var volume: Double?
    public var isMuted: Bool

    public var id: String { uid }

    public init(uid: String, name: String, kind: DeviceKind = .other, inputChannels: Int = 0,
                outputChannels: Int = 0, sampleRate: Double = 48_000, isCrosspointBus: Bool = false,
                volume: Double? = nil, isMuted: Bool = false) {
        self.volume = volume
        self.isMuted = isMuted
        self.uid = uid
        self.name = name
        self.kind = kind
        self.inputChannels = inputChannels
        self.outputChannels = outputChannels
        self.sampleRate = sampleRate
        self.isCrosspointBus = isCrosspointBus
    }
}

/// An app that is recording from a virtual microphone right now.
public struct BusListener: Equatable, Sendable, Identifiable {
    public var name: String
    /// Path to the app bundle or an icon file, for display.
    public var iconPath: String?

    public var id: String { name }

    public init(name: String, iconPath: String? = nil) {
        self.name = name
        self.iconPath = iconPath
    }
}

/// A virtual microphone provided by the driver: we write into `feedUID`,
/// other apps record from `microphoneUID`.
public struct VirtualBus: Equatable, Sendable, Identifiable {
    public var feedUID: String
    public var microphoneUID: String
    public var name: String
    /// Who hears what is pinned to this bus. An app cannot be sent sound
    /// directly; it only ever records an input device. Knowing which apps
    /// record this one is what lets the matrix say "to Discord".
    public var listeners: [BusListener]

    public var id: String { feedUID }

    public init(feedUID: String, microphoneUID: String, name: String, listeners: [BusListener] = []) {
        self.feedUID = feedUID
        self.microphoneUID = microphoneUID
        self.name = name
        self.listeners = listeners
    }
}

public struct AppDescriptor: Equatable, Sendable, Identifiable {
    public var id: EndpointID
    public var name: String
    /// Currently producing audio.
    public var isPlaying: Bool

    public init(id: EndpointID, name: String, isPlaying: Bool) {
        self.id = id
        self.name = name
        self.isPlaying = isPlaying
    }
}

/// What the platform currently sees. A plain value so the resolver can be
/// tested without any audio hardware.
public struct Environment: Equatable, Sendable {
    /// Devices that can play audio, without Crosspoint's own feeds.
    public var outputs: [DeviceInfo] = []
    /// Devices that can record audio, including Crosspoint's virtual mics.
    public var inputs: [DeviceInfo] = []
    public var buses: [VirtualBus] = []
    public var defaultOutputUID: String?
    public var defaultInputUID: String?
    public var apps: [AppDescriptor] = []

    public init() {}
}
