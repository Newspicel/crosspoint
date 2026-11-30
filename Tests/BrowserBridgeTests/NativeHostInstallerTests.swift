import CryptoKit
import Foundation
import XCTest
@testable import BrowserBridge

final class NativeHostInstallerTests: XCTestCase {
    private var root: URL!
    private var host: URL!

    override func setUpWithError() throws {
        root = try makeTempDirectory()
        // A stand-in for the bridge executable.
        host = root.appendingPathComponent("bin/CrosspointBridge")
        try FileManager.default.createDirectory(at: host.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: host)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: host.path)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    /// The fake `~/Library/Application Support`.
    private var support: URL { root.appendingPathComponent("Application Support", isDirectory: true) }

    private func makeProfile(_ relativePath: String) throws {
        try FileManager.default.createDirectory(
            at: support.appendingPathComponent(relativePath, isDirectory: true),
            withIntermediateDirectories: true
        )
    }

    private func manifestURL(_ relativePath: String) -> URL {
        support
            .appendingPathComponent(relativePath, isDirectory: true)
            .appendingPathComponent("NativeMessagingHosts/app.crosspoint.bridge.json")
    }

    // MARK: Bundle lookup (used for the browser's bundle id)

    func testBundleIDIsReadFromTheEnclosingApp() throws {
        func makeApp(_ url: URL, id: String) throws {
            try FileManager.default.createDirectory(at: url.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
            let plist: [String: Any] = ["CFBundleIdentifier": id, "CFBundlePackageType": "APPL"]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: url.appendingPathComponent("Contents/Info.plist"))
        }
        let app = root.appendingPathComponent("Some Browser.app", isDirectory: true)
        let helper = app.appendingPathComponent("Contents/Frameworks/Some Browser Helper.app", isDirectory: true)
        try makeApp(app, id: "com.example.browser")
        try makeApp(helper, id: "com.example.browser.helper")

        XCTAssertEqual(ProcessBundle.bundleID(executablePath: app.path + "/Contents/MacOS/Some Browser"), "com.example.browser")
        XCTAssertEqual(ProcessBundle.bundleID(executablePath: helper.path + "/Contents/MacOS/Some Browser Helper"), "com.example.browser.helper")
        XCTAssertNil(ProcessBundle.bundleID(executablePath: "/usr/bin/true"))
        XCTAssertNil(ProcessBundle.bundleID(executablePath: root.path + "/Missing.app/Contents/MacOS/Missing"))
        XCTAssertNil(ProcessBundle.bundleID(pid: 0))
        XCTAssertNil(ProcessBundle.bundleID(pid: -1))
        XCTAssertNotNil(ProcessBundle.executablePath(pid: getpid()))
    }

    func testConstants() {
        XCTAssertEqual(NativeHostInstaller.hostName, "app.crosspoint.bridge")
        let id = NativeHostInstaller.extensionID
        XCTAssertEqual(id.count, 32)
        XCTAssertTrue(id.allSatisfy { ("a"..."p").contains($0) }, id)
    }

    /// The hard-coded id must be the one Chromium derives from the manifest key.
    func testExtensionIDMatchesTheKeyInTheExtensionManifest() throws {
        let manifest = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // BrowserBridgeTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // package root
            .appendingPathComponent("Extension/manifest.json")
        guard FileManager.default.fileExists(atPath: manifest.path) else {
            throw XCTSkip("Extension/manifest.json not found next to the sources")
        }
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any]
        let key = try XCTUnwrap(object?["key"] as? String)
        let der = try XCTUnwrap(Data(base64Encoded: key))
        let alphabet = Array("abcdefghijklmnop")
        let id = String(SHA256.hash(data: der).prefix(16).flatMap { byte in
            [alphabet[Int(byte >> 4)], alphabet[Int(byte & 0x0F)]]
        })
        XCTAssertEqual(NativeHostInstaller.extensionID, id)
    }

    func testDetectsOnlyBrowsersWhoseProfileDirectoryExists() throws {
        XCTAssertEqual(NativeHostInstaller.detectedBrowsers(applicationSupport: support), [])

        try makeProfile("Google/Chrome")
        try makeProfile("net.imput.helium")
        try makeProfile("Arc/User Data")
        try makeProfile("Arc/Not A Profile Root")
        // A file is not a profile directory.
        try makeProfile("BraveSoftware")
        try Data().write(to: support.appendingPathComponent("BraveSoftware/Brave-Browser"))

        let browsers = NativeHostInstaller.detectedBrowsers(applicationSupport: support)
        XCTAssertEqual(browsers.map(\.name), ["Google Chrome", "Helium", "Arc"])
        XCTAssertEqual(browsers.map(\.id), browsers.map(\.name))
        XCTAssertEqual(browsers.map(\.isInstalled), [false, false, false])
        XCTAssertEqual(
            browsers.map(\.manifestDirectory.standardizedFileURL.path),
            ["Google/Chrome", "net.imput.helium", "Arc/User Data"].map {
                support.appendingPathComponent($0).appendingPathComponent("NativeMessagingHosts").standardizedFileURL.path
            }
        )
    }

    func testLeftoverProfilesOfRemovedBrowsersAreIgnored() throws {
        try makeProfile("Google/Chrome")
        try makeProfile("net.imput.helium")
        try makeProfile("Vivaldi")   // the app is gone, its profile folder is not

        let installed: Set<String> = ["com.google.Chrome", "net.imput.helium", "com.brave.Browser"]
        let browsers = NativeHostInstaller.detectedBrowsers(applicationSupport: support,
                                                            isInstalled: installed.contains)
        // Brave is installed but has never been started, so it has no profile yet.
        XCTAssertEqual(browsers.map(\.name), ["Google Chrome", "Helium"])

        // Setting up only touches the browsers that are listed.
        let written = try NativeHostInstaller.install(hostExecutable: URL(fileURLWithPath: "/bin/ls"),
                                                      applicationSupport: support, isInstalled: installed.contains)
        XCTAssertEqual(written.map(\.name), ["Google Chrome", "Helium"])
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: support.appendingPathComponent("Vivaldi/NativeMessagingHosts").path))
    }

    func testEveryKnownBrowserHasADistinctBundleIdentifier() {
        let ids = NativeHostInstaller.knownBrowsers.map(\.bundleID)
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertFalse(ids.contains(""))
    }

    func testEveryKnownBrowserIsDetected() throws {
        let roots = [
            "Google/Chrome", "Google/Chrome Beta", "Google/Chrome Canary", "Chromium", "net.imput.helium",
            "BraveSoftware/Brave-Browser", "Microsoft Edge", "Vivaldi", "Arc/User Data", "com.operasoftware.Opera",
        ]
        XCTAssertEqual(NativeHostInstaller.knownBrowsers.map(\.profileRoot), roots)
        for path in roots { try makeProfile(path) }
        let browsers = NativeHostInstaller.detectedBrowsers(applicationSupport: support)
        XCTAssertEqual(browsers.count, roots.count)
        XCTAssertEqual(Set(browsers.map(\.name)).count, roots.count)
    }

    func testInstallWritesTheManifestIntoEveryDetectedBrowser() throws {
        try makeProfile("Google/Chrome")
        try makeProfile("net.imput.helium")
        // Chrome already has other hosts; they must be left alone.
        let other = support.appendingPathComponent("Google/Chrome/NativeMessagingHosts/com.example.other.json")
        try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: other)

        let installed = try NativeHostInstaller.install(hostExecutable: host, applicationSupport: support)
        XCTAssertEqual(installed.map(\.name), ["Google Chrome", "Helium"])
        XCTAssertEqual(installed.map(\.isInstalled), [true, true])
        XCTAssertEqual(NativeHostInstaller.detectedBrowsers(applicationSupport: support), installed)

        for path in ["Google/Chrome", "net.imput.helium"] {
            let data = try Data(contentsOf: manifestURL(path))
            let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(manifest.keys), ["name", "description", "path", "type", "allowed_origins"])
            XCTAssertEqual(manifest["name"] as? String, "app.crosspoint.bridge")
            XCTAssertEqual(manifest["type"] as? String, "stdio")
            XCTAssertEqual(manifest["path"] as? String, host.standardizedFileURL.path)
            XCTAssertEqual(manifest["allowed_origins"] as? [String],
                           ["chrome-extension://\(NativeHostInstaller.extensionID)/"])
            XCTAssertFalse((manifest["description"] as? String ?? "").isEmpty)
            // Chrome needs the path as written, not with escaped slashes.
            XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("\"\(host.standardizedFileURL.path)\""))
        }
        XCTAssertEqual(try Data(contentsOf: other), Data("{}".utf8))
        // Nothing is created for browsers that are not there.
        XCTAssertFalse(FileManager.default.fileExists(atPath: support.appendingPathComponent("Chromium").path))
    }

    func testInstallAgainUpdatesThePath() throws {
        try makeProfile("Vivaldi")
        try NativeHostInstaller.install(hostExecutable: host, applicationSupport: support)

        let moved = root.appendingPathComponent("bin/Moved Bridge")
        try FileManager.default.copyItem(at: host, to: moved)
        let installed = try NativeHostInstaller.install(hostExecutable: moved, applicationSupport: support)
        XCTAssertEqual(installed.map(\.isInstalled), [true])
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL("Vivaldi"))) as? [String: Any]
        XCTAssertEqual(manifest?["path"] as? String, moved.standardizedFileURL.path)
    }

    func testIsInstalledIsFalseWhenTheExecutableIsGoneOrTheManifestIsForeign() throws {
        try makeProfile("Chromium")
        try NativeHostInstaller.install(hostExecutable: host, applicationSupport: support)
        XCTAssertEqual(NativeHostInstaller.detectedBrowsers(applicationSupport: support).map(\.isInstalled), [true])

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: host.path)
        XCTAssertEqual(NativeHostInstaller.detectedBrowsers(applicationSupport: support).map(\.isInstalled), [false])

        try FileManager.default.removeItem(at: host)
        XCTAssertEqual(NativeHostInstaller.detectedBrowsers(applicationSupport: support).map(\.isInstalled), [false])

        let origin = "chrome-extension://\(NativeHostInstaller.extensionID)/"
        for broken in ["", "not json", "[]", #"{"name":"someone.else","path":"/bin/sh"}"#, #"{"name":"app.crosspoint.bridge","path":"relative/sh"}"#, #"{"name":"app.crosspoint.bridge","path":"/bin"}"#,
                       // The browser would not start the host for our extension with any of these.
                       #"{"name":"app.crosspoint.bridge","path":"/bin/sh"}"#,
                       #"{"name":"app.crosspoint.bridge","path":"/bin/sh","type":"stdio","allowed_origins":["chrome-extension://someoneelse/"]}"#,
                       #"{"name":"app.crosspoint.bridge","path":"/bin/sh","type":"pipe","allowed_origins":[""# + origin + #""]}"#] {
            try Data(broken.utf8).write(to: manifestURL("Chromium"))
            XCTAssertEqual(NativeHostInstaller.detectedBrowsers(applicationSupport: support).map(\.isInstalled), [false], broken)
        }
        let working = #"{"name":"app.crosspoint.bridge","path":"/bin/sh","type":"stdio","allowed_origins":[""# + origin + #""]}"#
        try Data(working.utf8).write(to: manifestURL("Chromium"))
        XCTAssertEqual(NativeHostInstaller.detectedBrowsers(applicationSupport: support).map(\.isInstalled), [true])
    }

    func testInstallFailsForMissingExecutable() throws {
        try makeProfile("Google/Chrome")
        let missing = root.appendingPathComponent("bin/nope")
        XCTAssertThrowsError(try NativeHostInstaller.install(hostExecutable: missing, applicationSupport: support)) { error in
            XCTAssertEqual(error as? NativeHostInstaller.InstallError, .hostExecutableMissing(missing.standardizedFileURL.path))
        }
        // A directory is not an executable either.
        XCTAssertThrowsError(try NativeHostInstaller.install(hostExecutable: root, applicationSupport: support))
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL("Google/Chrome").path))
    }

    func testInstallReportsBrowsersItCouldNotWriteToAndStillDoesTheOthers() throws {
        try makeProfile("Google/Chrome")
        try makeProfile("Vivaldi")
        // A file where the directory should be makes the write fail.
        try Data().write(to: support.appendingPathComponent("Google/Chrome/NativeMessagingHosts"))

        XCTAssertThrowsError(try NativeHostInstaller.install(hostExecutable: host, applicationSupport: support)) { error in
            guard case .failed(let failures)? = error as? NativeHostInstaller.InstallError else {
                return XCTFail("unexpected error \(error)")
            }
            XCTAssertEqual(failures.map(\.browser), ["Google Chrome"])
        }
        XCTAssertTrue(NativeHostInstaller.manifestIsValid(at: manifestURL("Vivaldi")))
    }

    func testUninstallRemovesOnlyOurManifest() throws {
        try makeProfile("Google/Chrome")
        try makeProfile("com.operasoftware.Opera")
        try NativeHostInstaller.install(hostExecutable: host, applicationSupport: support)
        let other = support.appendingPathComponent("Google/Chrome/NativeMessagingHosts/com.example.other.json")
        try Data("{}".utf8).write(to: other)

        try NativeHostInstaller.uninstall(applicationSupport: support)
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL("Google/Chrome").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL("com.operasoftware.Opera").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        XCTAssertEqual(NativeHostInstaller.detectedBrowsers(applicationSupport: support).map(\.isInstalled), [false, false])

        // Nothing installed: still fine.
        try NativeHostInstaller.uninstall(applicationSupport: support)
    }

    func testUninstallAlsoCleansUpAfterBrowsersThatWereRemoved() throws {
        try makeProfile("Google/Chrome")
        try makeProfile("Vivaldi")
        try NativeHostInstaller.install(hostExecutable: host, applicationSupport: support)

        // Vivaldi was deleted since; its profile folder, with our manifest,
        // stayed. Removing does not ask which browsers are still installed.
        try NativeHostInstaller.uninstall(applicationSupport: support)
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL("Google/Chrome").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL("Vivaldi").path))
    }
}
