import Darwin
import Foundation

/// Unix socket server inside the app. Every connected client is one native
/// messaging host (`CrosspointBridge`), started by a browser on behalf of the
/// Crosspoint extension.
///
/// Threading: all socket work happens on a private serial queue. `sessions`
/// and `onSessionsChanged` belong to the main actor, which the compiler
/// checks. `start`, `stop`, `setVolume` and `setMuted` may be called from any
/// thread except from inside the private queue (which no public callback
/// ever runs on).
///
/// `@unchecked`: everything under "State confined to `queue`" is only
/// touched on that queue. That half is kept by this file, not by the
/// compiler.
public final class BrowserBridgeServer: @unchecked Sendable {
    public enum ServerError: Error, LocalizedError, Equatable {
        /// The socket path does not fit into `sockaddr_un` (103 bytes).
        case socketPathTooLong(String)
        /// Another running process is already listening on the socket.
        case socketInUse(String)
        /// A system call failed.
        case system(call: String, errno: Int32)

        public var errorDescription: String? {
            switch self {
            case .socketPathTooLong(let path):
                return "The bridge socket path is too long: \(path)"
            case .socketInUse(let path):
                return "Another Crosspoint instance is already listening on \(path)"
            case .system(let call, let code):
                return "\(call) failed: \(String(cString: strerror(code)))"
            }
        }
    }

    /// `~/Library/Application Support/Crosspoint/bridge.sock`
    public static var defaultSocketURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("Crosspoint", isDirectory: true)
            .appendingPathComponent("bridge.sock", isDirectory: false)
    }

    @MainActor public var onSessionsChanged: (@MainActor ([BrowserSession]) -> Void)?

    /// A volume or mute set through this server shows up here right away,
    /// before the extension confirms it.
    @MainActor public private(set) var sessions: [BrowserSession] = []

    // MARK: Tunables (internal so tests can shorten them; set before `start`)

    /// A longer line without a newline drops the client.
    var maxLineLength = 4 * 1024 * 1024
    /// More unsent bytes than this drop the client.
    var maxOutboundBytes = 256 * 1024
    var maxConnections = 32
    /// How long a value set by the app wins over older snapshots that were
    /// already on their way from the extension.
    var pendingWindow: TimeInterval = 1.0

    // MARK: State confined to `queue`

    private let socketURL: URL
    private let queue = DispatchQueue(label: "app.crosspoint.bridge.server")
    private var listenSource: DispatchSourceRead?
    private var boundPath: String?
    private var connections: [Connection] = []
    private var lastPublished: [BrowserSession] = []

    private let extensionVersion: String?

    /// `extensionVersion` is the version of the extension shipped with the
    /// app; connected extensions that are older reload themselves.
    public init(socketURL: URL = BrowserBridgeServer.defaultSocketURL, extensionVersion: String? = nil) {
        self.socketURL = socketURL
        self.extensionVersion = extensionVersion
    }

    deinit {
        // Nothing else can hold a reference here, so the queue-confined state
        // is ours. The cancel handlers close the descriptors.
        listenSource?.cancel()
        for connection in connections { connection.source?.cancel() }
        if let boundPath { unlink(boundPath) }
    }

    // MARK: Lifecycle

    /// Creates the directory, removes a stale socket file and starts
    /// listening. Does nothing if the server is already running.
    public func start() throws {
        try queue.sync { try startOnQueue() }
    }

    /// Closes all clients and the listening socket and removes the socket file.
    public func stop() {
        queue.sync { stopOnQueue() }
    }

    // MARK: Commands

    /// Asks the extension to set the volume (0...1) of one tab.
    public func setVolume(_ volume: Double, tabID: Int, session: UUID) {
        guard volume.isFinite else { return }
        let clamped = min(1, max(0, volume))
        queue.async { [weak self] in
            guard let self, let connection = self.connection(for: session) else { return }
            self.send(BridgeProtocol.setTabVolume(tabID: tabID, volume: clamped), to: connection)
            var pending = connection.pending[tabID] ?? Pending()
            pending.volume = clamped
            pending.volumeDeadline = Date().addingTimeInterval(self.pendingWindow)
            connection.pending[tabID] = pending
            self.scheduleExpiry(of: connection)
            self.publish()
        }
    }

    /// Asks the extension to mute or unmute one tab.
    public func setMuted(_ muted: Bool, tabID: Int, session: UUID) {
        queue.async { [weak self] in
            guard let self, let connection = self.connection(for: session) else { return }
            self.send(BridgeProtocol.setTabMuted(tabID: tabID, muted: muted), to: connection)
            var pending = connection.pending[tabID] ?? Pending()
            pending.muted = muted
            pending.mutedDeadline = Date().addingTimeInterval(self.pendingWindow)
            connection.pending[tabID] = pending
            self.scheduleExpiry(of: connection)
            self.publish()
        }
    }

    // MARK: Start / stop (on queue)

    private func startOnQueue() throws {
        guard listenSource == nil else { return }

        let path = socketURL.path
        guard var address = UnixSocket.address(path: path) else {
            throw ServerError.socketPathTooLong(path)
        }

        try FileManager.default.createDirectory(
            at: socketURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        // A socket file that still accepts connections belongs to a live
        // instance. Anything else at that path is a leftover.
        if UnixSocket.canConnect(to: &address) {
            throw ServerError.socketInUse(path)
        }
        if unlink(path) != 0, errno != ENOENT {
            throw ServerError.system(call: "unlink", errno: errno)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ServerError.system(call: "socket", errno: errno) }
        UnixSocket.configure(fd)

        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let code = errno
            close(fd)
            throw ServerError.system(call: "bind", errno: code)
        }
        // Only this user may talk to the app.
        chmod(path, 0o600)

        guard listen(fd, SOMAXCONN) == 0 else {
            let code = errno
            close(fd)
            unlink(path)
            throw ServerError.system(call: "listen", errno: code)
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptPending(listenFD: fd) }
        source.setCancelHandler { close(fd) }
        listenSource = source
        boundPath = path
        source.resume()
    }

    private func stopOnQueue() {
        listenSource?.cancel()
        listenSource = nil
        for connection in connections {
            connection.closed = true
            connection.source?.cancel()
            connection.source = nil
        }
        connections.removeAll()
        if let boundPath {
            unlink(boundPath)
            self.boundPath = nil
        }
        publish()
    }

    // MARK: Connections (on queue)

    private func acceptPending(listenFD: Int32) {
        while true {
            let fd = accept(listenFD, nil, nil)
            if fd < 0 {
                if errno == EINTR { continue }
                return // EAGAIN: nothing left. Other errors: try again on the next event.
            }
            UnixSocket.configure(fd)

            var uid: uid_t = 0
            var gid: gid_t = 0
            let sameUser = getpeereid(fd, &uid, &gid) == 0 && uid == getuid()
            guard sameUser, connections.count < maxConnections else {
                close(fd)
                continue
            }

            let connection = Connection(fd: fd)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self, weak connection] in
                guard let self, let connection else { return }
                self.readAvailable(from: connection)
            }
            source.setCancelHandler { close(fd) }
            connection.source = source
            connections.append(connection)
            source.resume()
        }
    }

    private func connection(for session: UUID) -> Connection? {
        connections.first { $0.id == session && $0.hello != nil && !$0.closed }
    }

    private func drop(_ connection: Connection) {
        guard !connection.closed else { return }
        connection.closed = true
        connection.source?.cancel()
        connection.source = nil
        connections.removeAll { $0 === connection }
        publish()
    }

    private func readAvailable(from connection: Connection) {
        var chunk = [UInt8](repeating: 0, count: 32 * 1024)
        while !connection.closed {
            let count = chunk.withUnsafeMutableBytes { read(connection.fd, $0.baseAddress, $0.count) }
            if count > 0 {
                connection.inbound.append(contentsOf: chunk[0..<count])
                consumeLines(of: connection)
                if connection.inbound.count > maxLineLength {
                    drop(connection)
                    return
                }
            } else if count == 0 {
                drop(connection) // Peer closed. A partial line is discarded.
                return
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else {
                drop(connection)
                return
            }
        }
    }

    private func consumeLines(of connection: Connection) {
        var start = 0
        var changed = false
        // `scanned` skips the part of an unfinished line that was already
        // searched, so a long line arriving in pieces is not rescanned.
        var searchFrom = connection.scanned
        while let newline = connection.inbound[searchFrom...].firstIndex(of: 0x0A) {
            var end = newline
            if end > start, connection.inbound[end - 1] == 0x0D { end -= 1 }
            if end > start, handle(line: Array(connection.inbound[start..<end]), from: connection) {
                changed = true
            }
            start = newline + 1
            searchFrom = start
        }
        if start > 0 { connection.inbound.removeFirst(start) }
        connection.scanned = connection.inbound.count
        if changed { publish() }
    }

    /// Returns true if the visible state changed.
    private func handle(line: [UInt8], from connection: Connection) -> Bool {
        guard let message = BridgeProtocol.parse(line: line) else { return false }
        switch message {
        case .hello(let pid, let bundleID):
            connection.hello = Hello(pid: pid, bundleID: bundleID ?? ProcessBundle.bundleID(pid: pid))
            send(BridgeProtocol.helloReply(extensionVersion: extensionVersion), to: connection)
            return true
        case .tabs(let tabs):
            connection.receive(tabs: tabs, now: Date())
            return connection.hello != nil
        }
    }

    // MARK: Sending (on queue)

    private func send(_ line: String, to connection: Connection) {
        guard !connection.closed else { return }
        connection.outbound.append(contentsOf: Array(line.utf8))
        connection.outbound.append(0x0A)
        flush(connection)
    }

    private func flush(_ connection: Connection) {
        while !connection.closed, !connection.outbound.isEmpty {
            let count = connection.outbound.withUnsafeBytes { write(connection.fd, $0.baseAddress, $0.count) }
            if count > 0 {
                connection.outbound.removeFirst(count)
            } else if count < 0, errno == EINTR {
                continue
            } else if count < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                // The client is not reading. Keep a bounded backlog and retry.
                if connection.outbound.count > maxOutboundBytes {
                    drop(connection)
                    return
                }
                if !connection.flushScheduled {
                    connection.flushScheduled = true
                    queue.asyncAfter(deadline: .now() + .milliseconds(20)) { [weak self, weak connection] in
                        guard let self, let connection else { return }
                        connection.flushScheduled = false
                        self.flush(connection)
                    }
                }
                return
            } else {
                drop(connection)
                return
            }
        }
    }

    // MARK: Publishing (on queue)

    private func scheduleExpiry(of connection: Connection) {
        queue.asyncAfter(deadline: .now() + pendingWindow + 0.05) { [weak self, weak connection] in
            guard let self, let connection, !connection.closed else { return }
            self.publish()
        }
    }

    private func publish() {
        let now = Date()
        let snapshot: [BrowserSession] = connections.compactMap { connection in
            guard let hello = connection.hello else { return nil }
            return BrowserSession(
                id: connection.id,
                pid: hello.pid,
                bundleID: hello.bundleID,
                tabs: connection.effectiveTabs(now: now)
            )
        }
        guard snapshot != lastPublished else { return }
        lastPublished = snapshot
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.sessions = snapshot
            self.onSessionsChanged?(snapshot)
        }
    }
}

// MARK: - Per client state

private struct Hello {
    var pid: Int32
    var bundleID: String?
}

/// A value the app asked for that the extension has not confirmed yet.
private struct Pending {
    var volume: Double?
    var volumeDeadline = Date.distantPast
    var muted: Bool?
    var mutedDeadline = Date.distantPast
}

/// Belongs to the server's queue, like the rest of its state.
private final class Connection: @unchecked Sendable {
    let id = UUID()
    let fd: Int32
    var source: DispatchSourceRead?
    var closed = false
    var inbound: [UInt8] = []
    /// Number of leading bytes of `inbound` known to contain no newline.
    var scanned = 0
    var outbound: [UInt8] = []
    var flushScheduled = false
    var hello: Hello?
    /// The last snapshot exactly as the extension sent it.
    private(set) var tabs: [BrowserTab] = []
    var pending: [Int: Pending] = [:]

    init(fd: Int32) {
        self.fd = fd
    }

    /// Takes a snapshot from the extension. A snapshot that carries a value
    /// the app asked for confirms it, which ends that override.
    func receive(tabs newTabs: [BrowserTab], now: Date) {
        tabs = newTabs
        settlePending(now: now)
    }

    /// Drops overrides that the extension has confirmed or that are too old.
    private func settlePending(now: Date) {
        guard !pending.isEmpty else { return }
        for (tabID, entry) in pending {
            var entry = entry
            let tab = tabs.first { $0.id == tabID }
            if let volume = entry.volume,
               now >= entry.volumeDeadline || tab.map({ abs($0.volume - volume) < 0.005 }) == true {
                entry.volume = nil
            }
            if let muted = entry.muted, now >= entry.mutedDeadline || tab?.muted == muted {
                entry.muted = nil
            }
            pending[tabID] = entry.volume == nil && entry.muted == nil ? nil : entry
        }
    }

    /// The extension's snapshot with the values the app just set laid over
    /// it, so a snapshot that was already on its way cannot undo them. After
    /// the deadline the extension's state wins again.
    func effectiveTabs(now: Date) -> [BrowserTab] {
        settlePending(now: now)
        guard !pending.isEmpty else { return tabs }
        var result = tabs
        for index in result.indices {
            guard let entry = pending[result[index].id] else { continue }
            if let volume = entry.volume { result[index].volume = volume }
            if let muted = entry.muted { result[index].muted = muted }
        }
        return result
    }
}

// MARK: - Socket helpers

enum UnixSocket {
    /// nil if the path does not fit.
    static func address(path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard !bytes.isEmpty, bytes.count < capacity else { return nil }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    /// Non-blocking, close-on-exec, no SIGPIPE.
    static func configure(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    static func canConnect(to address: inout sockaddr_un) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return result == 0
    }
}
