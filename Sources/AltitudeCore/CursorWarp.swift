import Foundation

/// The drawn cursor: a rounded triangle that is at its target at once, while its trailing corners catch up as a thin needle.
/// Studied frame by frame in Skydive's launch film: the body arrives within a frame, squeezed towards the line of travel; the
/// rear corner is a third of the way behind after 0.05 s and home after about 0.13 s.
public struct CursorWarp: Sendable, Equatable {
    /// Tip, right, notch, bottom, from the point it points at. Each is drawn as a dot (`radii`), which rounds it.
    public static let shape: [CGPoint] = [CGPoint(x: 2.0, y: 2.0), CGPoint(x: 18.0, y: 7.6), CGPoint(x: 11.0, y: 11.6), CGPoint(x: 7.6, y: 19.0)]
    public static let radius = 2.5
    public static let duration = 0.14

    public private(set) var target: CGPoint
    private var from: [CGPoint]
    private var axis = CGVector(dx: 1, dy: 0)
    private var rank: [Double] = [1, 1, 1, 1]   // 1 leads, 0 trails
    private var start = Date.distantPast

    /// At rest at `p`.
    public init(at p: CGPoint) { target = p; from = Self.shape.map { CGPoint(x: p.x + $0.x, y: p.y + $0.y) } }

    /// Sets off for `p` from wherever each corner is drawn right now, so a move that interrupts another doesn't jump.
    public mutating func move(to p: CGPoint, now: Date = Date()) {
        guard p != target else { return }
        from = raw(at: now)
        let c = Self.middle(Self.shape), f = Self.middle(from)
        target = p; start = now
        let dx = p.x + c.x - f.x, dy = p.y + c.y - f.y, len = hypot(dx, dy)
        guard len > 0.01 else { return }
        axis = CGVector(dx: dx / len, dy: dy / len)
        let along = Self.shape.map { $0.x * axis.dx + $0.y * axis.dy }
        let lo = along.min()!, hi = along.max()!
        rank = along.map { ($0 - lo) / max(hi - lo, 0.01) }
    }

    public func moving(at now: Date) -> Bool { now.timeIntervalSince(start) < Self.duration }

    private static func middle(_ p: [CGPoint]) -> CGPoint {
        CGPoint(x: p.map(\.x).reduce(0, +) / Double(p.count), y: p.map(\.y).reduce(0, +) / Double(p.count))
    }

    /// Where each corner is, before the squeeze: the leading one is there at once, the others take longer the further back they are.
    private func raw(at now: Date) -> [CGPoint] {
        let t = max(0, now.timeIntervalSince(start))
        return Self.shape.indices.map { i in
            let end = CGPoint(x: target.x + Self.shape[i].x, y: target.y + Self.shape[i].y)
            let takes = Self.duration * pow(1 - rank[i], 2)
            guard t < takes else { return end }
            let left = pow(1 - t / takes, 3)
            return CGPoint(x: end.x + (from[i].x - end.x) * left, y: end.y + (from[i].y - end.y) * left)
        }
    }

    /// 0 at rest, 1 when a corner is 40 pt or more behind.
    private func squeeze(_ p: [CGPoint]) -> Double {
        min(1, p.indices.map { i in hypot(target.x + Self.shape[i].x - p[i].x, target.y + Self.shape[i].y - p[i].y) }.max()! / 40)
    }

    /// How round each corner is: the rear one thins to a point while it trails, the leading one swells a little into a head.
    public func radii(at now: Date = Date()) -> [Double] {
        let s = squeeze(raw(at: now))
        return rank.map { Self.radius * (1 + s * (1.15 * $0 - 0.9)) }
    }

    /// The corners to draw. Stretched, it narrows towards the line of travel, the rear most, so it reads as one needle.
    public func corners(at now: Date = Date()) -> [CGPoint] {
        let p = raw(at: now)
        let squeeze = squeeze(p)
        guard squeeze > 0 else { return p }
        let c = Self.middle(Self.shape), mid = CGPoint(x: target.x + c.x, y: target.y + c.y)
        return p.indices.map { i in
            let off = (p[i].x - mid.x) * -axis.dy + (p[i].y - mid.y) * axis.dx   // distance from the line of travel
            let cut = off * squeeze * (0.92 - 0.5 * rank[i])
            return CGPoint(x: p[i].x + axis.dy * cut, y: p[i].y - axis.dx * cut)
        }
    }
}
