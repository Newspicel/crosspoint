import Foundation

/// Loads and saves the routing document as JSON. Writes are atomic and
/// coalesced, so dragging a slider does not hit the disk on every tick.
public final class StateStore: @unchecked Sendable {
    public let url: URL
    private let queue = DispatchQueue(label: "crosspoint.state-store")
    private var pending: DispatchWorkItem?

    public init(url: URL) {
        self.url = url
    }

    /// Where a document that could not be read is put before a new one
    /// takes its place.
    public var unreadableURL: URL {
        url.deletingPathExtension().appendingPathExtension("unreadable.json")
    }

    public func load() -> RoutingState {
        guard let data = try? Data(contentsOf: url) else { return RoutingState() }
        if let state = try? JSONDecoder().decode(RoutingState.self, from: data) { return state }
        // The next save replaces the file. Keep what was there, so routes
        // set up by hand are not gone for good over one damaged byte.
        try? data.write(to: unreadableURL, options: .atomic)
        return RoutingState()
    }

    public func save(_ state: RoutingState, after delay: TimeInterval = 0.4) {
        queue.async { [self] in
            pending?.cancel()
            let work = DispatchWorkItem { [self] in
                // Written: nothing is left for `flush` to do. A newer save
                // would have cancelled this one before it ran.
                pending = nil
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                guard let data = try? encoder.encode(state) else { return }
                try? FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: url, options: .atomic)
            }
            pending = work
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    /// Blocks until a pending save has been written. For quit and tests.
    public func flush() {
        queue.sync {
            if let pending, !pending.isCancelled {
                pending.perform()
                pending.cancel()   // the timer still holds it
            }
            pending = nil
        }
    }
}
