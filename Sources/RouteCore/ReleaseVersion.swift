import Foundation

/// A version as releases are tagged: `1.4`, `v1.4.2`. Compared number by
/// number, so 0.10 is newer than 0.9.
public struct ReleaseVersion: Comparable, Sendable, CustomStringConvertible {
    public let parts: [Int]

    /// `nil` for anything that is not numbers separated by dots: a
    /// pre-release tag like `1.0-beta` is not offered as an update.
    public init?(_ text: String) {
        var text = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if text.first == "v" || text.first == "V" { text = text.dropFirst() }
        let fields = text.split(separator: ".", omittingEmptySubsequences: false)
        guard !fields.isEmpty, fields.count <= 4 else { return nil }
        var numbers: [Int] = []
        for field in fields {
            guard !field.isEmpty, field.count <= 6, field.allSatisfy(\.isASCII), field.allSatisfy(\.isNumber),
                  let number = Int(field)
            else { return nil }
            numbers.append(number)
        }
        // 1.2 and 1.2.0 are the same release.
        while numbers.count > 1, numbers.last == 0 { numbers.removeLast() }
        parts = numbers
    }

    public var description: String { parts.map(String.init).joined(separator: ".") }

    public static func < (left: ReleaseVersion, right: ReleaseVersion) -> Bool {
        for index in 0..<max(left.parts.count, right.parts.count) {
            let a = index < left.parts.count ? left.parts[index] : 0
            let b = index < right.parts.count ? right.parts[index] : 0
            if a != b { return a < b }
        }
        return false
    }
}

/// A release that is newer than the running app.
public struct ReleaseNotice: Equatable, Sendable {
    public var version: ReleaseVersion
    /// The release's page on GitHub.
    public var page: URL
    /// The app as a zip archive, if the release carries one.
    public var archive: URL?

    public init(version: ReleaseVersion, page: URL, archive: URL? = nil) {
        self.version = version
        self.page = page
        self.archive = archive
    }

    /// Reads GitHub's answer to "what is the latest release of this
    /// repository". `nil` unless it is a published release, newer than
    /// `current`, whose links stay inside that repository on github.com:
    /// the answer comes from the network, and nothing in it is followed
    /// anywhere else.
    public static func newer(than current: ReleaseVersion, inGitHubAnswer data: Data,
                             repository: String) -> ReleaseNotice? {
        struct Answer: Decodable {
            struct Asset: Decodable {
                var name: String
                var browser_download_url: String
            }
            var tag_name: String
            var html_url: String
            var draft: Bool?
            var prerelease: Bool?
            var assets: [Asset]?
        }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data),
              answer.draft != true, answer.prerelease != true,
              let version = ReleaseVersion(answer.tag_name), version > current
        else { return nil }
        let home = "https://github.com/\(repository)/releases/"
        func inside(_ text: String, _ prefix: String) -> URL? {
            guard text.hasPrefix(prefix), !text.contains(".."), !text.contains("@"),
                  let url = URL(string: text), url.scheme == "https", url.host == "github.com"
            else { return nil }
            return url
        }
        guard let page = inside(answer.html_url, home) else { return nil }
        let archive = (answer.assets ?? [])
            .first { $0.name.hasPrefix("Crosspoint") && $0.name.hasSuffix(".zip") }
            .flatMap { inside($0.browser_download_url, home + "download/") }
        return ReleaseNotice(version: version, page: page, archive: archive)
    }
}
