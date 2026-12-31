import Foundation

/// One eased span between two keyframes, for a single dimension.
///
/// Time and value are both cubic Béziers of the same parameter `u`. Time handles are limited to the
/// span, which keeps time monotonic in `u`, so every time maps to exactly one value and the curve
/// can never fold back, snap or pause unexpectedly. Value handles are free, so curves may overshoot.
public struct CubicSegment: Equatable, Sendable {
    public var t0, t1: Double
    public var v0, v1: Double
    /// Handle positions as a 0...1 fraction of the span.
    public var x1, x2: Double
    /// Handle values in property units.
    public var y1, y2: Double

    public init(t0: Double, v0: Double, t1: Double, v1: Double, x1: Double, y1: Double, x2: Double, y2: Double) {
        self.t0 = t0; self.v0 = v0; self.t1 = t1; self.v1 = v1
        self.x1 = max(x1, 0); self.x2 = min(x2, 1)
        // Splitting a steep curve can leave a handle that reaches past the neighbouring keyframe. That is
        // kept as long as time still only moves forward, which is when b² <= a·c for the slope of time.
        if self.x1 > 1 || self.x2 < 0 {
            let b = self.x2 - self.x1
            if b < 0, b * b > self.x1 * (1 - self.x2) { self.x1 = min(self.x1, 1); self.x2 = max(self.x2, 0) }
        }
        self.y1 = y1; self.y2 = y2
    }

    /// Builds a span from keyframe speed (units per second) and influence (0...1).
    public init(t0: Double, v0: Double, out: Ease, t1: Double, v1: Double, in incoming: Ease) {
        let dt = t1 - t0
        self.init(t0: t0, v0: v0, t1: t1, v1: v1,
                  x1: out.influence, y1: v0 + out.speed * out.influence * dt,
                  x2: 1 - incoming.influence, y2: v1 - incoming.speed * incoming.influence * dt)
    }

    public var duration: Double { t1 - t0 }

    @inline(__always)
    static func bezier(_ a: Double, _ b: Double, _ c: Double, _ d: Double, _ u: Double) -> Double {
        let w = 1 - u
        return w * w * w * a + 3 * w * w * u * b + 3 * w * u * u * c + u * u * u * d
    }

    @inline(__always)
    static func bezierSlope(_ a: Double, _ b: Double, _ c: Double, _ d: Double, _ u: Double) -> Double {
        let w = 1 - u
        return 3 * w * w * (b - a) + 6 * w * u * (c - b) + 3 * u * u * (d - c)
    }

    /// Curve parameter for an absolute time. Newton steps guarded by a shrinking bracket.
    public func parameter(at time: Double) -> Double {
        guard duration > 0 else { return 1 }
        let x = (time - t0) / duration
        if x <= 0 { return 0 }
        if x >= 1 { return 1 }
        var lo = 0.0, hi = 1.0, u = x
        for _ in 0..<40 {
            let e = Self.bezier(0, x1, x2, 1, u) - x
            if abs(e) < 1e-13 { break }
            if e > 0 { hi = u } else { lo = u }
            let slope = Self.bezierSlope(0, x1, x2, 1, u)
            var next = slope > 1e-9 ? u - e / slope : (lo + hi) / 2
            if next <= lo || next >= hi { next = (lo + hi) / 2 }
            if abs(next - u) < 1e-15 { break }
            u = next
        }
        return u
    }

    public func value(at time: Double) -> Double {
        value(parameter: parameter(at: time))
    }

    public func value(parameter u: Double) -> Double {
        Self.bezier(v0, y1, y2, v1, u)
    }

    /// Rate of change in units per second.
    public func speed(at time: Double) -> Double {
        guard duration > 0 else { return 0 }
        var u = parameter(at: time)
        var dx = Self.bezierSlope(0, x1, x2, 1, u)
        if dx < 1e-7 {
            // A handle collapsed onto its keyframe: measure just inside the span instead.
            u = min(max(u, 1e-4), 1 - 1e-4)
            dx = max(Self.bezierSlope(0, x1, x2, 1, u), 1e-9)
        }
        return Self.bezierSlope(v0, y1, y2, v1, u) / (dx * duration)
    }

    /// Exact area under the value curve from `t0` to `time`.
    ///
    /// The integrand value(u) * time'(u) is a degree 5 polynomial, so 3-point Gauss-Legendre is exact.
    /// Speed graphs are turned into source time with this, so retimed clips never drift.
    public func integral(to time: Double) -> Double {
        let end = parameter(at: time)
        guard end > 0 else { return 0 }
        let nodes = [-0.774596669241483377, 0, 0.774596669241483377]
        let weights = [5.0 / 9, 8.0 / 9, 5.0 / 9]
        var sum = 0.0
        for i in 0..<3 {
            let u = end * (nodes[i] + 1) / 2
            sum += weights[i] * value(parameter: u) * Self.bezierSlope(0, x1, x2, 1, u)
        }
        return sum * end / 2 * duration
    }

    /// Smallest and largest value reached inside the span, including overshoot.
    public var valueBounds: ClosedRange<Double> {
        var lo = min(v0, v1), hi = max(v0, v1)
        let a = -v0 + 3 * y1 - 3 * y2 + v1
        let b = 2 * (v0 - 2 * y1 + y2)
        let c = y1 - v0
        var roots: [Double] = []
        if abs(a) < 1e-12 {
            if abs(b) > 1e-12 { roots = [-c / b] }
        } else {
            let d = b * b - 4 * a * c
            if d >= 0 {
                let r = d.squareRoot()
                roots = [(-b + r) / (2 * a), (-b - r) / (2 * a)]
            }
        }
        for u in roots where u > 0 && u < 1 {
            let v = value(parameter: u)
            lo = min(lo, v); hi = max(hi, v)
        }
        return lo...hi
    }

    /// Splits the span without changing its shape. Used when a keyframe is added on an existing curve.
    public func split(at time: Double) -> (CubicSegment, CubicSegment) {
        let u = parameter(at: time)
        func cut(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> (Double, Double, Double, Double, Double) {
            let ab = a + (b - a) * u, bc = b + (c - b) * u, cd = c + (d - c) * u
            let abc = ab + (bc - ab) * u, bcd = bc + (cd - bc) * u
            return (ab, abc, abc + (bcd - abc) * u, bcd, cd)
        }
        let x = cut(0, x1, x2, 1), y = cut(v0, y1, y2, v1)
        let mid = x.2
        let left = CubicSegment(t0: t0, v0: v0, t1: t0 + mid * duration, v1: y.2,
                                x1: mid > 0 ? x.0 / mid : 0, y1: y.0,
                                x2: mid > 0 ? x.1 / mid : 1, y2: y.1)
        let rest = 1 - mid
        let right = CubicSegment(t0: t0 + mid * duration, v0: y.2, t1: t1, v1: v1,
                                 x1: rest > 0 ? (x.3 - mid) / rest : 0, y1: y.3,
                                 x2: rest > 0 ? (x.4 - mid) / rest : 1, y2: y.4)
        return (left, right)
    }

    var outgoingEase: Ease {
        let infl = max(x1, Ease.minimumInfluence)
        return Ease(speed: duration > 0 ? (y1 - v0) / (infl * duration) : 0, influence: infl)
    }

    var incomingEase: Ease {
        let infl = max(1 - x2, Ease.minimumInfluence)
        return Ease(speed: duration > 0 ? (v1 - y2) / (infl * duration) : 0, influence: infl)
    }
}
