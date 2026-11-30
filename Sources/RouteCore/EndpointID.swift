import Foundation

/// Stable identity of a row (source) or column (destination) in the matrix.
///
/// The raw value is what gets persisted, so it never contains anything that
/// changes between launches (no pids, no Core Audio object IDs).
public struct EndpointID: Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }

    /// Follows the output priority list to the best available device.
    public static let primaryOutput = EndpointID(rawValue: "primary:out")
    /// Follows the input priority list to the best available microphone.
    public static let primaryInput = EndpointID(rawValue: "primary:in")

    public static func device(_ uid: String) -> EndpointID { EndpointID(rawValue: "dev:" + uid) }
    public static func app(_ key: String) -> EndpointID { EndpointID(rawValue: "app:" + key) }
    /// An app as a destination: what that app records from the virtual mic.
    public static func listener(_ key: String) -> EndpointID { EndpointID(rawValue: "listen:" + key) }

    public var deviceUID: String? { rawValue.hasPrefix("dev:") ? String(rawValue.dropFirst(4)) : nil }
    public var appKey: String? { rawValue.hasPrefix("app:") ? String(rawValue.dropFirst(4)) : nil }
    public var listenerKey: String? { rawValue.hasPrefix("listen:") ? String(rawValue.dropFirst(7)) : nil }
    public var isPrimary: Bool { self == .primaryOutput || self == .primaryInput }

    public var description: String { rawValue }
}

extension EndpointID: Codable {
    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Lets `[EndpointID: T]` encode as a JSON object instead of a flat array.
extension EndpointID: CodingKeyRepresentable {
    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public var codingKey: CodingKey { Key(stringValue: rawValue) }

    public init?<T: CodingKey>(codingKey: T) {
        self.init(rawValue: codingKey.stringValue)
    }
}
