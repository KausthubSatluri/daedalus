import Foundation

/// Adds up how long a task spends on each phase, for the note beside the orb.
public struct PhaseClock: Sendable, Equatable {
    public private(set) var now: Phase?
    public private(set) var since = Date()
    public private(set) var looks = 0
    public private(set) var lookedAt: Date?
    private var totals: [Phase: Double] = [:]

    public init() {}

    public mutating func enter(_ p: Phase, at t: Date = Date()) {
        close(at: t)
        now = p; since = t
        if p == .looking { looks += 1; lookedAt = t }
    }

    /// The task is over: what's left is the summary.
    public mutating func finish(at t: Date = Date()) { close(at: t); now = nil }

    private mutating func close(at t: Date) { if let now { totals[now, default: 0] += max(0, t.timeIntervalSince(since)) } }

    public func total(_ p: Phase) -> Double { totals[p] ?? 0 }

    /// "Thinking 8.5s · Settling 1.9s · 3 looks". Nil if it never looked (an instant command).
    public var summary: String? {
        guard looks > 0 else { return nil }
        return String(format: "Thinking %.1fs · Settling %.1fs · %d look%@", total(.thinking), total(.settling), looks, looks == 1 ? "" : "s")
    }
}
