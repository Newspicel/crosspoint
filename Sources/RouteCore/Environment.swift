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

/// The one virtual microphone the driver provides. Every app that records
/// it gets its own mix: the driver knows which app is reading and serves
/// each from its own slot of the hidden feed device.
public struct VirtualMic: Equatable, Sendable {
    /// Hidden device Crosspoint writes the mixes into.
    public var feedUID: String
    /// The microphone other apps see.
    public var microphoneUID: String
    public var name: String
    /// How many apps can have their own mix at once.
    public var slots: Int

    public init(feedUID: String, microphoneUID: String, name: String, slots: Int) {
        self.feedUID = feedUID
        self.microphoneUID = microphoneUID
        self.name = name
        self.slots = slots
    }
}

/// An app that is recording from the virtual microphone right now, which
/// makes it a destination in the matrix.
public struct ListeningApp: Equatable, Sendable, Identifiable {
    /// `EndpointID.listener` of the app's stable key.
    public var id: EndpointID
    public var name: String
    /// Path to the app bundle or an icon file, for display.
    public var iconPath: String?

    public init(id: EndpointID, name: String, iconPath: String? = nil) {
        self.id = id
        self.name = name
        self.iconPath = iconPath
    }
}

public struct AppDescriptor: Equatable, Sendable, Identifiable {
    public var id: EndpointID
    public var name: String
    /// Currently producing audio.
    public var isPlaying: Bool
    /// Plays straight to a device it picked itself, past Crosspoint's
    /// output: it can only be controlled through a tap.
    public var playsDirect: Bool

    public init(id: EndpointID, name: String, isPlaying: Bool, playsDirect: Bool = false) {
        self.id = id
        self.name = name
        self.isPlaying = isPlaying
        self.playsDirect = playsDirect
    }
}

/// What the platform currently sees. A plain value so the resolver can be
/// tested without any audio hardware.
public struct Environment: Equatable, Sendable {
    /// Devices that can play audio, without Crosspoint's own feeds.
    public var outputs: [DeviceInfo] = []
    /// Devices that can record audio, including Crosspoint's virtual mics.
    public var inputs: [DeviceInfo] = []
    public var virtualMic: VirtualMic?
    /// Apps recording the virtual microphone right now.
    public var listeners: [ListeningApp] = []
    /// An older Crosspoint driver is installed that cannot give each app
    /// its own mix.
    public var driverNeedsUpdate = false
    /// Crosspoint's output device is there: apps play through Crosspoint.
    public var hasOutputDevice = false
    public var defaultOutputUID: String?
    public var defaultInputUID: String?
    public var apps: [AppDescriptor] = []

    public init() {}
}
