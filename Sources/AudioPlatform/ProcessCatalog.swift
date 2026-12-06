import CoreAudio
import Darwin
import Foundation
import RouteCore

/// An app that plays audio, with every process that belongs to it.
public struct AudioApp: Identifiable, Equatable, Sendable {
    public let id: EndpointID
    public var name: String
    /// `.app` to take the icon from.
    public var bundlePath: String?
    /// Explicit icon file, wins over the bundle.
    public var iconPath: String?
    public var pids: [pid_t]
    public var isPlaying: Bool
    var objectIDs: [AudioObjectID]
}

struct ProcessCatalog {
    private struct Identity {
        var key: String
        var name: String
        var bundlePath: String?
        var iconPath: String?
    }

    private var identities: [pid_t: (path: String, identity: Identity)] = [:]
    /// Apps that produced sound at least once while we were running. The HAL
    /// knows dozens of silent clients; those would only be clutter.
    private var heard: Set<EndpointID> = []

    /// A cheap fingerprint of who is playing and who is recording. When it
    /// changes, the rows of the matrix have to be rebuilt.
    static func activitySignature() -> [UInt64] {
        processObjects().map { object in
            let playing = object.read(kAudioProcessPropertyIsRunningOutput, default: UInt32(0)) != 0
            let recording = object.read(kAudioProcessPropertyIsRunningInput, default: UInt32(0)) != 0
            return UInt64(object) << 2 | (playing ? 1 : 0) | (recording ? 2 : 0)
        }.sorted()
    }

    /// Audio process objects currently known to the HAL.
    static func processObjects() -> [AudioObjectID] {
        AudioObjectID.system.readArray(kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self)
    }

    /// Every audio client grouped into apps, including ones that never
    /// played. For diagnostics.
    mutating func everything() -> [AudioApp] {
        snapshot(includeSilent: true)
    }

    mutating func snapshot(includeSilent: Bool = false) -> [AudioApp] {
        let own = getpid()
        var apps: [EndpointID: AudioApp] = [:]
        var alive: Set<pid_t> = []

        for object in Self.processObjects() {
            let pid = object.read(kAudioProcessPropertyPID, default: pid_t(-1))
            guard pid > 0, pid != own else { continue }
            guard let identity = identity(for: pid) else { continue }
            alive.insert(pid)
            let playing = object.read(kAudioProcessPropertyIsRunningOutput, default: UInt32(0)) != 0
            let id = EndpointID.app(identity.key)
            if playing { heard.insert(id) }
            if var app = apps[id] {
                app.pids.append(pid)
                app.objectIDs.append(object)
                app.isPlaying = app.isPlaying || playing
                apps[id] = app
            } else {
                apps[id] = AudioApp(id: id, name: identity.name, bundlePath: identity.bundlePath,
                                    iconPath: identity.iconPath, pids: [pid], isPlaying: playing,
                                    objectIDs: [object])
            }
        }
        identities = identities.filter { alive.contains($0.key) }
        return apps.values
            .filter { includeSilent || heard.contains($0.id) }
            .map { app in
                var app = app
                app.pids.sort()
                app.objectIDs.sort()
                return app
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// The app a process belongs to, for a process that just started playing
    /// into Crosspoint's output and may not be listed yet. It counts as heard
    /// from now on.
    mutating func appID(forPID pid: pid_t) -> EndpointID? {
        guard pid > 0, pid != getpid(), let identity = identity(for: pid) else { return nil }
        let id = EndpointID.app(identity.key)
        heard.insert(id)
        return id
    }

    /// An app recording from a device, with the processes doing it.
    struct Recorder {
        var key: String
        var name: String
        var iconPath: String?
        var pids: [pid_t]
    }

    /// Apps that are recording from this device right now.
    mutating func recorders(of device: AudioObjectID) -> [Recorder] {
        let own = getpid()
        var found: [String: Recorder] = [:]
        for object in Self.processObjects() {
            guard object.read(kAudioProcessPropertyIsRunningInput, default: UInt32(0)) != 0 else { continue }
            let pid = object.read(kAudioProcessPropertyPID, default: pid_t(-1))
            guard pid > 0, pid != own else { continue }
            let devices = object.readArray(kAudioProcessPropertyDevices,
                                           scope: kAudioObjectPropertyScopeInput, of: AudioObjectID.self)
            guard devices.contains(device), let identity = identity(for: pid) else { continue }
            found[identity.key, default: Recorder(key: identity.key, name: identity.name,
                                                  iconPath: identity.iconPath ?? identity.bundlePath, pids: [])]
                .pids.append(pid)
        }
        return found.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: Identity

    private mutating func identity(for pid: pid_t) -> Identity? {
        guard let path = Self.executablePath(of: pid) else { return nil }
        if let cached = identities[pid], cached.path == path { return cached.identity }
        let identity = Self.resolve(pid: pid, path: path)
        identities[pid] = (path, identity)
        return identity
    }

    private static let friendlyNames = [
        "systemsoundserverd": "System Sounds",
        "corespeechd": "Siri",
        "assistantd": "Siri",
        "avconferenced": "FaceTime",
        "AirPlayXPCHelper": "AirPlay",
        "AirPlayUIAgent": "AirPlay",
        "com.apple.WebKit.GPU": "Web Content",
    ]

    /// Bundles whose icon stands in for a system service that has none of
    /// its own. System Sounds borrows the Sound pane of System Settings.
    private static let friendlyIcons = [
        "systemsoundserverd": "/System/Library/ExtensionKit/Extensions/Sound.appex",
    ]

    private static func resolve(pid: pid_t, path: String) -> Identity {
        let executable = (path as NSString).lastPathComponent
        // Only runtimes that host other programs need their command line.
        let lowered = executable.lowercased()
        let needsArguments = lowered == "java" || lowered == "javaw" || lowered.hasPrefix("wine")
            || lowered.hasPrefix("crossover")
        let facts = ProcessFacts(executablePath: path, arguments: needsArguments ? arguments(of: pid) : [])

        switch AppNaming.identify(facts) {
        case .bundle(let bundlePath):
            return bundleIdentity(bundlePath)

        case .named(let key, let name, let iconPath):
            var identity = Identity(key: key, name: name, bundlePath: nil, iconPath: nil)
            if let iconPath, FileManager.default.fileExists(atPath: iconPath) {
                identity.iconPath = iconPath
            } else if key == "minecraft", FileManager.default.fileExists(atPath: "/Applications/Minecraft.app") {
                identity.bundlePath = "/Applications/Minecraft.app"
            } else {
                // Borrow the icon of whatever launched it.
                identity.bundlePath = owningBundle(of: pid)
            }
            return identity

        case .helper(let fallbackName):
            if let bundle = owningBundle(of: pid) { return bundleIdentity(bundle) }
            let icon = friendlyIcons[fallbackName].flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
            return Identity(key: "proc:" + fallbackName, name: friendlyNames[fallbackName] ?? fallbackName,
                            bundlePath: icon, iconPath: nil)
        }
    }

    private static func bundleIdentity(_ path: String) -> Identity {
        let bundle = Bundle(path: path)
        let info = bundle?.localizedInfoDictionary ?? [:]
        let plain = bundle?.infoDictionary ?? [:]
        let name = (info["CFBundleDisplayName"] ?? info["CFBundleName"]
            ?? plain["CFBundleDisplayName"] ?? plain["CFBundleName"]) as? String
        let fallback = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        // Some apps hide direction marks in their name; they break sorting.
        let cleaned = name.map { String($0.unicodeScalars.filter { $0.properties.generalCategory != .format }) }?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Identity(key: bundle?.bundleIdentifier ?? "path:" + fallback,
                        name: cleaned?.isEmpty == false ? cleaned! : fallback,
                        bundlePath: path, iconPath: nil)
    }

    /// The app a bare helper works for: the process macOS holds responsible
    /// for it, otherwise the nearest ancestor that lives in an app bundle.
    private static func owningBundle(of pid: pid_t) -> String? {
        if let responsible = responsiblePID(of: pid), responsible != pid, responsible > 1,
           let path = executablePath(of: responsible),
           let bundle = AppNaming.outermostAppBundle(in: path) {
            return bundle
        }
        var current = pid
        for _ in 0..<6 {
            guard let parent = parentPID(of: current), parent > 1 else { return nil }
            if let path = executablePath(of: parent), let bundle = AppNaming.outermostAppBundle(in: path) {
                return bundle
            }
            current = parent
        }
        return nil
    }

    // MARK: Process inspection

    static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func parentPID(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
    }

    private typealias ResponsibilityFunction = @convention(c) (pid_t) -> pid_t
    private static let responsibility: ResponsibilityFunction? = {
        // Not in the public headers, but exported by libSystem and stable for
        // many releases. Everything still works without it.
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        else { return nil }
        return unsafeBitCast(symbol, to: ResponsibilityFunction.self)
    }()

    private static func responsiblePID(of pid: pid_t) -> pid_t? {
        guard let responsibility else { return nil }
        let result = responsibility(pid)
        return result > 0 ? result : nil
    }

    /// Argument vector of another process of the same user.
    static func arguments(of pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return [] }

        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var index = MemoryLayout<Int32>.size
        // Skip the executable path and its padding.
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }

        var arguments: [String] = []
        while index < size, arguments.count < Int(argc) {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            arguments.append(String(decoding: buffer[start..<index], as: UTF8.self))
            index += 1
        }
        return arguments
    }
}
