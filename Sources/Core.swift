import Foundation

/// Stops loading the module when Finder keeps going down right after it was loaded.
struct CrashGuard {
    let limit = 3
    let window: TimeInterval = 20
    private(set) var strikes = 0
    private var loadedAt: Date?

    var allowsLoading: Bool { strikes < limit }

    mutating func loaded(at now: Date) { loadedAt = now }

    /// Call when Finder ends. A Finder that ran longer than `window` clears earlier strikes.
    mutating func finderEnded(at now: Date) {
        guard let start = loadedAt else { return }
        loadedAt = nil
        strikes = now.timeIntervalSince(start) < window ? strikes + 1 : 0
    }
}
