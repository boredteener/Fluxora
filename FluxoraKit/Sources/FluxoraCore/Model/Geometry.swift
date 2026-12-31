import Foundation
import simd

public typealias Vec2 = SIMD2<Double>

public struct PathVertex: Codable, Hashable, Sendable {
    public var point: Vec2
    /// Tangents relative to the point.
    public var inTangent: Vec2
    public var outTangent: Vec2

    public init(_ point: Vec2, in inTangent: Vec2 = .zero, out outTangent: Vec2 = .zero) {
        self.point = point; self.inTangent = inTangent; self.outTangent = outTangent
    }
}

/// Bézier outline used by masks, shapes, text paths and motion paths.
public struct BezierPath: Codable, Hashable, Sendable {
    public var vertices: [PathVertex]
    public var isClosed: Bool

    public init(vertices: [PathVertex] = [], isClosed: Bool = true) {
        self.vertices = vertices; self.isClosed = isClosed
    }

    static let kappa = 0.5522847498307936

    public static func rectangle(x: Double, y: Double, width: Double, height: Double, radius: Double = 0) -> BezierPath {
        let r = min(max(radius, 0), min(width, height) / 2)
        if r < 1e-6 {
            return BezierPath(vertices: [PathVertex([x, y]), PathVertex([x + width, y]), PathVertex([x + width, y + height]), PathVertex([x, y + height])])
        }
        let k = r * kappa, x1 = x + width, y1 = y + height
        return BezierPath(vertices: [
            PathVertex([x + r, y], in: [-k, 0]), PathVertex([x1 - r, y], out: [k, 0]),
            PathVertex([x1, y + r], in: [0, -k]), PathVertex([x1, y1 - r], out: [0, k]),
            PathVertex([x1 - r, y1], in: [k, 0]), PathVertex([x + r, y1], out: [-k, 0]),
            PathVertex([x, y1 - r], in: [0, k]), PathVertex([x, y + r], out: [0, -k]),
        ])
    }

    public static func ellipse(center c: Vec2, radius r: Vec2) -> BezierPath {
        let k = r * kappa
        return BezierPath(vertices: [
            PathVertex([c.x, c.y - r.y], in: [-k.x, 0], out: [k.x, 0]),
            PathVertex([c.x + r.x, c.y], in: [0, -k.y], out: [0, k.y]),
            PathVertex([c.x, c.y + r.y], in: [k.x, 0], out: [-k.x, 0]),
            PathVertex([c.x - r.x, c.y], in: [0, k.y], out: [0, -k.y]),
        ])
    }

    public static func star(center c: Vec2, points n: Int, outer: Double, inner: Double, rotation: Double = 0,
                            outerRoundness: Double = 0, innerRoundness: Double = 0) -> BezierPath {
        let count = max(3, n) * 2
        let vertices = (0..<count).map { i -> PathVertex in
            let isOuter = i % 2 == 0
            return radialVertex(c, angle: rotation + Double(i) * .pi / Double(count / 2), radius: isOuter ? outer : inner,
                                roundness: isOuter ? outerRoundness : innerRoundness, count: count)
        }
        return BezierPath(vertices: vertices)
    }

    public static func polygon(center c: Vec2, sides n: Int, radius: Double, rotation: Double = 0, roundness: Double = 0) -> BezierPath {
        let count = max(3, n)
        return BezierPath(vertices: (0..<count).map {
            radialVertex(c, angle: rotation + Double($0) * 2 * .pi / Double(count), radius: radius, roundness: roundness, count: count)
        })
    }

    private static func radialVertex(_ c: Vec2, angle: Double, radius: Double, roundness: Double, count: Int) -> PathVertex {
        let a = angle - .pi / 2
        let direction = Vec2(cos(a), sin(a)), along = Vec2(-direction.y, direction.x)
        let reach = roundness * radius * 2 * .pi / Double(count) / 3 * 2
        return PathVertex(c + direction * radius, in: -along * reach, out: along * reach)
    }

    public var segmentCount: Int { vertices.count < 2 ? 0 : (isClosed ? vertices.count : vertices.count - 1) }

    public func controlPoints(_ i: Int) -> (Vec2, Vec2, Vec2, Vec2) {
        let a = vertices[i], b = vertices[(i + 1) % vertices.count]
        return (a.point, a.point + a.outTangent, b.point + b.inTangent, b.point)
    }

    public func point(segment i: Int, _ u: Double) -> Vec2 {
        let (a, b, c, d) = controlPoints(i), w = 1 - u
        return a * (w * w * w) + b * (3 * w * w * u) + c * (3 * w * u * u) + d * (u * u * u)
    }

    /// Polyline within `tolerance` of the curve.
    public func flattened(tolerance: Double = 0.25) -> [Vec2] {
        guard segmentCount > 0 else { return vertices.map(\.point) }
        var out = [vertices[0].point]
        for i in 0..<segmentCount {
            let (a, b, c, d) = controlPoints(i)
            // Upper bound on the distance from the chord for a uniform subdivision.
            let bend = max(simd_length(a - 2 * b + c), simd_length(b - 2 * c + d))
            let steps = min(max(Int((0.75 * bend / max(tolerance, 1e-4)).squareRoot().rounded(.up)), 1), 96)
            for s in 1...steps { out.append(point(segment: i, Double(s) / Double(steps))) }
        }
        if isClosed, out.count > 1 { out.removeLast() }
        return out
    }

    public var bounds: (min: Vec2, max: Vec2) {
        let pts = flattened(tolerance: 1)
        guard let f = pts.first else { return (.zero, .zero) }
        return pts.reduce((f, f)) { (simd_min($0.0, $1), simd_max($0.1, $1)) }
    }

    public func transformed(_ f: (Vec2) -> Vec2) -> BezierPath {
        BezierPath(vertices: vertices.map {
            let p = f($0.point)
            return PathVertex(p, in: f($0.point + $0.inTangent) - p, out: f($0.point + $0.outTangent) - p)
        }, isClosed: isClosed)
    }

    /// Adds a vertex without changing the outline.
    public mutating func insertVertex(segment i: Int, at u: Double) {
        let (a, b, c, d) = controlPoints(i), next = (i + 1) % vertices.count
        let ab = a + (b - a) * u, bc = b + (c - b) * u, cd = c + (d - c) * u
        let abc = ab + (bc - ab) * u, bcd = bc + (cd - bc) * u, m = abc + (bcd - abc) * u
        vertices[i].outTangent = ab - a
        vertices[next].inTangent = cd - d
        vertices.insert(PathVertex(m, in: abc - m, out: bcd - m), at: i + 1)
    }

    /// Closest place on the outline.
    public func nearest(to p: Vec2) -> (segment: Int, u: Double, distance: Double)? {
        var best: (Int, Double, Double)?
        for i in 0..<segmentCount {
            for s in 0...32 {
                let u = Double(s) / 32, d = simd_distance(point(segment: i, u), p)
                if best == nil || d < best!.2 { best = (i, u, d) }
            }
        }
        return best.map { ($0.0, $0.1, $0.2) }
    }

    /// Gives a vertex smooth handles that follow its neighbours.
    public mutating func smoothVertex(_ i: Int) {
        guard vertices.count > 2, vertices.indices.contains(i) else { return }
        let n = vertices.count
        let previous = vertices[(i + n - 1) % n].point, next = vertices[(i + 1) % n].point, p = vertices[i].point
        let direction = next - previous
        guard simd_length(direction) > 1e-9 else { return }
        let unit = simd_normalize(direction)
        vertices[i].inTangent = -unit * simd_distance(p, previous) / 3
        vertices[i].outTangent = unit * simd_distance(p, next) / 3
    }

    func interpolated(to other: BezierPath, _ t: Double) -> BezierPath {
        guard other.vertices.count == vertices.count else { return t < 1 ? self : other }
        return BezierPath(vertices: zip(vertices, other.vertices).map {
            PathVertex($0.point + ($1.point - $0.point) * t, in: $0.inTangent + ($1.inTangent - $0.inTangent) * t,
                       out: $0.outTangent + ($1.outTangent - $0.outTangent) * t)
        }, isClosed: isClosed)
    }
}

/// Arc length lookup along a flattened path.
public struct PathMeasure: Sendable {
    public let points: [Vec2]
    private let lengths: [Double]
    public var length: Double { lengths.last ?? 0 }

    public init(_ path: BezierPath, tolerance: Double = 0.1) {
        var pts = path.flattened(tolerance: tolerance)
        if path.isClosed, let f = pts.first { pts.append(f) }
        points = pts
        var total = 0.0, l = [0.0]
        for i in pts.indices.dropFirst() { total += simd_distance(pts[i], pts[i - 1]); l.append(total) }
        lengths = l
    }

    /// Point and unit direction at a distance from the start. Continues straight past either end.
    public func sample(at distance: Double) -> (point: Vec2, direction: Vec2) {
        guard points.count > 1, length > 0 else { return (points.first ?? .zero, [1, 0]) }
        var lo = 0, hi = lengths.count - 1
        while hi - lo > 1 { let m = (lo + hi) / 2; if lengths[m] <= distance { lo = m } else { hi = m } }
        let span = max(lengths[hi] - lengths[lo], 1e-12)
        let direction = (points[hi] - points[lo]) / span
        return (points[lo] + direction * (distance - lengths[lo]), direction)
    }
}

/// A path whose shape is keyframed. A timing property runs 0, 1, 2... through the stored shapes, so path
/// animation uses exactly the same graph editor and easing as every other property.
public struct AnimatedPath: Codable, Hashable, Sendable {
    public var shapes: [BezierPath]
    /// Value n means shape n. Fractions blend towards the next shape.
    public var timing: Property

    public init(_ path: BezierPath) { shapes = [path]; timing = Property(0) }

    public var isAnimated: Bool { timing.isAnimated }

    public func path(at time: Double) -> BezierPath {
        guard shapes.count > 1 else { return shapes.first ?? BezierPath() }
        let v = timing.scalar(at: time)
        let i = min(max(Int(v.rounded(.down)), 0), shapes.count - 2)
        return shapes[i].interpolated(to: shapes[i + 1], v - Double(i))
    }

    public mutating func startAnimating(at time: Double) {
        guard !isAnimated else { return }
        shapes = [path(at: time)]
        timing.addKeyframe(at: time, value: [0])
    }

    public mutating func set(_ path: BezierPath, at time: Double) {
        guard isAnimated else { shapes = [path]; return }
        if let k = timing.keyframe(near: time) {
            shapes[Int(k.value[0])] = path
            return
        }
        let index = timing.keyframes.filter { $0.time < time }.count
        shapes.insert(path, at: index)
        timing.replaceKeyframes(timing.keyframes.map {
            var k = $0
            if k.time > time { k.value[0] += 1 }
            return k
        } + [Keyframe(time: time, value: [Double(index)])])
    }

    public mutating func removeKeyframe(_ id: UUID) {
        guard let k = timing.keyframes.first(where: { $0.id == id }) else { return }
        let index = Int(k.value[0])
        if shapes.count > 1 { shapes.remove(at: index) }
        timing.replaceKeyframes(timing.keyframes.filter { $0.id != id }.map {
            var k = $0
            if Int(k.value[0]) > index { k.value[0] -= 1 }
            return k
        })
        if timing.keyframes.isEmpty { timing.base = [0] }
    }

    /// Applies an edit to every stored shape, for adding or removing vertices consistently.
    public mutating func editAllShapes(_ change: (inout BezierPath) -> Void) {
        for i in shapes.indices { change(&shapes[i]) }
    }
}

// MARK: - Matrices

public extension simd_double4x4 {
    static let identity = matrix_identity_double4x4

    static func translation(_ x: Double, _ y: Double, _ z: Double = 0) -> simd_double4x4 {
        simd_double4x4(columns: ([1, 0, 0, 0], [0, 1, 0, 0], [0, 0, 1, 0], [x, y, z, 1]))
    }

    static func scale(_ x: Double, _ y: Double, _ z: Double = 1) -> simd_double4x4 {
        simd_double4x4(diagonal: [x, y, z, 1])
    }

    /// Rotations in degrees. Positive Z is clockwise on screen because Y points down.
    static func rotationX(_ degrees: Double) -> simd_double4x4 {
        let c = cos(degrees * .pi / 180), s = sin(degrees * .pi / 180)
        return simd_double4x4(columns: ([1, 0, 0, 0], [0, c, s, 0], [0, -s, c, 0], [0, 0, 0, 1]))
    }

    static func rotationY(_ degrees: Double) -> simd_double4x4 {
        let c = cos(degrees * .pi / 180), s = sin(degrees * .pi / 180)
        return simd_double4x4(columns: ([c, 0, -s, 0], [0, 1, 0, 0], [s, 0, c, 0], [0, 0, 0, 1]))
    }

    static func rotationZ(_ degrees: Double) -> simd_double4x4 {
        let c = cos(degrees * .pi / 180), s = sin(degrees * .pi / 180)
        return simd_double4x4(columns: ([c, s, 0, 0], [-s, c, 0, 0], [0, 0, 1, 0], [0, 0, 0, 1]))
    }

    /// Slants along an axis. Both in degrees.
    static func skew(_ amount: Double, axis: Double) -> simd_double4x4 {
        var shear = matrix_identity_double4x4
        shear.columns.1.x = -tan(amount * .pi / 180)
        return rotationZ(axis) * shear * rotationZ(-axis)
    }

    func project(_ p: SIMD3<Double>) -> SIMD3<Double> {
        let v = self * SIMD4(p.x, p.y, p.z, 1)
        let w = abs(v.w) < 1e-9 ? 1e-9 : v.w
        return SIMD3(v.x / w, v.y / w, v.z / w)
    }

    func project(_ p: Vec2) -> Vec2 {
        let v = project(SIMD3(p.x, p.y, 0))
        return Vec2(v.x, v.y)
    }
}
