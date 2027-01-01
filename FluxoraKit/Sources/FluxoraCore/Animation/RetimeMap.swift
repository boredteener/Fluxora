import Foundation

/// Works out which moment of the source a layer shows.
///
/// A velocity graph is the rate of source time, so source time is its area. The area is computed exactly,
/// which means direction changes ease through zero with no jump and the clip never drifts from its audio.
public struct RetimeMap: Sendable {
    public let retime: Retime
    public let sourceDuration: Double?
    /// Source seconds at layer time 0.
    public let sourceStart: Double

    public init(retime: Retime, sourceDuration: Double?) {
        self.retime = retime; self.sourceDuration = sourceDuration
        sourceStart = retime.mode == .speed ? retime.sourceOffset : 0
    }

    /// Source time for a layer time, before it is limited to the clip.
    public func rawSourceTime(_ t: Double) -> Double {
        switch retime.mode {
        case .off: return sourceStart + t
        case .speed: return sourceStart + retime.speed.integral(from: 0, to: t) / 100
        case .timeRemap: return retime.remap.scalar(at: t)
        }
    }

    /// Source time limited to frames that exist.
    public func sourceTime(_ t: Double) -> Double {
        let raw = rawSourceTime(t)
        guard let d = sourceDuration else { return raw }
        return min(max(raw, 0), d)
    }

    /// Source seconds per layer second. Negative while playing backwards.
    public func rate(_ t: Double) -> Double {
        switch retime.mode {
        case .off: return 1
        case .speed: return retime.speed.scalar(at: t) / 100
        case .timeRemap: return retime.remap.speedVector(at: t).first ?? 0
        }
    }

    /// First layer time at or after `t` where the source runs out, if any. Used to show usable length.
    public func exhaustionTime(from t: Double, limit: Double, step: Double = 1.0 / 60) -> Double? {
        guard let d = sourceDuration else { return nil }
        var x = t
        while x <= limit {
            let s = rawSourceTime(x)
            if s > d + 1e-6 || s < -1e-6 { return x }
            x += step
        }
        return nil
    }
}

public extension Retime {
    /// Makes a layer time show a certain source moment, by sliding the source under the velocity curve.
    mutating func pin(_ source: Double, at time: Double) { sourceOffset = source - speed.integral(from: 0, to: time) / 100 }

    /// Switches mode while keeping the same motion wherever the new mode can express it.
    mutating func setMode(_ new: RetimeMode, layerDuration: Double, sourceDuration: Double?) {
        guard new != mode else { return }
        let current = RetimeMap(retime: self, sourceDuration: sourceDuration)
        if new == .timeRemap, !remap.isAnimated {
            var times = [0.0, layerDuration]
            if mode == .speed {
                // Midpoints are included because one eased velocity span bends source time more than a single
                // pair of handles can describe.
                let keys = speed.keyframes.map(\.time)
                times += (keys + zip(keys, keys.dropFirst()).map { ($0 + $1) / 2 }).filter { $0 > 0 && $0 < layerDuration }
            }
            let sorted = Set(times).sorted()
            remap = Property([0], keyframes: sorted.map { t in
                // Matching position and rate at every keyframe reproduces the velocity curve closely.
                let e = [Ease(speed: current.rate(t))]
                return Keyframe(time: t, value: [current.rawSourceTime(t)], incoming: .bezier, outgoing: .bezier, easeIn: e, easeOut: e)
            })
        }
        mode = new
    }

    /// Ready-made velocity curves. They produce ordinary keyframes that can be edited freely.
    enum VelocityShape: String, CaseIterable, Sendable {
        case montage, heroSlow, forwardReverse, reverseForward, forwardReverseForward, pulse, freeze

        public var title: String {
            switch self {
            case .montage: return "Fast, slow, fast"
            case .heroSlow: return "Ramp to slow"
            case .forwardReverse: return "Forward to reverse"
            case .reverseForward: return "Reverse to forward"
            case .forwardReverseForward: return "Forward, reverse, forward"
            case .pulse: return "Pulse"
            case .freeze: return "Ease to freeze"
            }
        }

        var points: [(Double, Double)] {
            switch self {
            case .montage: return [(0, 320), (0.35, 25), (0.65, 25), (1, 320)]
            case .heroSlow: return [(0, 200), (0.4, 20), (1, 20)]
            case .forwardReverse: return [(0, 180), (0.5, 0), (1, -180)]
            case .reverseForward: return [(0, -180), (0.5, 0), (1, 180)]
            case .forwardReverseForward: return [(0, 250), (0.3, 0), (0.45, -150), (0.6, 0), (1, 250)]
            case .pulse: return [(0, 100), (0.12, 350), (0.3, 40), (0.5, 40), (0.62, 350), (0.8, 40), (1, 100)]
            case .freeze: return [(0, 160), (0.45, 0), (0.7, 0), (1, 160)]
            }
        }
    }

    mutating func apply(_ shape: VelocityShape, from start: Double, to end: Double) {
        mode = .speed
        let keep = speed.keyframes.filter { $0.time < start - 1e-6 || $0.time > end + 1e-6 }
        let new = shape.points.map { x, v in
            Keyframe(time: start + (end - start) * x, value: [v], incoming: .bezier, outgoing: .bezier,
                     easeIn: [Ease(speed: 0, influence: 0.5)], easeOut: [Ease(speed: 0, influence: 0.5)])
        }
        speed.replaceKeyframes(keep + new)
        // A straight pass through zero turns the clip around smoothly instead of parking on one frame.
        if [.forwardReverse, .reverseForward, .forwardReverseForward].contains(shape) {
            for k in new where k.value[0] == 0 { speed.apply(.smooth, to: [k.id]) }
        }
    }
}
