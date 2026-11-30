import Darwin
import Foundation
import XCTest
@testable import BrowserBridge

/// Runs the real `CrosspointBridge` executable between pipes (the browser
/// side) and a `BrowserBridgeServer` (the app side).
@MainActor
final class HostEndToEndTests: XCTestCase {
    private var directory: URL!
    private var socketURL: URL!
    private var server: BrowserBridgeServer!
    private var hosts: [Host] = []

    override func setUp() async throws {
        directory = try makeTempDirectory()
        socketURL = directory.appendingPathComponent("b.sock")
        server = BrowserBridgeServer(socketURL: socketURL)
    }

    override func tearDown() async throws {
        for host in hosts { host.kill() }
        hosts = []
        server?.stop()
        server = nil
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    /// The executable is built into the same directory as the test bundle.
    private func hostExecutable() throws -> URL {
        var candidates: [URL] = []
        if let override = ProcessInfo.processInfo.environment["CROSSPOINT_BRIDGE_EXECUTABLE"] {
            candidates.append(URL(fileURLWithPath: override))
        }
        candidates.append(Bundle(for: HostEndToEndTests.self).bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent("CrosspointBridge"))
        for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate.path) {
            return candidate
        }
        throw XCTSkip("CrosspointBridge executable not built (looked at \(candidates.map(\.path)))")
    }

    /// One running host with the pipes a browser would hold.
    private final class Host {
        let process = Process()
        let stdin = Pipe()
        let stdout = Pipe()

        /// `launcher` is a program that starts the command it is given as its
        /// child and waits for it, the way a browser's main process does.
        init(executable: URL, socketPath: String, connectTimeout: String?, launcher: URL? = nil) throws {
            // Chrome passes the calling extension's origin as the first argument.
            let origin = "chrome-extension://\(NativeHostInstaller.extensionID)/"
            if let launcher {
                process.executableURL = launcher
                process.arguments = [executable.path, origin]
            } else {
                process.executableURL = executable
                process.arguments = [origin]
            }
            var environment = ProcessInfo.processInfo.environment
            environment["CROSSPOINT_BRIDGE_SOCKET"] = socketPath
            environment["CROSSPOINT_BRIDGE_CONNECT_TIMEOUT"] = connectTimeout
            process.environment = environment
            process.standardInput = stdin
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            try process.run()
        }

        /// Chrome's framing: 4-byte little-endian length, then JSON.
        func send(_ json: String) {
            let payload = Array(json.utf8)
            let length = UInt32(payload.count)
            let header = [UInt8(length & 0xFF), UInt8((length >> 8) & 0xFF), UInt8((length >> 16) & 0xFF), UInt8(length >> 24)]
            stdin.fileHandleForWriting.write(Data(header + payload))
        }

        func closeStdin() {
            try? stdin.fileHandleForWriting.close()
        }

        /// The next framed message from the host's stdout.
        func receive(timeout: TimeInterval = 5) -> [String: Any]? {
            let fd = stdout.fileHandleForReading.fileDescriptor
            guard let header = readExactly(fd, count: 4, timeout: timeout) else { return nil }
            let length = Int(header[0]) | Int(header[1]) << 8 | Int(header[2]) << 16 | Int(header[3]) << 24
            guard length > 0, length <= 1024 * 1024,
                  let payload = readExactly(fd, count: length, timeout: timeout)
            else { return nil }
            return (try? JSONSerialization.jsonObject(with: Data(payload))) as? [String: Any]
        }

        func receive(type: String, timeout: TimeInterval = 5) -> [String: Any]? {
            let deadline = Date().addingTimeInterval(timeout)
            while let message = receive(timeout: deadline.timeIntervalSinceNow) {
                if message["type"] as? String == type { return message }
            }
            return nil
        }

        func kill() {
            if process.isRunning { process.terminate() }
        }
    }

    private func launchHost(connectTimeout: String? = nil, socketPath: String? = nil, launcher: URL? = nil) throws -> Host {
        let host = try Host(
            executable: hostExecutable(),
            socketPath: socketPath ?? socketURL.path,
            connectTimeout: connectTimeout,
            launcher: launcher
        )
        hosts.append(host)
        return host
    }

    private func waitForExit(_ host: Host, timeout: TimeInterval = 5) async -> Bool {
        await waitUntil(timeout: timeout) { !host.process.isRunning }
    }

    private static let tabsMessage = """
    {"type":"tabs","tabs":[{"id":11,"title":"Mixtape – \\"Side A\\"\\nlive","host":"soundcloud.com","audible":true,"muted":false,"volume":0.8,"favIconUrl":"https://a-v2.sndcdn.com/assets/images/sc-icons/favicon.ico"}]}
    """

    func testRelaysBothWaysAndExitsWhenStdinCloses() async throws {
        try server.start()
        let host = try launchHost()

        // hello carries the pid of the host's parent, which is this test process.
        let connected = await waitUntil { self.server.sessions.count == 1 }
        XCTAssertTrue(connected)
        XCTAssertEqual(server.sessions.first?.pid, getpid())
        XCTAssertEqual(server.sessions.first?.bundleID, ProcessBundle.bundleID(pid: getpid()))

        // browser -> app
        host.send(Self.tabsMessage)
        let listed = await waitUntil { self.server.sessions.first?.tabs.count == 1 }
        XCTAssertTrue(listed)
        XCTAssertEqual(server.sessions.first?.tabs, [
            BrowserTab(id: 11, title: "Mixtape – \"Side A\"\nlive", host: "soundcloud.com", audible: true,
                       muted: false, volume: 0.8,
                       favIconURL: "https://a-v2.sndcdn.com/assets/images/sc-icons/favicon.ico"),
        ])

        // app -> browser
        let session = try XCTUnwrap(server.sessions.first).id
        server.setVolume(0.5, tabID: 11, session: session)
        let volume = try XCTUnwrap(host.receive(type: "setTabVolume"))
        XCTAssertEqual(volume["tabId"] as? Int, 11)
        XCTAssertEqual(volume["volume"] as? Double, 0.5)

        server.setMuted(true, tabID: 11, session: session)
        let muted = try XCTUnwrap(host.receive(type: "setTabMuted"))
        XCTAssertEqual(muted["tabId"] as? Int, 11)
        XCTAssertEqual(muted["muted"] as? Bool, true)

        // The browser going away ends the host and the session.
        host.closeStdin()
        let exited = await waitForExit(host)
        XCTAssertTrue(exited)
        XCTAssertEqual(host.process.terminationStatus, 0)
        let gone = await waitUntil { self.server.sessions.isEmpty }
        XCTAssertTrue(gone)
    }

    /// A stand-in browser: an app bundle whose main executable starts the
    /// host as a child. The hello must name that process and its bundle.
    func testHelloCarriesPidAndBundleIDOfTheParentApp() async throws {
        let app = directory.appendingPathComponent("Fake Browser.app", isDirectory: true)
        let executable = app.appendingPathComponent("Contents/MacOS/Fake Browser")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": "test.crosspoint.fake-browser",
            "CFBundleExecutable": "Fake Browser",
            "CFBundlePackageType": "APPL",
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        try buildLauncher(at: executable)

        try server.start()
        let host = try launchHost(launcher: executable)
        let connected = await waitUntil { self.server.sessions.count == 1 }
        XCTAssertTrue(connected)
        XCTAssertEqual(server.sessions.first?.pid, host.process.processIdentifier)
        XCTAssertEqual(server.sessions.first?.bundleID, "test.crosspoint.fake-browser")

        host.send(Self.tabsMessage)
        let listed = await waitUntil { self.server.sessions.first?.tabs.count == 1 }
        XCTAssertTrue(listed)
        host.closeStdin()
        let exited = await waitForExit(host)
        XCTAssertTrue(exited)
        XCTAssertEqual(host.process.terminationStatus, 0)
    }

    /// Compiles a minimal parent process: it spawns its arguments as a child
    /// with the same stdin and stdout and exits with the child's status.
    private func buildLauncher(at output: URL) throws {
        let compiler = URL(fileURLWithPath: "/usr/bin/cc")
        guard FileManager.default.isExecutableFile(atPath: compiler.path) else {
            throw XCTSkip("no C compiler to build the stand-in browser")
        }
        let source = directory.appendingPathComponent("launcher.c")
        try Data("""
        #include <spawn.h>
        #include <sys/wait.h>
        extern char **environ;
        int main(int argc, char **argv) {
            pid_t child;
            int status = 0;
            if (argc < 2 || posix_spawn(&child, argv[1], 0, 0, argv + 1, environ) != 0) return 127;
            if (waitpid(child, &status, 0) < 0) return 126;
            return WIFEXITED(status) ? WEXITSTATUS(status) : 125;
        }
        """.utf8).write(to: source)
        let build = Process()
        build.executableURL = compiler
        build.arguments = [source.path, "-o", output.path]
        build.standardOutput = FileHandle.nullDevice
        build.standardError = FileHandle.nullDevice
        try build.run()
        build.waitUntilExit()
        guard build.terminationStatus == 0 else {
            throw XCTSkip("the stand-in browser could not be compiled")
        }
    }

    func testPrettyPrintedMessageWithLineBreaksStaysOneLine() async throws {
        try server.start()
        let host = try launchHost()
        host.send("{\n  \"type\": \"tabs\",\r\n  \"tabs\": [\n    {\"id\": 3, \"title\": \"multi\"}\n  ]\n}")
        host.send(#"{"type":"unknownFromExtension"}"#)
        host.send("")
        host.send(#"{"type":"tabs","tabs":[{"id":3,"title":"multi"},{"id":4,"title":"second"}]}"#)
        let listed = await waitUntil { self.server.sessions.first?.tabs.map(\.id) == [3, 4] }
        XCTAssertTrue(listed)
    }

    func testManyMessagesInBothDirections() async throws {
        try server.start()
        let host = try launchHost()
        let connected = await waitUntil { self.server.sessions.count == 1 }
        XCTAssertTrue(connected)
        let session = try XCTUnwrap(server.sessions.first).id

        for index in 1...300 {
            host.send(#"{"type":"tabs","tabs":[{"id":\#(index),"title":"tab \#(index)","audible":true}]}"#)
        }
        let caughtUp = await waitUntil { self.server.sessions.first?.tabs.first?.id == 300 }
        XCTAssertTrue(caughtUp)

        for index in 1...300 {
            server.setVolume(Double(index) / 300, tabID: index, session: session)
        }
        for index in 1...300 {
            let message = try XCTUnwrap(host.receive(type: "setTabVolume"), "message \(index)")
            XCTAssertEqual(message["tabId"] as? Int, index)
        }
    }

    func testHostWaitsForAnAppThatStartsLate() async throws {
        let host = try launchHost()
        host.send(Self.tabsMessage) // Sent before the app exists; must not be lost.
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertTrue(host.process.isRunning)

        try server.start()
        let listed = await waitUntil { self.server.sessions.first?.tabs.count == 1 }
        XCTAssertTrue(listed)
    }

    func testHostGivesUpWithFailureWhenTheAppIsNotRunning() async throws {
        let host = try launchHost(connectTimeout: "0.5")
        let exited = await waitForExit(host)
        XCTAssertTrue(exited)
        XCTAssertEqual(host.process.terminationStatus, 1)
    }

    func testHostStopsWaitingWhenTheBrowserGoesAway() async throws {
        let host = try launchHost(connectTimeout: "60")
        try await Task.sleep(nanoseconds: 300_000_000)
        host.closeStdin()
        let exited = await waitForExit(host)
        XCTAssertTrue(exited)
        XCTAssertEqual(host.process.terminationStatus, 0)
    }

    func testHostExitsWhenTheAppGoesAway() async throws {
        try server.start()
        let host = try launchHost()
        let connected = await waitUntil { self.server.sessions.count == 1 }
        XCTAssertTrue(connected)

        server.stop()
        let exited = await waitForExit(host)
        XCTAssertTrue(exited)
        // The browser sees the port close: end of file on the host's stdout.
        XCTAssertNil(host.receive(type: "setTabVolume", timeout: 2))
    }

    func testTheRestOfAnOversizedLineIsNotTakenForAMessage() async throws {
        // A raw socket server standing in for a misbehaving app.
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(listener) }
        var address = try XCTUnwrap(UnixSocket.address(path: socketURL.path))
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(listener, 1), 0)

        let host = try launchHost()
        guard waitReadable(listener, timeout: 5) else { return XCTFail("the host did not connect") }
        let peer = accept(listener, nil, nil)
        XCTAssertGreaterThanOrEqual(peer, 0)
        defer { close(peer) }

        func send(_ bytes: [UInt8]) {
            var sent = 0
            while sent < bytes.count {
                let count = bytes[sent...].withUnsafeBytes { write(peer, $0.baseAddress, $0.count) }
                guard count > 0 else { return XCTFail("write failed: \(errno)") }
                sent += count
            }
        }
        // More than the host passes on as one message, and no line end yet.
        send([UInt8](repeating: UInt8(ascii: "x"), count: 1024 * 1024 + 4096))
        try await Task.sleep(nanoseconds: 400_000_000)   // the host has read it and given up on it
        // The same line goes on, and happens to end in something that reads like a message.
        send(Array(#"{"type":"setTabVolume","tabId":1,"volume":0.25}"#.utf8) + [0x0A])
        send(Array(#"{"type":"setTabMuted","tabId":2,"muted":false}"#.utf8) + [0x0A])

        let first = try XCTUnwrap(host.receive())
        XCTAssertEqual(first["type"] as? String, "setTabMuted")
    }

    func testInvalidLinesFromTheAppNeverReachTheBrowser() async throws {
        // A raw socket server standing in for a misbehaving app.
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(listener) }
        var address = try XCTUnwrap(UnixSocket.address(path: socketURL.path))
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(listener, 1), 0)

        let host = try launchHost()
        // Without a connection `accept` would wait for ever, and the test with it.
        guard waitReadable(listener, timeout: 5) else { return XCTFail("the host did not connect") }
        let peer = accept(listener, nil, nil)
        XCTAssertGreaterThanOrEqual(peer, 0)
        defer { close(peer) }

        let lines = "garbage\n\n[1,2]\n\"text\"\n{\"type\":\"setTabVolume\",\"tabId\":1,\"volume\":0.25}\n{broken\n{\"type\":\"setTabMuted\",\"tabId\":2,\"muted\":false}\n"
        let bytes = Array(lines.utf8)
        XCTAssertEqual(bytes.withUnsafeBytes { write(peer, $0.baseAddress, $0.count) }, bytes.count)

        let first = try XCTUnwrap(host.receive())
        XCTAssertEqual(first["type"] as? String, "setTabVolume")
        XCTAssertEqual(first["volume"] as? Double, 0.25)
        let second = try XCTUnwrap(host.receive())
        XCTAssertEqual(second["type"] as? String, "setTabMuted")

        // The host's own first line is the hello.
        let hello = try XCTUnwrap(readHelloLine(from: peer))
        XCTAssertEqual(hello["type"] as? String, "hello")
        XCTAssertEqual(hello["pid"] as? Int, Int(getpid()))
        XCTAssertEqual(hello["version"] as? Int, 1)
        XCTAssertTrue(hello.keys.contains("bundleID"))
    }

    private func readHelloLine(from fd: Int32) -> [String: Any]? {
        var line: [UInt8] = []
        while line.count < 4096 {
            guard let byte = readExactly(fd, count: 1, timeout: 5)?.first else { return nil }
            if byte == 0x0A { break }
            line.append(byte)
        }
        return (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any]
    }
}
