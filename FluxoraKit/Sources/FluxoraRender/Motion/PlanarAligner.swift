import Foundation
import simd
import FluxoraCore

/// Lines up an area of one picture with another picture by comparing all of its pixels at once.
///
/// Single points slide along edges. An area as a whole does not, because its edges run in different directions. Measuring
/// every frame against the same reference picture also keeps small errors from adding up over a long shot.
/// (Inverse compositional image alignment after Baker and Matthews.)
final class PlanarAligner {
    enum Model { case similarity, perspective }

    private struct Level {
        /// Size of this picture relative to the full one.
        var k: Double
        var x: [Double] = []
        var y: [Double] = []
        var value: [Double] = []
        /// How the brightness of each sample reacts to each unknown, one sample after the other.
        var slope: [Double] = []
    }

    private let model: Model
    private let unknowns: Int
    private var levels: [Level] = []
    /// Centre and half size of the area. Positions inside run from -1 to 1, which keeps the equations accurate.
    private let centre: Vec2
    private let radius: Double

    /// Nil when the area is too small or has nothing to hold on to.
    init?(_ image: GrayImage, from low: Vec2, to high: Vec2, model: Model, inside: (Vec2) -> Bool) {
        self.model = model
        unknowns = model == .similarity ? 4 : 8
        centre = (low + high) / 2
        radius = max(simd_reduce_max(high - low) / 2, 1)
        for (n, g) in image.pyramid.prefix(4).enumerated() {
            let k = pow(0.5, Double(n)), a = simd_max(low * k, Vec2(1, 1)), b = simd_min(high * k, Vec2(Double(g.width) - 2, Double(g.height) - 2)), size = b - a
            guard size.x >= 9, size.y >= 9 else { break }
            let step = max(1, Int((size.x * size.y / 5000).squareRoot()))
            var l = Level(k: k)
            for y in stride(from: Int(a.y.rounded(.up)), through: Int(b.y), by: step) {
                for x in stride(from: Int(a.x.rounded(.up)), through: Int(b.x), by: step) {
                    let full = Vec2(Double(x), Double(y)) / k
                    guard inside(full) else { continue }
                    let i = y * g.width + x, p = (full - centre) / radius, toUnit = k * radius
                    let gx = Double(g.data[i + 1] - g.data[i - 1]) / 2 * toUnit, gy = Double(g.data[i + g.width] - g.data[i - g.width]) / 2 * toUnit
                    l.x.append(p.x); l.y.append(p.y); l.value.append(Double(g.data[i]))
                    if model == .similarity { l.slope += [gx * p.x + gy * p.y, gy * p.x - gx * p.y, gx, gy] }
                    else { let s = gx * p.x + gy * p.y; l.slope += [gx * p.x, gx * p.y, gx, gy * p.x, gy * p.y, gy, -s * p.x, -s * p.y] }
                }
            }
            guard l.value.count >= 40 else { break }
            levels.append(l)
        }
        guard !levels.isEmpty else { return nil }
    }

    /// Finds the matrix that takes pixels of the reference picture to pixels of `image`, starting from a guess.
    /// The score is the correlation of the two areas, where 1 means they look the same.
    func align(_ image: GrayImage, start: simd_double3x3) -> (matrix: simd_double3x3, score: Double)? {
        let toPixels = simd_double3x3(columns: ([radius, 0, 0], [0, radius, 0], [centre.x, centre.y, 1]))
        var m = start * toPixels, score = 0.0
        for (n, l) in levels.enumerated().reversed() where n < image.pyramid.count {
            let g = image.pyramid[n], count = l.value.count
            var now = [Double](repeating: 0, count: count), weight = [Double](repeating: 1, count: count), error = now
            for round in 0..<(n == levels.count - 1 ? 30 : 15) {
                guard let share = sample(g, l, m, into: &now), share > 0.3 else { return nil }
                // Brightness and contrast may change between the pictures, so both are brought to the same level first.
                var w = 0.0, a = 0.0, b = 0.0
                for i in 0..<count where now[i] >= 0 { w += weight[i]; a += weight[i] * now[i]; b += weight[i] * l.value[i] }
                guard w > 1 else { return nil }
                a /= w; b /= w
                var aa = 0.0, bb = 0.0
                for i in 0..<count where now[i] >= 0 { let p = now[i] - a, q = l.value[i] - b; aa += weight[i] * p * p; bb += weight[i] * q * q }
                let gain = min(max((bb / max(aa, 1e-6)).squareRoot(), 0.4), 2.5)
                var sizes: [Double] = []
                sizes.reserveCapacity(count / 3 + 1)
                for i in 0..<count { error[i] = now[i] >= 0 ? (now[i] - a) * gain + b - l.value[i] : 0; if i % 3 == 0, now[i] >= 0 { sizes.append(abs(error[i])) } }
                sizes.sort()
                // Pixels that fit much worse than the others belong to something passing in front.
                let limit = max((sizes.isEmpty ? 0 : sizes[sizes.count / 2]) * 1.4826 * 3, 3)
                for i in 0..<count { let e = error[i] / limit; weight[i] = now[i] >= 0 ? 1 / ((1 + e * e) * (1 + e * e)) : 0 }
                guard let change = solve(l, error, weight) else { return nil }
                m = m * change.inverse
                m = m * (1 / (abs(m.columns.2.z) < 1e-9 ? 1e-9 : m.columns.2.z))
                let moved = [Vec2(-1, -1), Vec2(1, 1), Vec2(1, -1), Vec2(-1, 1)].map { simd_distance(RobustFit.project(change, $0), $0) }.max()! * radius * l.k
                guard moved.isFinite, moved < 200 else { return nil }
                if moved < 0.004, round > 1 { break }
            }
            if n == 0 { _ = sample(g, l, m, into: &now); score = Self.correlation(now, l.value) }
        }
        let size = simd_determinant(simd_double2x2(columns: (Vec2(m.columns.0.x, m.columns.0.y), Vec2(m.columns.1.x, m.columns.1.y)))) / (radius * radius)
        guard size > 0.02, size < 50 else { return nil }
        return (m * toPixels.inverse, score)
    }

    /// Reads the picture at the moved positions. Samples outside become -1. Returns how many were inside.
    private func sample(_ g: GrayImage, _ l: Level, _ m: simd_double3x3, into out: inout [Double]) -> Double? {
        let w = g.width, h = g.height, a = m.columns.0, b = m.columns.1, c = m.columns.2
        var inside = 0
        g.data.withUnsafeBufferPointer { d in
            for i in l.value.indices {
                let px = l.x[i], py = l.y[i], z = a.z * px + b.z * py + c.z
                let x = (a.x * px + b.x * py + c.x) / z * l.k, y = (a.y * px + b.y * py + c.y) / z * l.k
                guard z > 1e-6, x >= 0, y >= 0, x < Double(w - 1), y < Double(h - 1) else { out[i] = -1; continue }
                let ix = Int(x), iy = Int(y), fx = Float(x - Double(ix)), fy = Float(y - Double(iy)), at = iy * w + ix
                let top = d[at] + (d[at + 1] - d[at]) * fx, bottom = d[at + w] + (d[at + w + 1] - d[at + w]) * fx
                out[i] = Double(top + (bottom - top) * fy)
                inside += 1
            }
        }
        return Double(inside) / Double(max(l.value.count, 1))
    }

    private func solve(_ l: Level, _ error: [Double], _ weight: [Double]) -> simd_double3x3? {
        let n = unknowns
        var h = [Double](repeating: 0, count: n * (n + 1))
        l.slope.withUnsafeBufferPointer { s in
            for i in error.indices where weight[i] > 0 {
                let at = i * n, w = weight[i]
                for r in 0..<n { let k = s[at + r] * w; for c in r..<n { h[r * (n + 1) + c] += k * s[at + c] }; h[r * (n + 1) + n] += k * error[i] }
            }
        }
        var trace = 0.0
        for r in 0..<n { trace += h[r * (n + 1) + r]; for c in 0..<r { h[r * (n + 1) + c] = h[c * (n + 1) + r] } }
        guard trace > 1e-6 else { return nil }
        // A little resistance keeps directions that the picture says nothing about where they were.
        for r in 0..<n { h[r * (n + 1) + r] += trace * 1e-6 }
        for c in 0..<n {
            var top = c
            for r in c..<n where abs(h[r * (n + 1) + c]) > abs(h[top * (n + 1) + c]) { top = r }
            guard abs(h[top * (n + 1) + c]) > 1e-12 else { return nil }
            if top != c { for j in 0...n { h.swapAt(c * (n + 1) + j, top * (n + 1) + j) } }
            for r in 0..<n where r != c { let k = h[r * (n + 1) + c] / h[c * (n + 1) + c]; if k != 0 { for j in c...n { h[r * (n + 1) + j] -= k * h[c * (n + 1) + j] } } }
        }
        let d = (0..<n).map { h[$0 * (n + 1) + n] / h[$0 * (n + 1) + $0] }
        if model == .similarity { return simd_double3x3(columns: ([1 + d[0], d[1], 0], [-d[1], 1 + d[0], 0], [d[2], d[3], 1])) }
        return simd_double3x3(columns: ([1 + d[0], d[3], d[6]], [d[1], 1 + d[4], d[7]], [d[2], d[5], 1]))
    }

    private static func correlation(_ a: [Double], _ b: [Double]) -> Double {
        var n = 0.0, sa = 0.0, sb = 0.0
        for i in a.indices where a[i] >= 0 { n += 1; sa += a[i]; sb += b[i] }
        guard n > 8 else { return 0 }
        sa /= n; sb /= n
        var ab = 0.0, aa = 0.0, bb = 0.0
        for i in a.indices where a[i] >= 0 { let p = a[i] - sa, q = b[i] - sb; ab += p * q; aa += p * p; bb += q * q }
        return ab / max((aa * bb).squareRoot(), 1e-6)
    }
}
