import Darwin
import Foundation
import XCTest
@testable import BrowserBridge

/// A fresh directory with a short path (unix socket paths are limited to 103 bytes).
func makeTempDirectory() throws -> URL {
    let name = "cpb-" + String(UUID().uuidString.prefix(8))
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Polls `condition` on the main actor until it holds or the timeout passes.
/// Suspends between checks, so main queue callbacks of the server get to run.
@MainActor
func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return condition()
}

/// Waits until `fd` is readable. False on timeout.
func waitReadable(_ fd: Int32, timeout: TimeInterval) -> Bool {
    var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    while true {
        let result = poll(&descriptor, 1, Int32(max(0, timeout) * 1000))
        if result < 0, errno == EINTR { continue }
        return result > 0
    }
}

/// Reads exactly `count` bytes from a blocking descriptor. nil on timeout or end of file.
func readExactly(_ fd: Int32, count: Int, timeout: TimeInterval = 5) -> [UInt8]? {
    let deadline = Date().addingTimeInterval(timeout)
    var result: [UInt8] = []
    var chunk = [UInt8](repeating: 0, count: 4096)
    while result.count < count {
        guard waitReadable(fd, timeout: deadline.timeIntervalSinceNow) else { return nil }
        let wanted = min(chunk.count, count - result.count)
        let received = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, wanted) }
        if received > 0 {
            result.append(contentsOf: chunk[0..<received])
        } else if received < 0, errno == EINTR {
            continue
        } else {
            return nil
        }
    }
    return result
}

func jsonObject(_ text: String) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
}

/// Plays the role of the native messaging host on the unix socket.
final class FakeClient {
    private(set) var fd: Int32
    private var buffer: [UInt8] = []

    init(path: String) throws {
        guard var address = UnixSocket.address(path: path) else {
            throw POSIXError(.ENAMETOOLONG)
        }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            Darwin.close(descriptor)
            throw POSIXError(code)
        }
        fd = descriptor
    }

    deinit {
        close()
    }

    func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    /// False if the peer no longer accepts data.
    @discardableResult
    func send(bytes: [UInt8]) -> Bool {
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

    @discardableResult
    func send(line: String) -> Bool {
        send(bytes: Array(line.utf8) + [0x0A])
    }

    func sendHello(pid: Int32 = 4242, bundleID: String? = "com.google.Chrome") {
        let bundle = bundleID.map { "\"\($0)\"" } ?? "null"
        send(line: "{\"type\":\"hello\",\"pid\":\(pid),\"bundleID\":\(bundle),\"version\":1}")
    }

    /// The next line from the server. nil on timeout or when the server closed the connection.
    func readLine(timeout: TimeInterval = 5) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = Array(buffer[..<newline])
                buffer.removeFirst(newline + 1)
                return String(decoding: line, as: UTF8.self)
            }
            guard waitReadable(fd, timeout: deadline.timeIntervalSinceNow) else { return nil }
            let received = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if received > 0 {
                buffer.append(contentsOf: chunk[0..<received])
            } else if received < 0, errno == EINTR {
                continue
            } else {
                return nil
            }
        }
    }

    /// The next message of the given type, skipping others.
    func readMessage(type: String, timeout: TimeInterval = 5) -> [String: Any]? {
        let deadline = Date().addingTimeInterval(timeout)
        while let line = readLine(timeout: deadline.timeIntervalSinceNow) {
            if let object = jsonObject(line), object["type"] as? String == type {
                return object
            }
        }
        return nil
    }

    /// True once the server has closed the connection.
    func waitForClose(timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            guard waitReadable(fd, timeout: deadline.timeIntervalSinceNow) else { return false }
            let received = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if received > 0 { continue }
            if received < 0, errno == EINTR { continue }
            return true
        }
    }
}
