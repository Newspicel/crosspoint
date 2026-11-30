import AppKit

/// App icons, loaded once.
@MainActor
enum IconProvider {
    private static var cache: [String: NSImage] = [:]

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
