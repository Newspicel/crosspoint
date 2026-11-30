import Darwin
import Foundation
import XCTest
@testable import BrowserBridge

/// Thread-safe recorder for callbacks.
private final class CallbackLog: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshots: [[BrowserSession]] = []
    private var offMain = 0

    func record(_ sessions: [BrowserSession], onMainThread: Bool) {
        lock.lock()
        snapshots.append(sessions)
        if !onMainThread { offMain += 1 }
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return snapshots.count
    }

    var last: [BrowserSession]? {
        lock.lock()
        defer { lock.unlock() }
        return snapshots.last
    }

    var callsOffMainThread: Int {
        lock.lock()
        defer { lock.unlock() }
        return offMain
    }
}

@MainActor
final class BrowserBridgeServerTests: XCTestCase {
    private var directory: URL!
    private var socketURL: URL!
    private var server: BrowserBridgeServer!

    override func setUp() async throws {
        directory = try makeTempDirectory()
        socketURL = directory.appendingPathComponent("b.sock")
        server = BrowserBridgeServer(socketURL: socketURL)
    }

    override func tearDown() async throws {
        server?.stop()
        server = nil
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func connect() throws -> FakeClient {
        try FakeClient(path: socketURL.path)
    }

    private static let youtubeTabs = """
    {"type":"tabs","tabs":[{"id":7,"title":"Lofi beats","host":"youtube.com","audible":true,"muted":false,"volume":1,"favIconUrl":"https://www.youtube.com/favicon.ico"},{"id":9,"title":"Podcast","host":"open.spotify.com","audible":false,"muted":true,"volume":0.25}]}
    """

    // MARK: Start / stop

    func testDefaultSocketURL() {
        let url = BrowserBridgeServer.defaultSocketURL
        XCTAssertTrue(url.path.hasSuffix("/Library/Application Support/Crosspoint/bridge.sock"), url.path)
    }

    func testStartCreatesDirectoryAndSocketAndStopRemovesIt() throws {
        let nested = directory.appendingPathComponent("a/b/bridge.sock")
        let nestedServer = BrowserBridgeServer(socketURL: nested)
        try nestedServer.start()

        var info = stat()
        XCTAssertEqual(lstat(nested.path, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFSOCK)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)

        try nestedServer.start() // Second start is a no-op.
        nestedServer.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: nested.path))
        nestedServer.stop() // Second stop is a no-op.
    }

    func testStartReplacesStaleSocketFile() async throws {
        // A socket file nobody listens on, as left behind by a crash.
        let stale = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = try XCTUnwrap(UnixSocket.address(path: socketURL.path))
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(stale, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        close(stale)
        XCTAssertTrue(FileManager.default.fileExists(atPath: socketURL.path))

        try server.start()
        let client = try connect()
        client.sendHello()
        let appeared = await waitUntil { self.server.sessions.count == 1 }
        XCTAssertTrue(appeared)
    }

    func testStartFailsWhileAnotherServerOwnsTheSocket() async throws {
        try server.start()
        let second = BrowserBridgeServer(socketURL: socketURL)
        XCTAssertThrowsError(try second.start()) { error in
            XCTAssertEqual(error as? BrowserBridgeServer.ServerError, .socketInUse(socketURL.path))
        }
        // The first server is untouched.
        let client = try connect()
        client.sendHello()
        let appeared = await waitUntil { self.server.sessions.count == 1 }
        XCTAssertTrue(appeared)
    }

    func testStartRejectsTooLongSocketPath() {
        let long = directory.appendingPathComponent(String(repeating: "x", count: 120) + ".sock")
        let longServer = BrowserBridgeServer(socketURL: long)
        XCTAssertThrowsError(try longServer.start()) { error in
            XCTAssertEqual(error as? BrowserBridgeServer.ServerError, .socketPathTooLong(long.path))
        }
    }

    // MARK: Sessions

    func testHelloAndTabsProduceSession() async throws {
        try server.start()
        let client = try connect()
        client.sendHello(pid: 4242, bundleID: "com.google.Chrome")
        client.send(line: Self.youtubeTabs)

        let ready = await waitUntil { self.server.sessions.first?.tabs.count == 2 }
        XCTAssertTrue(ready)
        XCTAssertEqual(server.sessions.count, 1)
        let session = try XCTUnwrap(server.sessions.first)
        XCTAssertEqual(session.pid, 4242)
        XCTAssertEqual(session.bundleID, "com.google.Chrome")
        XCTAssertEqual(session.tabs, [
            BrowserTab(id: 7, title: "Lofi beats", host: "youtube.com", audible: true, muted: false,
                       volume: 1, favIconURL: "https://www.youtube.com/favicon.ico"),
            BrowserTab(id: 9, title: "Podcast", host: "open.spotify.com", audible: false, muted: true,
                       volume: 0.25, favIconURL: nil),
        ])

        // The server answers the hello so the extension knows the app is there.
        let reply = try XCTUnwrap(client.readMessage(type: "hello"))
        XCTAssertEqual(reply["version"] as? Int, 1)
    }

    func testHelloWithNullBundleIDOfProcessWithoutBundle() async throws {
        try server.start()
        let client = try connect()
        client.sendHello(pid: 1, bundleID: nil) // launchd lives outside any .app
        let ready = await waitUntil { self.server.sessions.count == 1 }
        XCTAssertTrue(ready)
        XCTAssertEqual(server.sessions.first?.pid, 1)
        XCTAssertNil(server.sessions.first?.bundleID)
    }

    func testTabsBeforeHelloAreKeptButNotPublishedUntilHello() async throws {
        try server.start()
        let client = try connect()
        client.send(line: Self.youtubeTabs)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(server.sessions.isEmpty)
        client.sendHello()
        let ready = await waitUntil { self.server.sessions.first?.tabs.count == 2 }
        XCTAssertTrue(ready)
    }

    func testNewSnapshotReplacesTheOldOne() async throws {
        try server.start()
        let client = try connect()
        client.sendHello()
        client.send(line: Self.youtubeTabs)
        let first = await waitUntil { self.server.sessions.first?.tabs.count == 2 }
        XCTAssertTrue(first)
        client.send(line: #"{"type":"tabs","tabs":[]}"#)
        let second = await waitUntil { self.server.sessions.first?.tabs.isEmpty == true }
        XCTAssertTrue(second)
        XCTAssertEqual(server.sessions.count, 1)
    }

    func testTwoClientsAreTwoSessions() async throws {
        try server.start()
        let chrome = try connect()
        chrome.sendHello(pid: 100, bundleID: "com.google.Chrome")
        let firstUp = await waitUntil { self.server.sessions.count == 1 }
        XCTAssertTrue(firstUp)
        let helium = try connect()
        helium.sendHello(pid: 200, bundleID: "net.imput.helium")
        let bothUp = await waitUntil { self.server.sessions.count == 2 }
        XCTAssertTrue(bothUp)
        XCTAssertEqual(server.sessions.map(\.pid), [100, 200])
        XCTAssertNotEqual(server.sessions[0].id, server.sessions[1].id)

        chrome.close()
        let oneLeft = await waitUntil { self.server.sessions.map(\.pid) == [200] }
        XCTAssertTrue(oneLeft)
    }

    func testOnSessionsChangedIsCalledOnTheMainThread() async throws {
        let log = CallbackLog()
        server.onSessionsChanged = { sessions in
            log.record(sessions, onMainThread: Thread.isMainThread)
        }
        try server.start()
        let client = try connect()
        client.sendHello()
        client.send(line: Self.youtubeTabs)
        let ready = await waitUntil { log.last?.first?.tabs.count == 2 }
        XCTAssertTrue(ready)
        XCTAssertEqual(log.last, server.sessions)

        client.close()
        let gone = await waitUntil { log.last?.isEmpty == true }
        XCTAssertTrue(gone)
        XCTAssertEqual(log.callsOffMainThread, 0)
    }

    func testIdenticalSnapshotDoesNotFireAgain() async throws {
        let log = CallbackLog()
        server.onSessionsChanged = { sessions in
            log.record(sessions, onMainThread: Thread.isMainThread)
        }
        try server.start()
        let client = try connect()
        client.sendHello()
        client.send(line: Self.youtubeTabs)
        let ready = await waitUntil { log.last?.first?.tabs.count == 2 }
        XCTAssertTrue(ready)
        let before = log.count
        client.send(line: Self.youtubeTabs)
        client.send(line: #"{"type":"somethingNew","value":1}"#)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(log.count, before)
    }

    // MARK: Commands

    func testSetVolumeAndSetMutedReachTheClient() async throws {
        try server.start()
        let client = try connect()
        client.sendHello()
        client.send(line: Self.youtubeTabs)
        let ready = await waitUntil { self.server.sessions.first?.tabs.count == 2 }
        XCTAssertTrue(ready)
        let session = try XCTUnwrap(server.sessions.first).id

        server.setVolume(0.5, tabID: 7, session: session)
        let volume = try XCTUnwrap(client.readMessage(type: "setTabVolume"))
        XCTAssertEqual(volume.count, 3)
        XCTAssertEqual(volume["tabId"] as? Int, 7)
        XCTAssertEqual(volume["volume"] as? Double, 0.5)

        server.setMuted(true, tabID: 7, session: session)
        let muted = try XCTUnwrap(client.readMessage(type: "setTabMuted"))
        XCTAssertEqual(muted.count, 3)
        XCTAssertEqual(muted["tabId"] as? Int, 7)
        XCTAssertEqual(muted["muted"] as? Bool, true)

        server.setMuted(false, tabID: 9, session: session)
        let unmuted = try XCTUnwrap(client.readMessage(type: "setTabMuted"))
        XCTAssertEqual(unmuted["tabId"] as? Int, 9)
        XCTAssertEqual(unmuted["muted"] as? Bool, false)
    }

    func testCommandLinesHaveTheExactWireFormat() {
        XCTAssertEqual(BridgeProtocol.setTabVolume(tabID: 1, volume: 0.5),
                       #"{"type":"setTabVolume","tabId":1,"volume":0.5}"#)
        XCTAssertEqual(BridgeProtocol.setTabMuted(tabID: 1, muted: true),
                       #"{"type":"setTabMuted","tabId":1,"muted":true}"#)
        // Every value the encoder can produce must be valid JSON.
        for value in [0, 1, 0.1 + 0.2, 1e-7, 1.0 / 3.0] {
            let line = BridgeProtocol.setTabVolume(tabID: 3, volume: value)
            XCTAssertEqual(jsonObject(line)?["volume"] as? Double, value, line)
        }
    }

    func testVolumeIsClampedAndNonFiniteValuesAreDropped() async throws {
        try server.start()
        let client = try connect()
        client.sendHello()
        let ready = await waitUntil { self.server.sessions.count == 1 }
        XCTAssertTrue(ready)
        let session = try XCTUnwrap(server.sessions.first).id

        server.setVolume(.nan, tabID: 1, session: session)
        server.setVolume(.infinity, tabID: 1, session: session)
        server.setVolume(7, tabID: 1, session: session)
        server.setVolume(-3, tabID: 2, session: session)

        let high = try XCTUnwrap(client.readMessage(type: "setTabVolume"))
        XCTAssertEqual(high["tabId"] as? Int, 1)
        XCTAssertEqual(high["volume"] as? Double, 1)
        let low = try XCTUnwrap(client.readMessage(type: "setTabVolume"))
        XCTAssertEqual(low["tabId"] as? Int, 2)
        XCTAssertEqual(low["volume"] as? Double, 0)
    }

    func testCommandsForUnknownSessionGoNowhere() async throws {
        try server.start()
        let client = try connect()
        client.sendHello()
        let ready = await waitUntil { self.server.sessions.count == 1 }
        XCTAssertTrue(ready)
        _ = client.readMessage(type: "hello")

        server.setVolume(0.5, tabID: 7, session: UUID())
        server.setMuted(true, tabID: 7, session: UUID())
        XCTAssertNil(client.readLine(timeout: 0.2))
    }

    func testSetValuesShowUpAtOnceAndOutliveStaleSnapshots() async throws {
        server.pendingWindow = 0.4
        try server.start()
        let client = try connect()
        client.sendHello()
        client.send(line: Self.youtubeTabs)
        let ready = await waitUntil { self.server.sessions.first?.tabs.count == 2 }
        XCTAssertTrue(ready)
        let session = try XCTUnwrap(server.sessions.first).id

        // Visible before the extension answers.
        server.setVolume(0.5, tabID: 7, session: session)
        server.setMuted(true, tabID: 7, session: session)
        let optimistic = await waitUntil {
            self.server.sessions.first?.tabs.first?.volume == 0.5 && self.server.sessions.first?.tabs.first?.muted == true
        }
        XCTAssertTrue(optimistic)

        // A snapshot that was already on its way still carries the old values.
        client.send(line: Self.youtubeTabs)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(server.sessions.first?.tabs.first?.volume, 0.5)
        XCTAssertEqual(server.sessions.first?.tabs.first?.muted, true)

        // Without a confirmation the extension's state wins after the window.
        let reverted = await waitUntil(timeout: 3) {
            self.server.sessions.first?.tabs.first?.volume == 1 && self.server.sessions.first?.tabs.first?.muted == false
        }
        XCTAssertTrue(reverted)
    }

    func testConfirmedValueEndsTheOverride() async throws {
        server.pendingWindow = 30
        try server.start()
        let client = try connect()
        client.sendHello()
        client.send(line: Self.youtubeTabs)
        let ready = await waitUntil { self.server.sessions.first?.tabs.count == 2 }
        XCTAssertTrue(ready)
        let session = try XCTUnwrap(server.sessions.first).id

        server.setVolume(0.5, tabID: 7, session: session)
        let optimistic = await waitUntil { self.server.sessions.first?.tabs.first?.volume == 0.5 }
        XCTAssertTrue(optimistic)

        // The extension confirms 0.5, then the user changes it in the browser.
        client.send(line: #"{"type":"tabs","tabs":[{"id":7,"title":"Lofi beats","host":"youtube.com","audible":true,"muted":false,"volume":0.5}]}"#)
        client.send(line: #"{"type":"tabs","tabs":[{"id":7,"title":"Lofi beats","host":"youtube.com","audible":true,"muted":false,"volume":0.8}]}"#)
        let followed = await waitUntil { self.server.sessions.first?.tabs.first?.volume == 0.8 }
        XCTAssertTrue(followed)
    }

    // MARK: Robustness

    func testMalformedLinesAreIgnored() async throws {
        try server.start()
        let client = try connect()
        client.sendHello()
        let ready = await waitUntil { self.server.sessions.count == 1 }
        XCTAssertTrue(ready)

        client.send(line: "this is not json")
        client.send(line: "{\"type\":\"tabs\",\"tabs\":[")
        client.send(line: "[1,2,3]")
        client.send(line: "42")
        client.send(line: "null")
        client.send(line: "")
        client.send(line: "\r")
        client.send(bytes: [0xFF, 0xFE, 0x00, 0xC3, 0x28, 0x0A]) // invalid UTF-8
        client.send(line: #"{"type":"tabs"}"#)
        client.send(line: #"{"type":"tabs","tabs":"nope"}"#)
        client.send(line: #"{"type":42}"#)
        client.send(line: #"{"type":"hello","pid":"abc"}"#)
        client.send(line: #"{"type":"hello","pid":-5}"#)
        client.send(line: #"{"type":"hello","pid":99999999999999999999}"#)
        client.send(line: #"{"type":"futureMessage","anything":{"nested":[1,2,3]}}"#)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(server.sessions.count, 1)
        XCTAssertEqual(server.sessions.first?.pid, 4242)
        XCTAssertEqual(server.sessions.first?.tabs, [])

        // Bad entries inside a snapshot are skipped, wrong field types fall back to defaults.
        client.send(line: #"{"type":"tabs","tabs":[null,5,"x",{"title":"no id"},{"id":1.5},{"id":true},{"id":3,"title":7,"host":null,"audible":"yes","muted":1,"volume":"loud","favIconUrl":12},{"id":4,"volume":9},{"id":5,"volume":-1},{"id":3,"title":"duplicate"}]}"# + "\r")
        let parsed = await waitUntil { self.server.sessions.first?.tabs.count == 3 }
        XCTAssertTrue(parsed)
        XCTAssertEqual(server.sessions.first?.tabs, [
            BrowserTab(id: 3, title: "", host: "", audible: false, muted: false, volume: 1, favIconURL: nil),
            BrowserTab(id: 4, volume: 1),
            BrowserTab(id: 5, volume: 0),
        ])

        // The connection is still usable in both directions.
        let session = try XCTUnwrap(server.sessions.first).id
        server.setMuted(true, tabID: 3, session: session)
        XCTAssertNotNil(client.readMessage(type: "setTabMuted"))
    }

    func testLinesSplitAcrossWritesAndSeveralLinesInOneWrite() async throws {
        try server.start()
        let client = try connect()
        let hello = Array(#"{"type":"hello","pid":77,"bundleID":"org.chromium.Chromium","version":1}"#.utf8) + [0x0A]
        for byte in hello {
            client.send(bytes: [byte])
        }
        let helloSeen = await waitUntil { self.server.sessions.first?.pid == 77 }
        XCTAssertTrue(helloSeen)

        let first = #"{"type":"tabs","tabs":[{"id":1,"title":"a"}]}"#
        let second = #"{"type":"tabs","tabs":[{"id":2,"title":"b ü 🎧"}]}"#
        let bytes = Array((first + "\n" + second + "\n").utf8)
        let cut = bytes.count - 7 // two bytes into the four-byte emoji
        client.send(bytes: Array(bytes[..<cut]))
        try await Task.sleep(nanoseconds: 50_000_000)
        client.send(bytes: Array(bytes[cut...]))
        let done = await waitUntil { self.server.sessions.first?.tabs.first?.id == 2 }
        XCTAssertTrue(done)
        XCTAssertEqual(server.sessions.first?.tabs.first?.title, "b ü 🎧")
    }

    func testDisconnectRemovesSession() async throws {
        try server.start()
        let client = try connect()
        client.sendHello()
        client.send(line: Self.youtubeTabs)
        let ready = await waitUntil { self.server.sessions.first?.tabs.count == 2 }
        XCTAssertTrue(ready)
        client.close()
        let gone = await waitUntil { self.server.sessions.isEmpty }
        XCTAssertTrue(gone)
    }

    func testDisconnectInTheMiddleOfALine() async throws {
        try server.start()
        let client = try connect()
        client.sendHello()
        let ready = await waitUntil { self.server.sessions.count == 1 }
        XCTAssertTrue(ready)
        client.send(bytes: Array(#"{"type":"tabs","tabs":[{"id":1,"title":"half a mess"#.utf8))
        client.close()
        let gone = await waitUntil { self.server.sessions.isEmpty }
        XCTAssertTrue(gone)

        // A client that never said hello and leaves mid-line is harmless too.
        let silent = try connect()
        silent.send(bytes: Array("{\"type\":\"hel".utf8))
        silent.close()

        let next = try connect()
        next.sendHello(pid: 5)
        let back = await waitUntil { self.server.sessions.map(\.pid) == [5] }
        XCTAssertTrue(back)
    }

    func testManyReconnects() async throws {
        try server.start()

        // Bursts of clients that come and go together.
        for burst in 0..<10 {
            let clients = try (0..<20).map { index -> FakeClient in
                let client = try connect()
                client.sendHello(pid: Int32(burst * 100 + index + 1))
                if index % 3 == 0 { client.send(line: Self.youtubeTabs) }
                return client
            }
            let allUp = await waitUntil { self.server.sessions.count == 20 }
            XCTAssertTrue(allUp, "burst \(burst)")
            for (index, client) in clients.enumerated() {
                if index % 5 == 0 { client.send(bytes: Array("{\"type\":".utf8)) }
                client.close()
            }
            let allDown = await waitUntil { self.server.sessions.isEmpty }
            XCTAssertTrue(allDown, "burst \(burst)")
        }

        // Clients that leave before the server has even looked at them.
        for round in 1...25 {
            let client = try connect()
            client.sendHello(pid: Int32(round))
            client.close()
        }
        let last = try connect()
        last.sendHello(pid: 9999)
        let settled = await waitUntil { self.server.sessions.map(\.pid) == [9999] }
        XCTAssertTrue(settled)
        last.close()

        // One at a time.
        for round in 1...30 {
            let client = try connect()
            client.sendHello(pid: Int32(1000 + round))
            let up = await waitUntil { self.server.sessions.map(\.pid) == [Int32(1000 + round)] }
            XCTAssertTrue(up, "round \(round)")
            client.close()
            let down = await waitUntil { self.server.sessions.isEmpty }
            XCTAssertTrue(down, "round \(round)")
        }
    }

    func testConnectionsBeyondTheLimitAreRefusedAndTheRestKeepWorking() async throws {
        server.maxConnections = 3
        try server.start()
        let clients = try (1...3).map { pid -> FakeClient in
            let client = try connect()
            client.sendHello(pid: Int32(pid))
            return client
        }
        let full = await waitUntil { self.server.sessions.count == 3 }
        XCTAssertTrue(full)

        let extra = try connect()
        extra.sendHello(pid: 4)
        XCTAssertTrue(extra.waitForClose())
        XCTAssertEqual(server.sessions.map(\.pid), [1, 2, 3])

        clients[0].close()
        let freed = await waitUntil { self.server.sessions.map(\.pid) == [2, 3] }
        XCTAssertTrue(freed)
        let replacement = try connect()
        replacement.sendHello(pid: 5)
        let accepted = await waitUntil { self.server.sessions.map(\.pid) == [2, 3, 5] }
        XCTAssertTrue(accepted)
    }

    func testOversizedLineDropsOnlyThatClient() async throws {
        server.maxLineLength = 64 * 1024
        try server.start()
        let good = try connect()
        good.sendHello(pid: 1)
        let bad = try connect()
        bad.sendHello(pid: 2)
        let both = await waitUntil { self.server.sessions.count == 2 }
        XCTAssertTrue(both)

        let junk = [UInt8](repeating: 0x61, count: 32 * 1024)
        for _ in 0..<8 where bad.send(bytes: junk) {}
        XCTAssertTrue(bad.waitForClose())
        let dropped = await waitUntil { self.server.sessions.map(\.pid) == [1] }
        XCTAssertTrue(dropped)
    }

    func testClientThatNeverReadsIsDroppedWithoutBlockingTheServer() async throws {
        server.maxOutboundBytes = 16 * 1024
        try server.start()
        let deaf = try connect()
        deaf.sendHello(pid: 1)
        let listening = try connect()
        listening.sendHello(pid: 2)
        let both = await waitUntil { self.server.sessions.count == 2 }
        XCTAssertTrue(both)
        let deafID = try XCTUnwrap(server.sessions.first { $0.pid == 1 }).id
        let listeningID = try XCTUnwrap(server.sessions.first { $0.pid == 2 }).id

        for index in 0..<20_000 {
            server.setVolume(Double(index % 100) / 100, tabID: index, session: deafID)
        }
        let dropped = await waitUntil(timeout: 10) { self.server.sessions.map(\.pid) == [2] }
        XCTAssertTrue(dropped)

        server.setMuted(true, tabID: 1, session: listeningID)
        XCTAssertNotNil(listening.readMessage(type: "setTabMuted"))
    }

    func testStopDisconnectsClientsAndClearsSessions() async throws {
        let log = CallbackLog()
        server.onSessionsChanged = { sessions in
            log.record(sessions, onMainThread: Thread.isMainThread)
        }
        try server.start()
        let client = try connect()
        client.sendHello()
        let ready = await waitUntil { self.server.sessions.count == 1 }
        XCTAssertTrue(ready)

        server.stop()
        XCTAssertTrue(client.waitForClose())
        let cleared = await waitUntil { self.server.sessions.isEmpty && log.last?.isEmpty == true }
        XCTAssertTrue(cleared)
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketURL.path))
        XCTAssertThrowsError(try connect())

        // The same instance can be started again.
        try server.start()
        let again = try connect()
        again.sendHello(pid: 8)
        let back = await waitUntil { self.server.sessions.map(\.pid) == [8] }
        XCTAssertTrue(back)
    }

    func testReleasingTheServerClosesTheSocket() async throws {
        try server.start()
        let client = try connect()
        client.sendHello()
        let ready = await waitUntil { self.server.sessions.count == 1 }
        XCTAssertTrue(ready)
        server = nil
        XCTAssertTrue(client.waitForClose())
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketURL.path))
    }
}
