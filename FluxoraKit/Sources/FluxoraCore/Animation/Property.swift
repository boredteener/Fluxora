import Foundation

/// Temporal ease on one side of a keyframe: the speed at the keyframe and how far it reaches into the span.
public struct Ease: Codable, Hashable, Sendable {
    public static let minimumInfluence = 0.001
    /// Units per second.
    public var speed: Double
    /// Fraction of the neighbouring span. Editing keeps it in 0.001...1; splitting a curve may store more.
    public var influence: Double

    public init(speed: Double = 0, influence: Double = 1.0 / 3) {
        self.speed = speed
        self.influence = min(max(influence, Self.minimumInfluence), 3)
    }

    public static let easy = Ease(speed: 0, influence: 1.0 / 3)
}

public enum KeyInterpolation: String, Codable, Hashable, Sendable, CaseIterable {
    case linear, bezier, hold
}

public struct Keyframe: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    /// Seconds from the layer's start.
    public var time: Double
    public var value: [Double]
    public var incoming: KeyInterpolation
    public var outgoing: KeyInterpolation
    public var easeIn: [Ease]
    public var easeOut: [Ease]
    /// When true, moving one handle keeps the other side at the same speed.
    public var isContinuous: Bool
    /// Motion path tangents relative to the value. Only used by positions.
    public var tangentIn: [Double]?
    public var tangentOut: [Double]?

    public init(id: UUID = UUID(), time: Double, value: [Double],
                incoming: KeyInterpolation = .linear, outgoing: KeyInterpolation = .linear,
                easeIn: [Ease]? = nil, easeOut: [Ease]? = nil, isContinuous: Bool = true,
                tangentIn: [Double]? = nil, tangentOut: [Double]? = nil) {
        self.id = id
        self.time = time
        self.value = value
        self.incoming = incoming
        self.outgoing = outgoing
        self.easeIn = easeIn ?? Array(repeating: .easy, count: value.count)
        self.easeOut = easeOut ?? Array(repeating: .easy, count: value.count)
        self.isContinuous = isContinuous
        self.tangentIn = tangentIn
        self.tangentOut = tangentOut
    }

    func ease(in dimension: Int) -> Ease { easeIn.indices.contains(dimension) ? easeIn[dimension] : (easeIn.first ?? .easy) }
    func ease(out dimension: Int) -> Ease { easeOut.indices.contains(dimension) ? easeOut[dimension] : (easeOut.first ?? .easy) }
}

/// What a property does outside its keyframed range.
public enum Extrapolation: String, Codable, Hashable, Sendable, CaseIterable {
    case hold, cycle, pingPong, offset, continueSpeed

    public var title: String {
        switch self {
        case .hold: return "Hold"
        case .cycle: return "Loop"
        case .pingPong: return "Ping-pong"
        case .offset: return "Loop and offset"
        case .continueSpeed: return "Continue"
        }
    }
}

/// Any animatable value: one to four numbers, or a flat list of points for curves.
public struct Property: Codable, Hashable, Sendable {
    /// Used when there are no keyframes.
    public var base: [Double]
    public private(set) var keyframes: [Keyframe]
    public var expression: String?
    public var isExpressionEnabled: Bool
    public var before: Extrapolation
    public var after: Extrapolation
    /// Positions only: move along a curved motion path instead of easing each axis on its own.
    public var usesMotionPath: Bool

    /// Two keyframes closer than this are treated as the same keyframe.
    public static let timeTolerance = 1e-4

    public init(_ base: [Double], keyframes: [Keyframe] = [], expression: String? = nil,
                before: Extrapolation = .hold, after: Extrapolation = .hold, usesMotionPath: Bool = false) {
        self.base = base
        self.keyframes = keyframes.sorted { $0.time < $1.time }
        self.expression = expression
        self.isExpressionEnabled = expression != nil
        self.before = before
        self.after = after
        self.usesMotionPath = usesMotionPath
    }

    public init(_ scalar: Double) { self.init([scalar]) }

    enum CodingKeys: String, CodingKey { case base = "v", keyframes = "k", expression = "x", isExpressionEnabled = "xe", before = "b", after = "a", usesMotionPath = "p" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        base = try c.decode([Double].self, forKey: .base)
        keyframes = (try c.decodeIfPresent([Keyframe].self, forKey: .keyframes) ?? []).sorted { $0.time < $1.time }
        expression = try c.decodeIfPresent(String.self, forKey: .expression)
        isExpressionEnabled = try c.decodeIfPresent(Bool.self, forKey: .isExpressionEnabled) ?? (expression != nil)
        before = try c.decodeIfPresent(Extrapolation.self, forKey: .before) ?? .hold
        after = try c.decodeIfPresent(Extrapolation.self, forKey: .after) ?? .hold
        usesMotionPath = try c.decodeIfPresent(Bool.self, forKey: .usesMotionPath) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(base, forKey: .base)
        if !keyframes.isEmpty { try c.encode(keyframes, forKey: .keyframes) }
        if let expression { try c.encode(expression, forKey: .expression); try c.encode(isExpressionEnabled, forKey: .isExpressionEnabled) }
        if before != .hold { try c.encode(before, forKey: .before) }
        if after != .hold { try c.encode(after, forKey: .after) }
        if usesMotionPath { try c.encode(true, forKey: .usesMotionPath) }
    }

    public var dimensions: Int { keyframes.first?.value.count ?? base.count }
    public var isAnimated: Bool { !keyframes.isEmpty }
    public var hasActiveExpression: Bool { isExpressionEnabled && !(expression ?? "").isEmpty }
    /// True when the value can differ between two times.
    public var varies: Bool { keyframes.count > 1 || hasActiveExpression }

    // MARK: Evaluation

    /// The eased span that starts at keyframe `index`, or nil for hold spans and the last keyframe.
    public func segment(_ index: Int, dimension d: Int) -> CubicSegment? {
        guard index >= 0, index + 1 < keyframes.count else { return nil }
        let a = keyframes[index], b = keyframes[index + 1]
        guard a.outgoing != .hold, a.value.indices.contains(d), b.value.indices.contains(d) else { return nil }
        let dt = b.time - a.time
        let linear = Ease(speed: dt > 0 ? (b.value[d] - a.value[d]) / dt : 0, influence: 1.0 / 3)
        return CubicSegment(t0: a.time, v0: a.value[d], out: a.outgoing == .bezier ? a.ease(out: d) : linear,
                            t1: b.time, v1: b.value[d], in: b.incoming == .bezier ? b.ease(in: d) : linear)
    }

    /// Index of the last keyframe at or before `time`.
    public func keyframeIndex(atOrBefore time: Double) -> Int? {
        var lo = 0, hi = keyframes.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if keyframes[mid].time <= time { lo = mid + 1 } else { hi = mid }
        }
        return lo > 0 ? lo - 1 : nil
    }

    /// Keyframed value, ignoring any expression.
    public func value(at time: Double) -> [Double] {
        guard let first = keyframes.first, let last = keyframes.last else { return base }
        guard keyframes.count > 1 else { return first.value }
        if time < first.time { return extrapolated(time, first: first, last: last, mode: before) }
        if time >= last.time {
            return time == last.time ? last.value : extrapolated(time, first: first, last: last, mode: after)
        }
        return interpolated(time)
    }

    public func scalar(at time: Double) -> Double { value(at: time).first ?? 0 }

    private func interpolated(_ time: Double) -> [Double] {
        let i = keyframeIndex(atOrBefore: time) ?? 0
        let a = keyframes[i]
        guard i + 1 < keyframes.count, a.outgoing != .hold else { return a.value }
        if usesMotionPath, a.value.count >= 2 { return pathValue(segment: i, time: time) }
        return a.value.indices.map { segment(i, dimension: $0)?.value(at: time) ?? a.value[$0] }
    }

    private func extrapolated(_ time: Double, first: Keyframe, last: Keyframe, mode: Extrapolation) -> [Double] {
        let edge = time < first.time ? first : last
        let span = last.time - first.time
        guard span > 0 else { return edge.value }
        let cycle = ((time - first.time) / span).rounded(.down)
        let local = time - first.time - cycle * span
        switch mode {
        case .hold:
            return edge.value
        case .cycle:
            return interpolated(first.time + local)
        case .pingPong:
            let odd = abs(cycle.truncatingRemainder(dividingBy: 2)) == 1
            let t = first.time + (odd ? span - local : local)
            return t >= last.time ? last.value : interpolated(t)
        case .offset:
            let v = interpolated(first.time + local)
            return v.indices.map { v[$0] + cycle * (last.value[$0] - first.value[$0]) }
        case .continueSpeed:
            let s = speedVector(at: time < first.time ? first.time : last.time, fromLeft: time >= last.time)
            return edge.value.indices.map { edge.value[$0] + s[$0] * (time - edge.time) }
        }
    }

    /// Rate of change for each dimension, in units per second.
    public func speedVector(at time: Double, fromLeft: Bool = false) -> [Double] {
        guard keyframes.count > 1 else { return Array(repeating: 0, count: dimensions) }
        var i = keyframeIndex(atOrBefore: time) ?? 0
        if fromLeft, i > 0, abs(keyframes[i].time - time) < 1e-9 { i -= 1 }
        i = min(i, keyframes.count - 2)
        if usesMotionPath, dimensions >= 2 {
            let h = 1e-4
            let lo = max(keyframes[i].time, time - h), hi = min(keyframes[i + 1].time, time + h)
            guard hi > lo, keyframes[i].outgoing != .hold else { return Array(repeating: 0, count: dimensions) }
            let a = pathValue(segment: i, time: lo), b = pathValue(segment: i, time: hi)
            return a.indices.map { (b[$0] - a[$0]) / (hi - lo) }
        }
        return (0..<dimensions).map { segment(i, dimension: $0)?.speed(at: time) ?? 0 }
    }

    /// Area under the curve between two times. This is how a speed graph becomes source time.
    public func integral(from start: Double, to end: Double, dimension d: Int = 0) -> Double {
        if end < start { return -integral(from: end, to: start, dimension: d) }
        return cumulative(end, d) - cumulative(start, d)
    }

    /// Signed area measured from the first keyframe.
    private func cumulative(_ time: Double, _ d: Int) -> Double {
        guard let first = keyframes.first, let last = keyframes.last else { return base[d] * time }
        if time <= first.time || keyframes.count == 1 { return first.value[d] * (time - first.time) }
        var total = 0.0
        for i in 0..<(keyframes.count - 1) {
            let a = keyframes[i], b = keyframes[i + 1]
            if time <= a.time { return total }
            let end = min(time, b.time)
            if let s = segment(i, dimension: d) { total += s.integral(to: end) } else { total += a.value[d] * (end - a.time) }
        }
        if time > last.time { total += last.value[d] * (time - last.time) }
        return total
    }

    // MARK: Motion path

    /// Position on the curved path between two keyframes, eased by distance travelled so speed stays even
    /// around tight bends.
    private func pathValue(segment i: Int, time: Double) -> [Double] {
        let path = MotionPathSpan(from: keyframes[i], to: keyframes[i + 1])
        guard keyframes[i + 1].time > keyframes[i].time, path.length > 1e-9 else { return keyframes[i].value }
        return path.point(atDistance: travel(i, length: path.length).value(at: time))
    }

    /// Distance covered over one span of a curved path.
    private func travel(_ i: Int, length: Double) -> CubicSegment {
        let a = keyframes[i], b = keyframes[i + 1], average = length / max(b.time - a.time, 1e-9)
        let out = a.outgoing == .bezier ? a.ease(out: 0) : Ease(speed: average)
        let inc = b.incoming == .bezier ? b.ease(in: 0) : Ease(speed: average)
        return CubicSegment(t0: a.time, v0: 0, out: out, t1: b.time, v1: length, in: inc)
    }

    /// True when one speed is shared by all axes, because the value follows a curved path.
    public var sharesSpeed: Bool { usesMotionPath && dimensions >= 2 }

    /// The eased curve of a span as the graph editor edits it. On a curved path it is the distance travelled.
    public func graphSegment(_ i: Int, dimension d: Int) -> CubicSegment? {
        guard sharesSpeed else { return segment(i, dimension: d) }
        guard i >= 0, i + 1 < keyframes.count, keyframes[i].outgoing != .hold else { return nil }
        return travel(i, length: pathLength(i))
    }

    public func pathLength(_ i: Int) -> Double { MotionPathSpan(from: keyframes[i], to: keyframes[i + 1]).length }

    /// Evenly sampled motion path for drawing over the preview.
    public func sampledMotionPath(stepsPerSpan: Int = 24) -> [[Double]] {
        guard keyframes.count > 1, let last = keyframes.last else { return keyframes.map(\.value) }
        var out: [[Double]] = []
        for i in 0..<(keyframes.count - 1) {
            if usesMotionPath {
                let span = MotionPathSpan(from: keyframes[i], to: keyframes[i + 1])
                for s in 0..<stepsPerSpan { out.append(span.point(atDistance: span.length * Double(s) / Double(stepsPerSpan))) }
            } else {
                let a = keyframes[i].time, b = keyframes[i + 1].time
                for s in 0..<stepsPerSpan { out.append(value(at: a + (b - a) * Double(s) / Double(stepsPerSpan))) }
            }
        }
        out.append(last.value)
        return out
    }

    // MARK: Editing

    public func keyframe(near time: Double, tolerance: Double = Property.timeTolerance) -> Keyframe? {
        keyframes.min { abs($0.time - time) < abs($1.time - time) }.flatMap { abs($0.time - time) <= tolerance ? $0 : nil }
    }

    /// Sets the value: updates or adds a keyframe when animated, otherwise changes the base value.
    public mutating func set(_ value: [Double], at time: Double) {
        if isAnimated { addKeyframe(at: time, value: value) } else { base = value }
    }

    /// Adds a keyframe. When one is added on an existing curve at its current value, the neighbouring
    /// handles are split so the animation does not change shape.
    @discardableResult
    public mutating func addKeyframe(at time: Double, value newValue: [Double]? = nil,
                                     tolerance: Double = Property.timeTolerance) -> UUID {
        if let existing = keyframe(near: time, tolerance: tolerance), let i = keyframes.firstIndex(where: { $0.id == existing.id }) {
            if let newValue { keyframes[i].value = newValue }
            return existing.id
        }
        let current = value(at: time)
        let v = newValue ?? current
        var key = Keyframe(time: time, value: v)
        if let i = keyframeIndex(atOrBefore: time), i + 1 < keyframes.count {
            if keyframes[i].outgoing == .hold {
                key.outgoing = .hold
            } else if keyframes[i].outgoing == .bezier || keyframes[i + 1].incoming == .bezier, !usesMotionPath {
                key.incoming = .bezier; key.outgoing = .bezier
                for d in v.indices {
                    guard let s = segment(i, dimension: d) else { continue }
                    let (l, r) = s.split(at: time)
                    keyframes[i].easeOut[d] = l.outgoingEase
                    key.easeIn[d] = l.incomingEase
                    key.easeOut[d] = r.outgoingEase
                    keyframes[i + 1].easeIn[d] = r.incomingEase
                }
                keyframes[i].outgoing = .bezier
                keyframes[i + 1].incoming = .bezier
            }
        }
        keyframes.append(key)
        sort()
        return key.id
    }

    public mutating func removeKeyframes(_ ids: Set<UUID>, fallback time: Double? = nil) {
        let keep = value(at: time ?? keyframes.first?.time ?? 0)
        keyframes.removeAll { ids.contains($0.id) }
        if keyframes.isEmpty { base = keep }
    }

    public mutating func removeAllKeyframes(keepingValueAt time: Double) {
        base = value(at: time)
        keyframes = []
    }

    public mutating func updateKeyframe(_ id: UUID, _ change: (inout Keyframe) -> Void) {
        guard let i = keyframes.firstIndex(where: { $0.id == id }) else { return }
        change(&keyframes[i])
        sort()
    }

    public mutating func replaceKeyframes(_ new: [Keyframe]) {
        keyframes = new
        sort()
    }

    /// Moves keyframes in time. Keyframes that land on an unselected one replace it.
    public mutating func moveKeyframes(_ ids: Set<UUID>, by delta: Double) {
        for i in keyframes.indices where ids.contains(keyframes[i].id) { keyframes[i].time += delta }
        let moved = keyframes.filter { ids.contains($0.id) }.map(\.time)
        keyframes.removeAll { k in !ids.contains(k.id) && moved.contains { abs($0 - k.time) < Self.timeTolerance } }
        sort()
    }

    /// Scales keyframe times about a pivot, keeping the look of the ease by scaling speeds to match.
    public mutating func stretchKeyframes(_ ids: Set<UUID>, about pivot: Double, by factor: Double) {
        guard factor > 1e-6 else { return }
        for i in keyframes.indices where ids.contains(keyframes[i].id) {
            keyframes[i].time = pivot + (keyframes[i].time - pivot) * factor
            for d in keyframes[i].easeIn.indices { keyframes[i].easeIn[d].speed /= factor }
            for d in keyframes[i].easeOut.indices { keyframes[i].easeOut[d].speed /= factor }
        }
        sort()
    }

    public mutating func reverseKeyframes(_ ids: Set<UUID>) {
        let chosen = keyframes.filter { ids.contains($0.id) }
        guard chosen.count > 1, let lo = chosen.first?.time, let hi = chosen.last?.time else { return }
        for i in keyframes.indices where ids.contains(keyframes[i].id) {
            var k = keyframes[i]
            k.time = lo + hi - k.time
            swap(&k.incoming, &k.outgoing)
            let oldIn = k.easeIn
            k.easeIn = k.easeOut.map { Ease(speed: -$0.speed, influence: $0.influence) }
            k.easeOut = oldIn.map { Ease(speed: -$0.speed, influence: $0.influence) }
            swap(&k.tangentIn, &k.tangentOut)
            keyframes[i] = k
        }
        sort()
    }

    private mutating func sort() { keyframes.sort { $0.time < $1.time } }
}

/// Cubic motion path between two position keyframes with an arc length table.
struct MotionPathSpan {
    let p0, p1, p2, p3: [Double]
    let table: [Double]
    var length: Double { table.last ?? 0 }
    private static let steps = 64

    init(from a: Keyframe, to b: Keyframe) {
        p0 = a.value; p3 = b.value
        let third = a.value.indices.map { (b.value[$0] - a.value[$0]) / 3 }
        p1 = a.value.indices.map { a.value[$0] + ((a.tangentOut?.indices.contains($0) ?? false) ? a.tangentOut![$0] : third[$0]) }
        p2 = b.value.indices.map { b.value[$0] + ((b.tangentIn?.indices.contains($0) ?? false) ? b.tangentIn![$0] : -third[$0]) }
        var lengths = [0.0], total = 0.0, previous = a.value
        for s in 1...Self.steps {
            let u = Double(s) / Double(Self.steps)
            let p = Self.eval(p0, p1, p2, p3, u)
            total += zip(p, previous).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) }.squareRoot()
            lengths.append(total)
            previous = p
        }
        table = lengths
    }

    static func eval(_ a: [Double], _ b: [Double], _ c: [Double], _ d: [Double], _ u: Double) -> [Double] {
        a.indices.map { CubicSegment.bezier(a[$0], b[$0], c[$0], d[$0], u) }
    }

    /// Distances outside the path continue along its end tangents, so overshoot curves stay smooth.
    func point(atDistance s: Double) -> [Double] {
        guard length > 0 else { return p0 }
        if s < 0 { return extend(from: p0, toward: p1, fallback: p3, by: s) }
        if s > length { return extend(from: p3, toward: p2, fallback: p0, by: length - s) }
        var lo = 0, hi = table.count - 1
        while hi - lo > 1 { let m = (lo + hi) / 2; if table[m] <= s { lo = m } else { hi = m } }
        let f = table[hi] > table[lo] ? (s - table[lo]) / (table[hi] - table[lo]) : 0
        return Self.eval(p0, p1, p2, p3, (Double(lo) + f) / Double(Self.steps))
    }

    private func extend(from p: [Double], toward q: [Double], fallback: [Double], by s: Double) -> [Double] {
        var d = p.indices.map { q[$0] - p[$0] }
        var n = d.reduce(0) { $0 + $1 * $1 }.squareRoot()
        if n < 1e-9 { d = p.indices.map { fallback[$0] - p[$0] }; n = d.reduce(0) { $0 + $1 * $1 }.squareRoot() }
        guard n > 1e-9 else { return p }
        return p.indices.map { p[$0] + d[$0] / n * s }
    }
}
