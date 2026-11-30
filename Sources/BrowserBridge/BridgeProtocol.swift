import Foundation

/// The wire format between the app and the native messaging host:
/// newline-delimited JSON objects, UTF-8, in both directions.
///
/// host -> app       {"type":"hello","pid":123,"bundleID":"com.google.Chrome","version":1}
/// extension -> app  {"type":"tabs","tabs":[{"id":1,"title":"…","host":"…","audible":true,
///                    "muted":false,"volume":1,"favIconUrl":"…"}]}
/// app -> extension  {"type":"hello","app":"Crosspoint","version":1,"extensionVersion":"0.1.1"}   (reply to hello)
///                   {"type":"setTabVolume","tabId":1,"volume":0.5}
///                   {"type":"setTabMuted","tabId":1,"muted":true}
///
/// Unknown message types are ignored by every side.
enum BridgeProtocol {
    static let version = 1

    /// Limits for data that arrives from the socket.
    static let maxTabs = 512
    static let maxTitleLength = 512
    static let maxHostLength = 255
    static let maxFavIconURLLength = 16 * 1024

    enum Incoming: Equatable {
        case hello(pid: Int32, bundleID: String?)
        case tabs([BrowserTab])
    }

    /// Parses one line. Returns nil for anything that is not a known, well
    /// formed message. Never traps on foreign data.
    static func parse(line: [UInt8]) -> Incoming? {
        guard !line.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: Data(line)),
              let message = object as? [String: Any],
              let type = message["type"] as? String
        else { return nil }

        switch type {
        case "hello":
            guard let pid = integer(message["pid"]), pid > 0, pid <= Int(Int32.max) else { return nil }
            let bundleID = (message["bundleID"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return .hello(pid: Int32(pid), bundleID: bundleID)
        case "tabs":
            guard let list = message["tabs"] as? [Any] else { return nil }
            var seen = Set<Int>()
            var tabs: [BrowserTab] = []
            for entry in list.prefix(maxTabs) {
                guard let tab = parseTab(entry), seen.insert(tab.id).inserted else { continue }
                tabs.append(tab)
            }
            return .tabs(tabs)
        default:
            return nil
        }
    }

    static func parseTab(_ value: Any) -> BrowserTab? {
        guard let dict = value as? [String: Any], let id = integer(dict["id"]) else { return nil }
        let volume = number(dict["volume"]).map { min(1, max(0, $0)) } ?? 1
        let favIcon = (dict["favIconUrl"] as? String).flatMap { url -> String? in
            url.isEmpty || url.utf8.count > maxFavIconURLLength ? nil : url
        }
        return BrowserTab(
            id: id,
            title: String(((dict["title"] as? String) ?? "").prefix(maxTitleLength)),
            host: String(((dict["host"] as? String) ?? "").prefix(maxHostLength)),
            audible: boolean(dict["audible"]) ?? false,
            muted: boolean(dict["muted"]) ?? false,
            volume: volume,
            favIconURL: favIcon
        )
    }

    // MARK: Outgoing

    static var helloReply: String { helloReply(extensionVersion: nil) }

    /// `extensionVersion` is the version of the extension the app ships. An
    /// extension that is older reloads itself from its folder.
    static func helloReply(extensionVersion: String?) -> String {
        var reply = "{\"type\":\"hello\",\"app\":\"Crosspoint\",\"version\":\(version)"
        if let extensionVersion, !extensionVersion.isEmpty, extensionVersion.count <= 32,
           extensionVersion.allSatisfy({ $0.isNumber || $0 == "." }) {
            reply += ",\"extensionVersion\":\"\(extensionVersion)\""
        }
        return reply + "}"
    }

    /// `volume` must be finite; it is clamped to 0...1.
    static func setTabVolume(tabID: Int, volume: Double) -> String {
        let clamped = volume.isFinite ? min(1, max(0, volume)) : 1
        return "{\"type\":\"setTabVolume\",\"tabId\":\(tabID),\"volume\":\(clamped)}"
    }

    static func setTabMuted(tabID: Int, muted: Bool) -> String {
        "{\"type\":\"setTabMuted\",\"tabId\":\(tabID),\"muted\":\(muted ? "true" : "false")}"
    }

    // MARK: Tolerant JSON accessors

    private static func isBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    /// A JSON number without a fractional part that fits an Int.
    static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, !isBoolean(number) else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double == double.rounded(), abs(double) < 9e15 else { return nil }
        return Int(double)
    }

    static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, !isBoolean(number) else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }

    static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, isBoolean(number) else { return nil }
        return number.boolValue
    }
}
