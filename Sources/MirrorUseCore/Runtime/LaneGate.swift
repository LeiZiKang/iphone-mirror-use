import Foundation

/// Lets several agents work at once: requests on the same lane (one window of one app) run one at a
/// time, in arrival order, while different lanes run in parallel. Keys are always taken in sorted
/// order, so a request holding several (a window plus its whole app) cannot deadlock another.
public actor LaneGate {
    public static let shared = LaneGate()

    private var busy: Set<String> = []
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    private func acquire(_ key: String) async {
        if !busy.contains(key) {
            busy.insert(key)
            return
        }
        await withCheckedContinuation { waiters[key, default: []].append($0) }
        // Ownership was handed over by release(); `busy` still contains the key.
    }

    private func release(_ key: String) {
        if var queue = waiters[key], !queue.isEmpty {
            let next = queue.removeFirst()
            waiters[key] = queue.isEmpty ? nil : queue
            next.resume()
        } else {
            busy.remove(key)
        }
    }

    /// Runs `body` while holding every key in `keys`.
    public nonisolated func run<T>(_ keys: [String], _ body: () async throws -> T) async rethrows -> T {
        let ordered = Array(Set(keys)).sorted()
        for key in ordered { await acquire(key) }
        defer { Task { for key in ordered.reversed() { await self.release(key) } } }
        return try await body()
    }
}
