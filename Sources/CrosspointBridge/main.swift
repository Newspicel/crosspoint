// CrosspointBridge: the native messaging host of the Crosspoint extension.
//
// A Chromium browser starts this tool when the extension calls
// chrome.runtime.connectNative("app.crosspoint.bridge"). It relays messages
// between the browser (stdin/stdout, Chrome's framing: 4-byte little-endian
// length followed by JSON) and the Crosspoint app (unix socket,
// newline-delimited JSON).
//
// It exits when stdin closes (browser or extension gone) or when the socket
// closes (app gone), and with status 1 if the app cannot be reached within a
// few seconds. The extension reconnects by itself.
//
// Environment:
//   CROSSPOINT_BRIDGE_SOCKET           socket path (default: ~/Library/Application Support/Crosspoint/bridge.sock)
//   CROSSPOINT_BRIDGE_CONNECT_TIMEOUT  seconds to keep trying to reach the app (default 5)

import Darwin
import Foundation

let protocolVersion = 1
/// Chrome accepts at most 1 MB per message from a native host.
let maxMessageToBrowser = 1024 * 1024
/// Far above anything the extension sends. A larger length means the stream is broken. The same
/// as the longest line the app accepts (`BrowserBridgeServer.maxLineLength`): passing on more
/// would only make the app drop the connection.
let maxMessageFromBrowser = 4 * 1024 * 1024

func log(_ message: String) {
    let line = Array("CrosspointBridge: \(message)\n".utf8)
    _ = line.withUnsafeBytes { write(STDERR_FILENO, $0.baseAddress, $0.count) }
}

/// Both relay threads may decide to quit at the same time. All output goes
/// through write(2) directly, so there is nothing left to flush.
func quit(_ status: Int32) -> Never {
    _exit(status)
}

// MARK: Blocking I/O

/// Reads exactly `count` bytes. nil on end of file or error.
func readFully(_ fd: Int32, count: Int) -> [UInt8]? {
    var buffer = [UInt8](repeating: 0, count: count)
    var filled = 0
    while filled < count {
        let received = buffer.withUnsafeMutableBytes { raw in
            read(fd, raw.baseAddress.map { $0 + filled }, count - filled)
        }
        if received > 0 {
            filled += received
        } else if received < 0, errno == EINTR {
            continue
        } else {
            return nil
        }
    }
    return buffer
}

/// Writes all bytes. false on error.
func writeFully(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
    var sent = 0
    while sent < bytes.count {
        let written = bytes.withUnsafeBytes { raw in
            write(fd, raw.baseAddress.map { $0 + sent }, bytes.count - sent)
        }
        if written > 0 {
            sent += written
        } else if written < 0, errno == EINTR {
            continue
        } else {
            return false
        }
    }
    return true
}

// MARK: Socket

func socketPath() -> String {
    if let override = ProcessInfo.processInfo.environment["CROSSPOINT_BRIDGE_SOCKET"], !override.isEmpty {
        return override
    }
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
    return base.appendingPathComponent("Crosspoint/bridge.sock").path
}

func connectTimeout() -> TimeInterval {
    if let text = ProcessInfo.processInfo.environment["CROSSPOINT_BRIDGE_CONNECT_TIMEOUT"],
       let seconds = TimeInterval(text), seconds >= 0, seconds <= 600 {
        return seconds
    }
    return 5
}

/// One connection attempt. nil if the app is not listening.
func connectOnce(path: String) -> Int32? {
    var address = sockaddr_un()
    let bytes = Array(path.utf8)
    guard !bytes.isEmpty, bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
        log("socket path is too long: \(path)")
        quit(1)
    }
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }

    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    let result = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    if result == 0 { return fd }
    close(fd)
    return nil
}

/// True once the browser has closed our stdin and nothing is left to read.
/// A pipe at end of file polls as readable with zero bytes available.
func stdinIsClosed() -> Bool {
    var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
    guard poll(&descriptor, 1, 0) > 0,
          Int32(descriptor.revents) & (POLLIN | POLLHUP) != 0
    else { return false }
    let FIONREAD: UInt = 0x4004_667F // _IOR('f', 127, int); the macro is not visible to Swift
    var available: Int32 = 0
    return ioctl(STDIN_FILENO, FIONREAD, &available) == 0 && available == 0
}

/// Keeps trying for a few seconds in case the app is still starting.
func connectToApp() -> Int32 {
    let path = socketPath()
    let deadline = Date().addingTimeInterval(connectTimeout())
    while true {
        if let fd = connectOnce(path: path) { return fd }
        if stdinIsClosed() { quit(0) }
        if Date() >= deadline {
            log("Crosspoint is not running (no socket at \(path))")
            quit(1)
        }
        usleep(200_000)
    }
}

// MARK: Browser identity

/// The host is a child of the browser's main process.
func bundleIdentifier(ofProcess pid: Int32) -> String? {
    var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
    guard length > 0 else { return nil }
    let path = String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    var url = URL(fileURLWithPath: path)
    while url.path != "/" && !url.path.isEmpty {
        if url.pathExtension == "app" {
            return Bundle(url: url)?.bundleIdentifier
        }
        let parent = url.deletingLastPathComponent()
        if parent.path == url.path { break }
        url = parent
    }
    return nil
}

func helloLine() -> [UInt8] {
    let browser = getppid()
    let message: [String: Any] = [
        "type": "hello",
        "pid": Int(browser),
        "bundleID": bundleIdentifier(ofProcess: browser) ?? NSNull(),
        "version": protocolVersion,
    ]
    let data = (try? JSONSerialization.data(withJSONObject: message))
        ?? Data("{\"type\":\"hello\",\"pid\":\(browser),\"bundleID\":null,\"version\":\(protocolVersion)}".utf8)
    return Array(data) + [0x0A]
}

// MARK: Relays

/// app -> browser: every JSON line becomes one framed message on stdout.
func relayAppToBrowser(socket fd: Int32) -> Never {
    var pending: [UInt8] = []
    var scanned = 0
    // Inside a line that was too long to deliver: the rest of it, up to its
    // line end, is dropped too. Read on its own it could pass for a message.
    var discarding = false
    var chunk = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
        let received = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if received < 0, errno == EINTR { continue }
        guard received > 0 else { quit(0) } // The app closed the socket.
        pending.append(contentsOf: chunk[0..<received])
        if discarding {
            guard let newline = pending.firstIndex(of: 0x0A) else {
                pending.removeAll(keepingCapacity: true)
                continue
            }
            pending.removeFirst(newline + 1)
            discarding = false
        }

        var start = 0
        while let newline = pending[scanned...].firstIndex(of: 0x0A) {
            let line = Array(pending[start..<newline])
            start = newline + 1
            scanned = start
            forwardToBrowser(line)
        }
        if start > 0 { pending.removeFirst(start) }
        scanned = pending.count
        if pending.count > maxMessageToBrowser {
            // A line this long can never be delivered. Skip what we have
            // of it, and what is still to come.
            pending.removeAll()
            scanned = 0
            discarding = true
        }
    }
}

func forwardToBrowser(_ line: [UInt8]) {
    // Chrome drops the port on anything that is not a JSON value, so only
    // well formed objects pass.
    guard !line.isEmpty, line.count <= maxMessageToBrowser,
          let object = try? JSONSerialization.jsonObject(with: Data(line)),
          object is [String: Any]
    else { return }
    let length = UInt32(line.count)
    let header: [UInt8] = [
        UInt8(length & 0xFF),
        UInt8((length >> 8) & 0xFF),
        UInt8((length >> 16) & 0xFF),
        UInt8((length >> 24) & 0xFF),
    ]
    if !writeFully(STDOUT_FILENO, header + line) { quit(0) } // The browser is gone.
}

/// browser -> app: every framed message becomes one line on the socket.
func relayBrowserToApp(socket fd: Int32) -> Never {
    while true {
        guard let header = readFully(STDIN_FILENO, count: 4) else { quit(0) } // stdin closed.
        let length = Int(header[0]) | Int(header[1]) << 8 | Int(header[2]) << 16 | Int(header[3]) << 24
        guard length <= maxMessageFromBrowser else {
            log("message of \(length) bytes exceeds the limit")
            quit(1)
        }
        guard length > 0 else { continue }
        guard var payload = readFully(STDIN_FILENO, count: length) else { quit(0) }
        // The socket side is line based. Raw line breaks can only be
        // insignificant whitespace in JSON, so a space is equivalent.
        for index in payload.indices where payload[index] == 0x0A || payload[index] == 0x0D {
            payload[index] = 0x20
        }
        payload.append(0x0A)
        if !writeFully(fd, payload) { quit(0) } // The app is gone.
    }
}

// MARK: Main

signal(SIGPIPE, SIG_IGN)

let appSocket = connectToApp()
if !writeFully(appSocket, helloLine()) { quit(0) }

let reader = Thread { relayAppToBrowser(socket: appSocket) }
reader.name = "app-to-browser"
reader.start()

relayBrowserToApp(socket: appSocket)
