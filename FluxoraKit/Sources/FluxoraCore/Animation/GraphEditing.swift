import Foundation

/// One side of a keyframe.
public enum KeySide: String, Codable, Sendable { case incoming, outgoing }

public extension Property {

    // MARK: Ease commands

    enum EaseCommand: String, CaseIterable, Sendable {
        case linear, easyEase, easyEaseIn, easyEaseOut, hold, smooth

        public var title: String {
            switch self {
            case .linear: return "Linear"
            case .easyEase: return "Easy Ease"
            case .easyEaseIn: return "Easy Ease In"
            case .easyEaseOut: return "Easy Ease Out"
            case .hold: return "Hold"
            case .smooth: return "Smooth"
            }
        }
    }

    mutating func apply(_ command: EaseCommand, to ids: Set<UUID>) {
        for id in ids {
            guard let index = keyframes.firstIndex(where: { $0.id == id }) else { continue }
            let auto = automaticSpeeds(at: index)
            updateKeyframe(id) { k in
                let count = k.value.count
                switch command {
                case .linear:
                    k.incoming = .linear; k.outgoing = .linear
                case .hold:
                    k.outgoing = .hold
                case .easyEase:
                    k.incoming = .bezier; k.outgoing = .bezier
                    k.easeIn = Array(repeating: .easy, count: count)
                    k.easeOut = Array(repeating: .easy, count: count)
                    k.isContinuous = true
                case .easyEaseIn:
                    k.incoming = .bezier
                    k.easeIn = Array(repeating: .easy, count: count)
                    k.isContinuous = false
                case .easyEaseOut:
                    k.outgoing = .bezier
                    k.easeOut = Array(repeating: .easy, count: count)
                    k.isContinuous = false
                case .smooth:
                    k.incoming = .bezier; k.outgoing = .bezier
                    k.easeIn = auto.map { Ease(speed: $0) }
                    k.easeOut = auto.map { Ease(speed: $0) }
                    k.isContinuous = true
                }
            }
        }
    }

    /// Speeds that pass through a keyframe without a corner. Zero at peaks, so it never overshoots by itself.
    private func automaticSpeeds(at i: Int) -> [Double] {
        let k = keyframes[i]
        return k.value.indices.map { d in
            guard i > 0, i + 1 < keyframes.count else { return 0 }
            let a = keyframes[i - 1], b = keyframes[i + 1]
            let left = (k.value[d] - a.value[d]) / max(k.time - a.time, 1e-6)
            let right = (b.value[d] - k.value[d]) / max(b.time - k.time, 1e-6)
            guard left * right > 0 else { return 0 }
            let average = (b.value[d] - a.value[d]) / max(b.time - a.time, 1e-6)
            let limit = 3 * min(abs(left), abs(right))
            return average.magnitude > limit ? limit * (average < 0 ? -1 : 1) : average
        }
    }

    // MARK: Handles

    /// Position of a handle in the value graph, in seconds and property units.
    func handle(_ id: UUID, side: KeySide, dimension d: Int) -> (time: Double, value: Double)? {
        guard let i = keyframes.firstIndex(where: { $0.id == id }) else { return nil }
        switch side {
        case .outgoing:
            guard keyframes[i].outgoing != .hold, let s = graphSegment(i, dimension: d) else { return nil }
            return (s.t0 + s.x1 * s.duration, s.y1)
        case .incoming:
            guard i > 0, let s = graphSegment(i - 1, dimension: d) else { return nil }
            return (s.t0 + s.x2 * s.duration, s.y2)
        }
    }

    /// Drags a value graph handle to a new position. Time is limited to the span; value is free.
    mutating func moveHandle(_ id: UUID, side: KeySide, dimension d: Int, toTime time: Double, value: Double) {
        guard let i = keyframes.firstIndex(where: { $0.id == id }) else { return }
        let k = keyframes[i]
        guard k.value.indices.contains(d) else { return }
        let neighbour = side == .outgoing ? i + 1 : i - 1
        guard keyframes.indices.contains(neighbour) else { return }
        let span = abs(keyframes[neighbour].time - k.time)
        guard span > 0 else { return }
        let reach = side == .outgoing ? time - k.time : k.time - time
        let influence = min(max(reach / span, Ease.minimumInfluence), 1)
        let rise = side == .outgoing ? value - k.value[d] : k.value[d] - value
        setEase(id, side: side, dimension: d, Ease(speed: rise / (influence * span), influence: influence))
    }

    /// Sets speed and influence directly, as typed into the velocity panel or dragged in the speed graph.
    mutating func setEase(_ id: UUID, side: KeySide, dimension d: Int, _ ease: Ease) {
        materializeLinear(id)
        updateKeyframe(id) { k in
            while k.easeIn.count < k.value.count { k.easeIn.append(k.easeIn.last ?? .easy) }
            while k.easeOut.count < k.value.count { k.easeOut.append(k.easeOut.last ?? .easy) }
            switch side {
            case .outgoing:
                k.easeOut[d] = ease
                if k.isContinuous { k.easeIn[d].speed = ease.speed }
            case .incoming:
                k.easeIn[d] = ease
                if k.isContinuous { k.easeOut[d].speed = ease.speed }
            }
        }
    }

    /// Turns linear sides into equivalent Bézier handles so dragging starts from the shape on screen.
    private mutating func materializeLinear(_ id: UUID) {
        guard let i = keyframes.firstIndex(where: { $0.id == id }) else { return }
        let before = i > 0 ? keyframes[i].value.indices.map { graphSegment(i - 1, dimension: $0)?.incomingEase } : []
        let after = keyframes[i].value.indices.map { graphSegment(i, dimension: $0)?.outgoingEase }
        updateKeyframe(id) { k in
            if k.incoming == .linear {
                for d in k.value.indices where before.indices.contains(d) { if let e = before[d], k.easeIn.indices.contains(d) { k.easeIn[d] = e } }
            }
            if k.outgoing == .linear {
                for d in k.value.indices { if let e = after[d], k.easeOut.indices.contains(d) { k.easeOut[d] = e } }
            }
            k.incoming = .bezier
            if k.outgoing != .hold { k.outgoing = .bezier }
        }
    }

    /// Value range over a time window, including overshoot between keyframes.
    func valueRange(dimension d: Int, from start: Double, to end: Double) -> ClosedRange<Double> {
        var lo = Double.infinity, hi = -Double.infinity
        func add(_ v: Double) { lo = min(lo, v); hi = max(hi, v) }
        for t in [start, end] { let v = value(at: t); if v.indices.contains(d) { add(v[d]) } }
        for i in keyframes.indices {
            let k = keyframes[i]
            if k.time >= start, k.time <= end, k.value.indices.contains(d) { add(k.value[d]) }
            if let s = segment(i, dimension: d), s.t1 >= start, s.t0 <= end { add(s.valueBounds.lowerBound); add(s.valueBounds.upperBound) }
        }
        return lo <= hi ? lo...hi : 0...1
    }

    func speedRange(dimension d: Int, from start: Double, to end: Double, samples: Int = 240) -> ClosedRange<Double> {
        var lo = 0.0, hi = 0.0
        for i in 0...samples {
            let s = speedVector(at: start + (end - start) * Double(i) / Double(samples))
            if s.indices.contains(d) { lo = min(lo, s[d]); hi = max(hi, s[d]) }
        }
        return lo...max(hi, lo + 1e-6)
    }
}

// MARK: - Reusable curves

/// A curve shape stored as fractions of its own length and rise, so it can be applied to any property.
public struct GraphCurve: Codable, Hashable, Sendable {
    public struct Point: Codable, Hashable, Sendable {
        /// 0...1 along the curve.
        public var x: Double
        /// 0 at the start value, 1 at the end value. May go outside for overshoot.
        public var y: Double
        /// Slopes in normalized units.
        public var slopeIn, slopeOut: Double
        public var influenceIn, influenceOut: Double
        public var isHold: Bool

        public init(x: Double, y: Double, slopeIn: Double = 0, influenceIn: Double = 1.0 / 3,
                    slopeOut: Double = 0, influenceOut: Double = 1.0 / 3, isHold: Bool = false) {
            self.x = x; self.y = y
            self.slopeIn = slopeIn; self.slopeOut = slopeOut
            self.influenceIn = influenceIn; self.influenceOut = influenceOut
            self.isHold = isHold
        }
    }

    public var points: [Point]
    public init(points: [Point]) { self.points = points }

    /// Single span from handle positions, as in CSS cubic-bezier(x1, y1, x2, y2).
    public init(x1: Double, y1: Double, x2: Double, y2: Double) {
        let a = max(x1, Ease.minimumInfluence), b = max(1 - x2, Ease.minimumInfluence)
        points = [Point(x: 0, y: 0, slopeOut: y1 / a, influenceOut: a),
                  Point(x: 1, y: 1, slopeIn: (1 - y2) / b, influenceIn: b)]
    }

    /// Copies the shape of the selected keyframes.
    public init?(property: Property, ids: Set<UUID>, dimension d: Int = 0) {
        let indices = property.keyframes.indices.filter { ids.contains(property.keyframes[$0].id) }
        guard let i0 = indices.first, let i1 = indices.last, i1 > i0 else { return nil }
        let a = property.keyframes[i0], b = property.keyframes[i1]
        let dt = b.time - a.time
        guard dt > 0, a.value.indices.contains(d) else { return nil }
        if property.sharesSpeed {
            // On a curved path the shape is distance over time.
            var travelled = [0.0]
            for i in i0..<i1 { travelled.append(travelled[travelled.count - 1] + property.pathLength(i)) }
            let total = max(travelled[travelled.count - 1], 1e-9)
            points = (i0...i1).map { i in
                let into = i > i0 ? property.graphSegment(i - 1, dimension: 0)?.incomingEase : nil
                let out = i < i1 ? property.graphSegment(i, dimension: 0)?.outgoingEase : nil
                return Point(x: (property.keyframes[i].time - a.time) / dt, y: travelled[i - i0] / total,
                             slopeIn: (into?.speed ?? 0) * dt / total, influenceIn: into?.influence ?? 1.0 / 3,
                             slopeOut: (out?.speed ?? 0) * dt / total, influenceOut: out?.influence ?? 1.0 / 3,
                             isHold: property.keyframes[i].outgoing == .hold && i < i1)
            }
            return
        }
        var rise = b.value[d] - a.value[d]
        if abs(rise) < 1e-9 {
            let r = property.valueRange(dimension: d, from: a.time, to: b.time)
            rise = max(r.upperBound - r.lowerBound, 1e-9)
        }
        points = (i0...i1).map { i in
            let k = property.keyframes[i]
            let into = i > i0 ? property.segment(i - 1, dimension: d)?.incomingEase : nil
            let out = i < i1 ? property.segment(i, dimension: d)?.outgoingEase : nil
            return Point(x: (k.time - a.time) / dt, y: (k.value[d] - a.value[d]) / rise,
                         slopeIn: (into?.speed ?? 0) * dt / rise, influenceIn: into?.influence ?? 1.0 / 3,
                         slopeOut: (out?.speed ?? 0) * dt / rise, influenceOut: out?.influence ?? 1.0 / 3,
                         isHold: k.outgoing == .hold && i < i1)
        }
    }

    public func value(at x: Double) -> Double { asProperty().scalar(at: x) }

    func asProperty() -> Property {
        Property([0], keyframes: points.map {
            Keyframe(time: $0.x, value: [$0.y], incoming: .bezier, outgoing: $0.isHold ? .hold : .bezier,
                     easeIn: [Ease(speed: $0.slopeIn, influence: $0.influenceIn)],
                     easeOut: [Ease(speed: $0.slopeOut, influence: $0.influenceOut)])
        })
    }

    /// Shapes the animation between each pair of neighbouring selected keyframes. Every dimension keeps
    /// its own start and end value, and extra curve points become real, editable keyframes.
    public func apply(to property: inout Property, ids: Set<UUID>) {
        let chosen = property.keyframes.filter { ids.contains($0.id) }
        guard chosen.count > 1, points.count > 1 else { return }
        for pair in zip(chosen, chosen.dropFirst()) {
            guard var a = property.keyframes.first(where: { $0.id == pair.0.id }),
                  var b = property.keyframes.first(where: { $0.id == pair.1.id }) else { continue }
            let dt = b.time - a.time
            guard dt > 0 else { continue }
            let path = property.sharesSpeed ? MotionPathSpan(from: a, to: b) : nil
            // Curved paths take their speed from the distance instead of from each axis.
            let rise = a.value.indices.map { path?.length ?? (b.value[$0] - a.value[$0]) }
            func ease(_ slope: Double, _ influence: Double) -> [Ease] { rise.map { Ease(speed: slope * $0 / dt, influence: influence) } }
            var keys = property.keyframes.filter { $0.time < a.time - 1e-9 || $0.time > b.time + 1e-9 }
            a.outgoing = points[0].isHold ? .hold : .bezier
            a.easeOut = ease(points[0].slopeOut, points[0].influenceOut)
            a.isContinuous = false
            let end = points[points.count - 1]
            b.incoming = .bezier
            b.easeIn = ease(end.slopeIn, end.influenceIn)
            b.isContinuous = false
            keys.append(a)
            var last = 0.0
            for (n, p) in points.dropFirst().dropLast().enumerated() {
                let value = path?.point(atDistance: p.y * path!.length) ?? a.value.indices.map { a.value[$0] + rise[$0] * p.y }
                // On a path, speeds belong to the distance between two keyframes and point away from the last one.
                let inward = path == nil || p.y >= last ? 1.0 : -1.0
                let following = points[n + 2].y, outward = path == nil || following >= p.y ? 1.0 : -1.0
                var key = Keyframe(time: a.time + p.x * dt, value: value,
                                   incoming: .bezier, outgoing: p.isHold ? .hold : .bezier,
                                   easeIn: ease(p.slopeIn * inward, p.influenceIn), easeOut: ease(p.slopeOut * outward, p.influenceOut),
                                   isContinuous: abs(p.slopeIn - p.slopeOut) < 1e-6 && inward == outward)
                // The first arrival keeps the bend of the path. Everything after it swings along a straight line.
                if n == 0, path != nil { key.tangentIn = b.tangentIn }
                keys.append(key)
                last = p.y
            }
            if path != nil, points.count > 2 {
                b.tangentIn = nil
                if last > end.y { b.easeIn = ease(-end.slopeIn, end.influenceIn) }
            }
            keys.append(b)
            property.replaceKeyframes(keys)
        }
    }

    // MARK: Generated shapes

    /// Overshoots the target and settles, using a damped oscillation sampled at its turning points.
    public static func overshoot(amount: Double, oscillations: Int, damping: Double) -> GraphCurve {
        let n = max(1, oscillations)
        // Half periods after the first arrival, each smaller by the damping ratio.
        let arrive = 1.0 / (1 + Double(n) * 0.75)
        let step = (1 - arrive) / Double(n + 1)
        var pts = [Point(x: 0, y: 0, slopeOut: 0, influenceOut: 0.35)]
        var x = arrive + step * 0.5, size = amount, sign = 1.0
        for _ in 0..<n {
            pts.append(Point(x: x, y: 1 + sign * size, influenceIn: 0.45, influenceOut: 0.45))
            x += step; size *= max(0, 1 - damping); sign = -sign
        }
        pts.append(Point(x: 1, y: 1, influenceIn: 0.5))
        return GraphCurve(points: pts)
    }

    /// Falls to the target and rebounds. Each bounce is a true parabola, so contact is sharp and the top is soft.
    public static func bounce(count: Int, restitution: Double) -> GraphCurve {
        let n = max(1, count), e = min(max(restitution, 0.05), 0.95)
        var durations = [1.0], d = 2 * e
        for _ in 0..<n { durations.append(d); d *= e }
        let total = durations.reduce(0, +)
        // Fall: y = (x / t0)^2, reaching the target at slope 2 / t0.
        let t0 = durations[0] / total
        var pts = [Point(x: 0, y: 0, slopeOut: 0, influenceOut: 1.0 / 3)]
        var x = t0
        var slope = 2 / t0
        for i in 1...n {
            let w = durations[i] / total
            let height = pow(e, Double(2 * i))
            let rebound = 4 * height / w
            pts.append(Point(x: x, y: 1, slopeIn: slope, slopeOut: -rebound))
            pts.append(Point(x: x + w / 2, y: 1 - height))
            x += w; slope = rebound
        }
        pts.append(Point(x: 1, y: 1, slopeIn: slope))
        return GraphCurve(points: pts)
    }

    public static let builtIn: [(name: String, curve: GraphCurve)] = [
        ("Easy Ease", GraphCurve(x1: 0.333, y1: 0, x2: 0.667, y2: 1)),
        ("Deep Ease", GraphCurve(x1: 0.75, y1: 0, x2: 0.25, y2: 1)),
        ("Snap In", GraphCurve(x1: 0.05, y1: 0.9, x2: 0.15, y2: 1)),
        ("Slow Start", GraphCurve(x1: 0.85, y1: 0, x2: 0.8, y2: 0.3)),
        ("Whip", GraphCurve(x1: 0.95, y1: 0.02, x2: 0.05, y2: 0.98)),
        ("Anticipate", GraphCurve(x1: 0.4, y1: -0.45, x2: 0.5, y2: 1)),
        ("Overshoot", .overshoot(amount: 0.12, oscillations: 1, damping: 0.6)),
        ("Elastic", .overshoot(amount: 0.28, oscillations: 4, damping: 0.45)),
        ("Bounce", .bounce(count: 3, restitution: 0.5)),
    ]
}
