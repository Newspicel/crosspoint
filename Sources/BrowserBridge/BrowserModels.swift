import Foundation

/// One browser tab as reported by the Crosspoint extension.
public struct BrowserTab: Identifiable, Equatable, Sendable {
    /// Chromium tab id. Unique inside one browser process.
    public let id: Int
    public var title: String
    /// Host of the tab's URL without a leading "www." ("" if unknown).
    public var host: String
    public var audible: Bool
    public var muted: Bool
    /// 0...1. The extension can only attenuate, never amplify.
    public var volume: Double
    public var favIconURL: String?

    public init(
        id: Int,
        title: String = "",
        host: String = "",
        audible: Bool = false,
        muted: Bool = false,
        volume: Double = 1,
        favIconURL: String? = nil
    ) {
        self.id = id
        self.title = title
        self.host = host
        self.audible = audible
        self.muted = muted
        self.volume = volume
        self.favIconURL = favIconURL
    }
}

/// One connected native messaging host, which is one extension instance
/// (one browser profile). A browser with several profiles shows up as several
/// sessions that share the same `pid`.
public struct BrowserSession: Identifiable, Equatable, Sendable {
    /// One per connected native host.
    public let id: UUID
    /// Pid of the browser's main process.
    public var pid: Int32
    /// For example "com.google.Chrome".
    public var bundleID: String?
    /// Audible tabs plus tabs with a non-default volume or mute.
    public var tabs: [BrowserTab]

    public init(id: UUID = UUID(), pid: Int32, bundleID: String? = nil, tabs: [BrowserTab] = []) {
        self.id = id
        self.pid = pid
        self.bundleID = bundleID
        self.tabs = tabs
    }
}
