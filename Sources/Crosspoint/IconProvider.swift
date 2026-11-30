import AppKit
import Observation

/// App icons, loaded once.
@MainActor
enum IconProvider {
    private static var cache: [String: NSImage] = [:]

    /// Icon for a path that is either a bundle or an image file.
    static func icon(path: String?) -> NSImage? {
        guard let path else { return nil }
        let isBundle = path.hasSuffix(".app") || path.hasSuffix(".appex")
        return isBundle ? icon(bundlePath: path, iconPath: nil) : icon(bundlePath: nil, iconPath: path)
    }

    static func icon(bundlePath: String?, iconPath: String?) -> NSImage? {
        let key = iconPath ?? bundlePath ?? ""
        guard !key.isEmpty else { return nil }
        if let cached = cache[key] { return cached }
        var image: NSImage?
        if let iconPath {
            image = NSImage(contentsOfFile: iconPath)
        }
        if image == nil, let bundlePath {
            image = NSWorkspace.shared.icon(forFile: bundlePath)
        }
        image?.size = NSSize(width: 64, height: 64)
        cache[key] = image
        return image
    }
}

/// Favicons of browser tabs, as reported by the extension.
///
/// The browser hands over an address, not the picture, so each icon is
/// fetched once and kept for the life of the app. Only web and inline
/// (`data:`) addresses are accepted; browser-internal ones are skipped.
@MainActor @Observable
final class FaviconStore {
    static let shared = FaviconStore()

    private var images: [String: NSImage] = [:]
    @ObservationIgnored private var requested: Set<String> = []
    @ObservationIgnored private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 20
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    private nonisolated static let maximumBytes = 512 * 1024

    /// The icon if it is already here; otherwise starts loading it and
    /// returns `nil`. The view redraws when it arrives.
    func image(for address: String?) -> NSImage? {
        guard let address, !address.isEmpty else { return nil }
        if let image = images[address] { return image }
        guard !requested.contains(address), let url = URL(string: address) else { return nil }
        requested.insert(address)

        switch url.scheme?.lowercased() {
        case "data":
            if let data = try? Data(contentsOf: url) { store(data, for: address) }
        case "https", "http":
            Task { [session] in
                guard let data = await Self.download(url, with: session) else { return }
                self.store(data, for: address)
            }
        default:
            break
        }
        return images[address]
    }

    /// Reads the response only as far as an icon can be long. The address
    /// comes from a web page, which could just as well name a file of any
    /// size; that must not end up in memory before it is turned down.
    private nonisolated static func download(_ url: URL, with session: URLSession) async -> Data? {
        guard let (bytes, response) = try? await session.bytes(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              response.expectedContentLength <= Int64(maximumBytes)
        else { return nil }
        var data = Data()
        do {
            for try await byte in bytes {
                guard data.count < maximumBytes else {
                    bytes.task.cancel()
                    return nil
                }
                data.append(byte)
            }
        } catch {
            return nil
        }
        return data
    }

    private func store(_ data: Data, for address: String) {
        guard data.count <= Self.maximumBytes, let image = NSImage(data: data), image.isValid else { return }
        images[address] = image
    }
}
