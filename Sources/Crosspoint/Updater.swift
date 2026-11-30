import AppKit
import os
import RouteCore
import Security

private let updateLog = Logger(subsystem: "app.crosspoint", category: "update")

/// Looks on GitHub for a newer release and, where it can prove the release
/// comes from whoever signed the running app, installs it in place.
///
/// What is sent: one request for the public release list. Nothing about
/// this Mac or its user goes with it.
///
/// What is trusted: an archive is only installed if the app inside it is
/// signed by the same team as the app that is running. A build without a
/// team (ad hoc, as `Scripts/build-app.sh` makes without a certificate)
/// has nothing to compare with, and a release that is not signed proves
/// nothing; in both cases the button opens the release's page instead.
@MainActor @Observable
final class Updater {
    enum Phase: Equatable {
        case idle, checking, downloading, installing
        case failed(String)
    }

    static let repository = "Newspicel/crosspoint"

    private(set) var available: ReleaseNotice?
    private(set) var phase: Phase = .idle
    private(set) var lastChecked: Date?

    @ObservationIgnored private var schedule: Task<Void, Never>?
    @ObservationIgnored private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 600
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    static var currentVersion: ReleaseVersion? {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String).flatMap(ReleaseVersion.init)
    }

    var isBusy: Bool { phase == .checking || phase == .downloading || phase == .installing }

    /// For snapshots: a release that looks available.
    func showSample() {
        available = ReleaseNotice(version: ReleaseVersion("9.9")!,
                                  page: URL(string: "https://github.com/\(Self.repository)/releases")!, archive: nil)
    }

    /// Checks a little after launch and then once a day (sooner after a
    /// check that failed), or stops doing so.
    func setAutomatic(_ enabled: Bool) {
        schedule?.cancel()
        schedule = nil
        guard enabled else { return }
        schedule = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            while !Task.isCancelled {
                guard let self else { return }
                await self.check()
                // A check that got no answer (no network yet after waking
                // up, say) is tried again within the hour, not tomorrow.
                var answered = true
                if case .failed = self.phase { answered = false }
                try? await Task.sleep(for: .seconds(answered ? 24 * 60 * 60 : 60 * 60))
            }
        }
    }

    func check() async {
        guard !isBusy, let current = Self.currentVersion,
              let url = URL(string: "https://api.github.com/repos/\(Self.repository)/releases/latest")
        else { return }
        phase = .checking
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Crosspoint", forHTTPHeaderField: "User-Agent")
        defer { if phase == .checking { phase = .idle } }
        guard let (data, response) = try? await session.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode
        else {
            phase = .failed("Could not reach GitHub")
            return
        }
        lastChecked = Date()
        // 404: the repository has no release yet. Not an error.
        guard status == 200 else {
            if status != 404 { phase = .failed("GitHub answered \(status)") }
            available = nil
            return
        }
        available = ReleaseNotice.newer(than: current, inGitHubAnswer: data, repository: Self.repository)
    }

    /// Installs the available release and starts it, or opens its page if
    /// it cannot be installed from here.
    func install() {
        guard let release = available, !isBusy else { return }
        guard let archive = release.archive, let team = Self.ownTeam, Self.bundleCanBeReplaced else {
            NSWorkspace.shared.open(release.page)
            return
        }
        phase = .downloading
        Task {
            do {
                let (file, response) = try await session.download(from: archive)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure("The download failed") }
                phase = .installing
                let bundle = Bundle.main.bundleURL
                let identifier = Bundle.main.bundleIdentifier ?? ""
                try await Task.detached(priority: .userInitiated) {
                    try Self.replace(bundle, withArchive: file, expecting: release.version,
                                     identifier: identifier, team: team)
                }.value
                Self.relaunch(bundle)
            } catch {
                let reason = (error as? Failure)?.reason ?? error.localizedDescription
                updateLog.error("Update failed: \(reason, privacy: .public)")
                phase = .failed(reason)
                // The page still works when installing from here does not.
                NSWorkspace.shared.open(release.page)
            }
        }
    }

    // MARK: Installing

    private struct Failure: Error {
        var reason: String
        init(_ reason: String) { self.reason = reason }
    }

    /// Unpacks the archive, checks the app inside it, and puts it where the
    /// running app is. The running app keeps running from memory until it
    /// is restarted.
    private nonisolated static func replace(_ bundle: URL, withArchive archive: URL, expecting version: ReleaseVersion,
                                            identifier: String, team: String) throws {
        let files = FileManager.default
        // On the same volume as the app, so the swap is a rename.
        let work = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: bundle, create: true)
        defer { try? files.removeItem(at: work) }

        let unpack = Process()
        unpack.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unpack.arguments = ["-x", "-k", archive.path, work.path]
        unpack.standardOutput = FileHandle.nullDevice
        unpack.standardError = FileHandle.nullDevice
        try unpack.run()
        unpack.waitUntilExit()
        guard unpack.terminationStatus == 0 else { throw Failure("The download could not be unpacked") }

        let app = work.appendingPathComponent("Crosspoint.app", isDirectory: true)
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              info["CFBundleIdentifier"] as? String == identifier,
              let found = (info["CFBundleShortVersionString"] as? String).flatMap(ReleaseVersion.init),
              found == version
        else { throw Failure("The download is not Crosspoint \(version)") }

        // Signed, intact all the way down, and by the same team as this app.
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let rule = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode
                                                             | kSecCSStrictValidate), requirement) == errSecSuccess
        else { throw Failure("The download is not signed by the makers of this copy") }

        _ = try files.replaceItemAt(bundle, withItemAt: app)
    }

    /// Starts the app again once this process has ended.
    private static func relaunch(_ bundle: URL) {
        let again = Process()
        again.executableURL = URL(fileURLWithPath: "/bin/sh")
        again.arguments = ["-c", #"while /bin/kill -0 "$1" 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open "$2""#,
                           "sh", String(ProcessInfo.processInfo.processIdentifier), bundle.path]
        try? again.run()
        NSApp.terminate(nil)
    }

    /// The team that signed the running app. `nil` for an ad hoc signature.
    private static var ownTeam: String? {
        var own: SecCode?
        var fixed: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopySelf([], &own) == errSecSuccess, let own,
              SecCodeCopyStaticCode(own, [], &fixed) == errSecSuccess, let fixed,
              SecCodeCopySigningInformation(fixed, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let team = (information as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              !team.isEmpty, team.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
        else { return nil }
        return team
    }

    /// An app bundle in a folder this user can write to: not a bare
    /// executable from `swift run`, not a read-only disk image.
    private static var bundleCanBeReplaced: Bool {
        let bundle = Bundle.main.bundleURL
        return bundle.pathExtension == "app"
            && FileManager.default.isWritableFile(atPath: bundle.deletingLastPathComponent().path)
            && FileManager.default.isWritableFile(atPath: bundle.path)
    }
}
