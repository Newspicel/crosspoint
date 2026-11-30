import Darwin
import Foundation

/// Finds the bundle identifier of a running process without AppKit, so it
/// works the same from the app and from a command line tool.
enum ProcessBundle {
    /// Absolute path of the executable of `pid`, or nil if the process is gone
    /// or not visible to us.
    static func executablePath(pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        // PROC_PIDPATHINFO_MAXSIZE is 4 * MAXPATHLEN.
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Walks up from the executable to the enclosing `.app` and reads its
    /// bundle identifier.
    static func bundleID(pid: Int32) -> String? {
        guard let path = executablePath(pid: pid) else { return nil }
        return bundleID(executablePath: path)
    }

    static func bundleID(executablePath: String) -> String? {
        var url = URL(fileURLWithPath: executablePath)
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
}
