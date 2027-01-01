import CoreVideo
import Foundation
import simd
import FluxoraCore

/// Brightness of a picture, for measuring movement on the CPU.
final class GrayImage {
    let width: Int
    let height: Int
    let data: [Float]
    /// Picture pixels per layer pixel.
    let scale: Double
    private(set) lazy var pyramid: [GrayImage] = {
        var out = [self]
        while out.count < 5, min(out.last!.width, out.last!.height) >= 48 { out.append(out.last!.halved()) }
        return out
    }()

    init(width: Int, height: Int, data: [Float], scale: Double = 1) { self.width = width; self.height = height; self.data = data; self.scale = scale }

    convenience init(_ b: CVPixelBuffer, scale: Double) {
        CVPixelBufferLockBaseAddress(b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b), row = CVPixelBufferGetBytesPerRow(b), base = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt8.self)
        var d = [Float](repeating: 0, count: w * h)
        d.withUnsafeMutableBufferPointer { out in
            for y in 0..<h {
                let line = base + y * row
                for x in 0..<w { out[y * w + x] = Float(line[x * 4]) * 0.114 + Float(line[x * 4 + 1]) * 0.587 + Float(line[x * 4 + 2]) * 0.299 }
            }
        }
        self.init(width: w, height: h, data: d, scale: scale)
    }

    private func halved() -> GrayImage {
        let w = (width + 1) / 2, h = (height + 1) / 2, sw = width, sh = height
        var across = [Float](repeating: 0, count: w * sh), out = [Float](repeating: 0, count: w * h)
        data.withUnsafeBufferPointer { s in across.withUnsafeMutableBufferPointer { a in
            for y in 0..<sh { for x in 0..<w {
                let c = x * 2, r = y * sw, l1 = max(c - 1, 0), l2 = max(c - 2, 0), r1 = min(c + 1, sw - 1), r2 = min(c + 2, sw - 1)
                let near = s[r + l1] + s[r + r1], far = s[r + l2] + s[r + r2]
                a[y * w + x] = (s[r + c] * 6 + near * 4 + far) / 16
            } }
        } }
        across.withUnsafeBufferPointer { a in out.withUnsafeMutableBufferPointer { o in
            for y in 0..<h { let c = y * 2, u1 = max(c - 1, 0) * w, u2 = max(c - 2, 0) * w, d1 = min(c + 1, sh - 1) * w, d2 = min(c + 2, sh - 1) * w
                for x in 0..<w { let near = a[u1 + x] + a[d1 + x], far = a[u2 + x] + a[d2 + x]; o[y * w + x] = (a[c * w + x] * 6 + near * 4 + far) / 16 }
            }
        } }
        return GrayImage(width: w, height: h, data: out, scale: scale / 2)
    }

    /// Fills a square patch around a position, reading between pixels.
    func patch(_ cx: Double, _ cy: Double, radius r: Int, into out: inout [Float]) {
        let n = r * 2 + 1, fx = cx.rounded(.down), fy = cy.rounded(.down), ax = Float(cx - fx), ay = Float(cy - fy), x0 = Int(fx) - r, y0 = Int(fy) - r, w = width, h = height
        data.withUnsafeBufferPointer { d in out.withUnsafeMutableBufferPointer { o in
            for j in 0..<n {
                let a = min(max(y0 + j, 0), h - 1) * w, b = min(max(y0 + j + 1, 0), h - 1) * w
                for i in 0..<n {
                    let l = min(max(x0 + i, 0), w - 1), m = min(max(x0 + i + 1, 0), w - 1)
                    let top = d[a + l] + (d[a + m] - d[a + l]) * ax, bottom = d[b + l] + (d[b + m] - d[b + l]) * ax
                    o[j * n + i] = top + (bottom - top) * ay
                }
            }
        } }
    }
}

extension Renderer {
    /// A layer's picture before masks and effects, as brightness.
    func grayPicture(_ layerID: UUID, in compID: UUID, at time: Double, side: Int) throws -> GrayImage? {
        guard let comp = project.composition(compID), var layer = comp.layer(layerID) else { return nil }
        layer.masks = []; layer.effects = []
        timeDepth = 0; nesting = 0
        let p = try Pass(gpu, pool: pool)
        pass = p
        defer { pass = nil }
        let size = project.size(of: layer, in: comp), k = min(1, Double(side) / max(size.x, size.y)), s = stage(comp, at: time, scale: 1)
        guard let image = try layerImage(layer, s, effects: 0, scale: layer.isSpatial ? nil : k) else { return nil }
        guard let b = try flow.readback(image.surface, image.surface.width, image.surface.height, p) else { return nil }
        try p.sync()
        return GrayImage(b, scale: image.scale)
    }
}

/// Position, rotation and size change that maps one frame onto another.
public struct Similarity: Hashable, Sendable {
    /// Rotation and scale as a complex number.
    public var a: SIMD2<Double>
    public var b: SIMD2<Double>
    public static let identity = Similarity(a: [1, 0], b: [0, 0])

    public func apply(_ p: Vec2) -> Vec2 { Vec2(a.x * p.x - a.y * p.y + b.x, a.y * p.x + a.x * p.y + b.y) }
    /// `self` after `o`.
    public func after(_ o: Similarity) -> Similarity { Similarity(a: [a.x * o.a.x - a.y * o.a.y, a.y * o.a.x + a.x * o.a.y], b: apply(o.b)) }
    public var inverse: Similarity {
        let n = a.x * a.x + a.y * a.y, i = SIMD2(a.x / n, -a.y / n), flat = Similarity(a: i, b: [0, 0])
        return Similarity(a: i, b: -flat.apply(b))
    }
    public var scale: Double { (a.x * a.x + a.y * a.y).squareRoot() }
    /// Radians.
    public var rotation: Double { atan2(a.y, a.x) }
    public var matrix: simd_double3x3 { simd_double3x3(columns: ([a.x, a.y, 0], [-a.y, a.x, 0], [b.x, b.y, 1])) }
}

/// Follows small patches from one picture to the next.
enum PointFlow {
    /// Corners and textured spots, spread evenly over the picture.
    static func features(_ image: GrayImage, count: Int, inside: ((Double, Double) -> Bool)? = nil) -> [Vec2] {
        let w = image.width, h = image.height, r = 3
        guard w > 24, h > 24 else { return [] }
        var xx = [Float](repeating: 0, count: (w + 1) * (h + 1)), yy = xx, xy = xx
        image.data.withUnsafeBufferPointer { d in
            for y in 0..<h {
                var a: Float = 0, b: Float = 0, c: Float = 0
                for x in 0..<w {
                    if x > 0, y > 0, x < w - 1, y < h - 1 {
                        let i = y * w + x, gx = (d[i + 1] - d[i - 1]) / 32, gy = (d[i + w] - d[i - w]) / 32
                        a += gx * gx; b += gy * gy; c += gx * gy
                    }
                    let k = (y + 1) * (w + 1) + x + 1, up = k - w - 1
                    xx[k] = xx[up] + a; yy[k] = yy[up] + b; xy[k] = xy[up] + c
                }
            }
        }
        func box(_ s: [Float], _ x: Int, _ y: Int) -> Float { let l = x - r, t = y - r, e = x + r + 1, b = (y + r + 1) * (w + 1), u = t * (w + 1); return s[b + e] - s[b + l] - s[u + e] + s[u + l] }
        let cell = max(8, Int((Double(w * h) / Double(max(count, 1)) / 1.6).squareRoot()))
        var found: [(Vec2, Float)] = []
        for cy in stride(from: 8, to: h - 8, by: cell) {
            for cx in stride(from: 8, to: w - 8, by: cell) {
                var best: Float = 0, at = Vec2(0, 0)
                for y in stride(from: cy, to: min(cy + cell, h - 8), by: 2) {
                    for x in stride(from: cx, to: min(cx + cell, w - 8), by: 2) {
                        if let inside, !inside(Double(x), Double(y)) { continue }
                        let a = box(xx, x, y), b = box(yy, x, y), c = box(xy, x, y), m = (a + b) / 2, q = max(m * m - (a * b - c * c), 0).squareRoot()
                        if m - q > best { best = m - q; at = Vec2(Double(x), Double(y)) }
                    }
                }
                if best > 0 { found.append((at, best)) }
            }
        }
        found.sort { $0.1 > $1.1 }
        let limit = (found.first?.1 ?? 0) * 0.004
        return found.prefix(count).filter { $0.1 > limit }.map(\.0)
    }

    /// New position of each point, or nil where it was lost. Works from coarse to fine (Lucas and Kanade), then follows the
    /// result back and drops points that do not return to where they started.
    static func follow(_ points: [Vec2], from a: GrayImage, to b: GrayImage, guess: Similarity = .identity, radius: Int = 8) -> [Vec2?] {
        points.map { p in
            guard let q = step(p, a, b, start: guess.apply(p), radius) else { return nil }
            guard let back = step(q, b, a, start: p, radius), simd_distance(back, p) < 0.8 else { return nil }
            return q
        }
    }

    private static func step(_ p: Vec2, _ a: GrayImage, _ b: GrayImage, start: Vec2, _ r: Int) -> Vec2? {
        let levels = min(a.pyramid.count, b.pyramid.count), n = r * 2 + 1
        var move = start - p, model = [Float](repeating: 0, count: (n + 2) * (n + 2)), other = [Float](repeating: 0, count: n * n)
        for level in stride(from: levels - 1, through: 0, by: -1) {
            let k = pow(0.5, Double(level)), x = p * k, A = a.pyramid[level], B = b.pyramid[level]
            A.patch(x.x, x.y, radius: r + 1, into: &model)
            var gxx = 0.0, gyy = 0.0, gxy = 0.0
            let m = n + 2
            for j in 0..<n { for i in 0..<n {
                let c = (j + 1) * m + i + 1, gx = Double(model[c + 1] - model[c - 1]) / 2, gy = Double(model[c + m] - model[c - m]) / 2
                gxx += gx * gx; gyy += gy * gy; gxy += gx * gy
            } }
            let det = gxx * gyy - gxy * gxy
            guard det > 1e-3 * (gxx + gyy) * (gxx + gyy), gxx + gyy > Double(n * n) * 0.5 else { if level == 0 { return nil }; continue }
            var d = move * k
            for _ in 0..<12 {
                let q = x + d
                guard q.x > -4, q.y > -4, q.x < Double(B.width) + 4, q.y < Double(B.height) + 4 else { return nil }
                B.patch(q.x, q.y, radius: r, into: &other)
                var bx = 0.0, by = 0.0
                for j in 0..<n { for i in 0..<n {
                    let c = (j + 1) * m + i + 1, e = Double(model[c] - other[j * n + i])
                    bx += e * Double(model[c + 1] - model[c - 1]) / 2
                    by += e * Double(model[c + m] - model[c - m]) / 2
                } }
                let u = Vec2((gyy * bx - gxy * by) / det, (gxx * by - gxy * bx) / det)
                d += u
                if simd_length(u) < 0.01 { break }
            }
            move = d / k
        }
        let q = p + move
        return q.x >= 0 && q.y >= 0 && q.x < Double(b.width) && q.y < Double(b.height) ? q : nil
    }
}

/// Fits one movement to many tracked points and ignores those that move differently.
enum RobustFit {
    private struct Random { var s: UInt64; mutating func next(_ n: Int) -> Int { s = s &* 6364136223846793005 &+ 1442695040888963407; return Int((s >> 33) % UInt64(n)) } }

    private static func similarity(_ p: [Vec2], _ q: [Vec2], _ w: [Double]) -> Similarity? {
        let sum = w.reduce(0, +)
        guard sum > 1e-9 else { return nil }
        var cp = Vec2(0, 0), cq = Vec2(0, 0)
        for i in p.indices { cp += p[i] * w[i]; cq += q[i] * w[i] }
        cp /= sum; cq /= sum
        var re = 0.0, im = 0.0, n = 0.0
        for i in p.indices { let u = p[i] - cp, v = q[i] - cq; re += w[i] * (u.x * v.x + u.y * v.y); im += w[i] * (u.x * v.y - u.y * v.x); n += w[i] * simd_length_squared(u) }
        guard n > 1e-9 else { return nil }
        let spin = Similarity(a: [re / n, im / n], b: [0, 0])
        return Similarity(a: spin.a, b: cq - spin.apply(cp))
    }

    static func similarity(_ p: [Vec2], _ q: [Vec2], tolerance: Double = 1.2) -> (Similarity, inliers: Int)? {
        guard p.count >= 3 else { return nil }
        var rng = Random(s: 77), best: Similarity?, most = 0
        for _ in 0..<120 {
            let i = rng.next(p.count), j = rng.next(p.count)
            guard i != j, simd_distance(p[i], p[j]) > 6, let m = similarity([p[i], p[j]], [q[i], q[j]], [1, 1]) else { continue }
            let n = p.indices.reduce(0) { $0 + (simd_distance(m.apply(p[$1]), q[$1]) < tolerance ? 1 : 0) }
            if n > most { most = n; best = m }
        }
        guard var m = best, most >= 3 else { return nil }
        for _ in 0..<5 {
            let w = p.indices.map { i -> Double in let e = simd_distance(m.apply(p[i]), q[i]) / tolerance; return e < 2 ? pow(1 - e * e / 4, 2) : 0 }
            guard let better = similarity(p, q, w) else { break }
            m = better
        }
        return (m, most)
    }

    private static func homography(_ p: [Vec2], _ q: [Vec2], _ w: [Double]) -> simd_double3x3? {
        var a = [[Double]](repeating: [Double](repeating: 0, count: 9), count: 8)
        for i in p.indices where w[i] > 0 {
            let x = p[i].x, y = p[i].y, u = q[i].x, v = q[i].y
            let one: [Double] = [x, y, 1, 0, 0, 0, -u * x, -u * y, u], two: [Double] = [0, 0, 0, x, y, 1, -v * x, -v * y, v]
            for row in [one, two] { for r in 0..<8 { let k = row[r] * w[i]; for c in 0..<9 { a[r][c] += k * row[c] } } }
        }
        for c in 0..<8 {
            guard let top = (c..<8).max(by: { abs(a[$0][c]) < abs(a[$1][c]) }), abs(a[top][c]) > 1e-12 else { return nil }
            a.swapAt(c, top)
            for r in 0..<8 where r != c { let k = a[r][c] / a[c][c]; if k != 0 { for j in c..<9 { a[r][j] -= k * a[c][j] } } }
        }
        let h = (0..<8).map { a[$0][8] / a[$0][$0] }
        return simd_double3x3(columns: ([h[0], h[3], h[6]], [h[1], h[4], h[7]], [h[2], h[5], 1]))
    }

    static func project(_ m: simd_double3x3, _ p: Vec2) -> Vec2 { let h = m * SIMD3(p.x, p.y, 1); return Vec2(h.x, h.y) / (abs(h.z) < 1e-9 ? 1e-9 : h.z) }

    static func homography(_ p: [Vec2], _ q: [Vec2], tolerance: Double = 1.5) -> (simd_double3x3, inliers: Int)? {
        guard p.count >= 8 else { return nil }
        // Numbers near one keep the equations accurate.
        let k = 1 / max(p.reduce(1) { max($0, abs($1.x), abs($1.y)) }, 1), a = p.map { $0 * k }, b = q.map { $0 * k }, limit = tolerance * k
        var rng = Random(s: 191), best: simd_double3x3?, most = 0
        for _ in 0..<250 {
            let i = (0..<4).map { _ in rng.next(p.count) }
            guard Set(i).count == 4, let m = homography(i.map { a[$0] }, i.map { b[$0] }, [1, 1, 1, 1]) else { continue }
            let n = a.indices.reduce(0) { $0 + (simd_distance(project(m, a[$1]), b[$1]) < limit ? 1 : 0) }
            if n > most { most = n; best = m }
        }
        guard var m = best, most >= 6 else { return nil }
        for _ in 0..<4 {
            let w = a.indices.map { i -> Double in let e = simd_distance(project(m, a[i]), b[i]) / limit; return e < 2 ? pow(1 - e * e / 4, 2) : 0 }
            guard let better = homography(a, b, w) else { break }
            m = better
        }
        let s = simd_double3x3(diagonal: [k, k, 1])
        return (s.inverse * m * s, most)
    }
}

public struct TrackSample: Hashable, Sendable {
    /// Composition time.
    public var time: Double
    /// Layer pixels.
    public var position: Vec2
    /// 0...1
    public var confidence: Double
}

public struct RegionSample: Sendable {
    public var time: Double
    /// Start position to position at this time, in layer pixels.
    public var transform: simd_double3x3
    public var confidence: Double
    public func apply(_ p: Vec2) -> Vec2 { RobustFit.project(transform, p) }
}

public enum TrackingError: LocalizedError {
    case tooPlain
    public var errorDescription: String? { "There isn't enough detail here to follow. Put the tracker on a corner, a spot or something else that stands out." }
}

/// Why following a spot or an area came to an end.
public enum TrackEnd: Hashable, Sendable {
    case finished, stopped, leftPicture
    /// The best match was only this good, from 0 to 1.
    case lost(Double)
}

/// Measures movement in a layer. Uses the picture as it appears in the timeline, so retimed clips track correctly.
public final class MotionTracker {
    /// How the last run ended.
    public private(set) var ending = TrackEnd.finished
    private let renderer: Renderer
    private let comp: Composition
    private let layer: UUID
    /// Longer side of the pictures that are compared.
    private let side: Int

    public init(gpu: GPU, project: Project, mediaFolder: URL, comp: UUID, layer: UUID, side: Int = 1280) throws {
        guard let c = project.composition(comp) else { throw RenderError.commandFailed("The composition no longer exists.") }
        renderer = Renderer(gpu: gpu, project: project, mediaFolder: mediaFolder)
        renderer.settings.isFinal = true; renderer.settings.usesProxies = false; renderer.settings.flowQuality = 1
        self.comp = c; self.layer = layer; self.side = side
    }

    /// Frames to visit from one time to another, in either direction.
    private func times(_ a: Double, _ b: Double) -> [Double] {
        let i = Int((a * comp.fps).rounded()), j = Int((b * comp.fps).rounded())
        return stride(from: i, through: j, by: j >= i ? 1 : -1).map { Double($0) / comp.fps }
    }

    private func picture(_ t: Double) throws -> GrayImage {
        guard let g = try autoreleasepool(invoking: { try renderer.grayPicture(layer, in: comp.id, at: t, side: side) }) else { throw RenderError.commandFailed("This layer has no picture to track.") }
        return g
    }

    /// Follows one spot by comparing the pattern around it. `pattern` and `search` are half sizes in layer pixels. Ends early when
    /// the spot is lost or when `progress` returns false.
    public func trackPoint(_ start: Vec2, pattern: Double, search: Double, from: Double, to: Double, progress: (Double, TrackSample) -> Bool) throws -> [TrackSample] {
        let all = times(from, to)
        var image = try picture(all[0]), at = start * image.scale - 0.5
        let r = min(max(Int((pattern * image.scale).rounded()), 5), 40), reach = min(max(Int((search * image.scale).rounded()), 4), 120)
        guard Self.holds(image, at, r) else { throw TrackingError.tooPlain }
        ending = .finished
        // Everything is compared with this picture, turned and resized the way the spot has turned and grown since.
        var reference = image, anchor = at, turn = Vec2(1, 0), aligner = Self.aligner(image, at, r)
        var speed = Vec2(0, 0), out = [TrackSample(time: all[0], position: start, confidence: 1)]
        for (n, t) in all.enumerated().dropFirst() {
            image = try picture(t)
            let model = Self.normalized(reference, anchor, r, turn: turn)
            guard var (place, score) = Self.search(model, image, near: at + speed, r, reach) else { ending = .leftPicture; break }
            let b = place - Similarity(a: turn, b: [0, 0]).apply(anchor)
            if let fine = aligner?.align(image, start: Similarity(a: turn, b: b).matrix), fine.score > score - 0.08 {
                let q = RobustFit.project(fine.matrix, anchor), k = Vec2(fine.matrix.columns.0.x, fine.matrix.columns.0.y)
                if simd_distance(q, place) < max(3, Double(r) * 0.4), simd_length(k) > 0.25, simd_length(k) < 4 { place = q; turn = k; score = max(score, min(fine.score, 1)) }
            }
            guard place.x > 0, place.y > 0, place.x < Double(image.width), place.y < Double(image.height) else { ending = .leftPicture; break }
            guard score > 0.45 else { ending = .lost(score); break }
            speed = place - at
            at = place
            // The reference is renewed only when the spot has really changed, because every renewal adds a tiny error. A very low
            // score means something is in front of it, and that must not become the new reference.
            if score < 0.8, score > 0.62 { reference = image; anchor = at; turn = Vec2(1, 0); aligner = Self.aligner(image, at, r) }
            let s = TrackSample(time: t, position: (at + 0.5) / image.scale, confidence: score)
            out.append(s)
            if !progress(Double(n) / Double(all.count - 1), s) { ending = .stopped; break }
        }
        return out
    }

    private static func aligner(_ g: GrayImage, _ p: Vec2, _ r: Int) -> PlanarAligner? {
        let d = Vec2(Double(r), Double(r))
        return PlanarAligner(g, from: p - d, to: p + d, model: .similarity) { _ in true }
    }

    /// False on plain surfaces and along straight edges, where a pattern looks the same after it has moved.
    private static func holds(_ g: GrayImage, _ p: Vec2, _ r: Int) -> Bool {
        let n = r * 2 + 1
        var v = [Float](repeating: 0, count: n * n), xx = 0.0, yy = 0.0, xy = 0.0
        g.patch(p.x, p.y, radius: r, into: &v)
        for j in 1..<(n - 1) { for i in 1..<(n - 1) { let c = j * n + i, a = Double(v[c + 1] - v[c - 1]) / 2, b = Double(v[c + n] - v[c - n]) / 2; xx += a * a; yy += b * b; xy += a * b } }
        let m = (xx + yy) / 2, weakest = m - max(m * m - (xx * yy - xy * xy), 0).squareRoot()
        return weakest / Double((n - 2) * (n - 2)) > 0.4
    }

    /// Pattern around a place. With `turn`, the picture is read as if it had been turned and resized by that much.
    private static func normalized(_ g: GrayImage, _ p: Vec2, _ r: Int, turn: Vec2) -> [Float] {
        if turn == Vec2(1, 0) { return normalized(g, p, r) }
        let back = Similarity(a: turn, b: [0, 0]).inverse, n = r * 2 + 1
        var out = [Float](repeating: 0, count: n * n)
        for j in 0..<n { for i in 0..<n {
            let q = p + back.apply(Vec2(Double(i - r), Double(j - r))), x = min(max(q.x, 0), Double(g.width) - 1.001), y = min(max(q.y, 0), Double(g.height) - 1.001)
            let ix = Int(x), iy = Int(y), fx = Float(x - Double(ix)), fy = Float(y - Double(iy)), c = iy * g.width + ix
            let top = g.data[c] + (g.data[c + 1] - g.data[c]) * fx, bottom = g.data[c + g.width] + (g.data[c + g.width + 1] - g.data[c + g.width]) * fx
            out[j * n + i] = top + (bottom - top) * fy
        } }
        level(&out)
        return out
    }

    private static func normalized(_ g: GrayImage, _ p: Vec2, _ r: Int) -> [Float] {
        var out = [Float](repeating: 0, count: (r * 2 + 1) * (r * 2 + 1))
        g.patch(p.x, p.y, radius: r, into: &out)
        level(&out)
        return out
    }

    /// Removes brightness and contrast, so only the pattern is left.
    private static func level(_ out: inout [Float]) {
        let mean = out.reduce(0, +) / Float(out.count)
        var length: Float = 0
        for i in out.indices { out[i] -= mean; length += out[i] * out[i] }
        let k = 1 / max(length.squareRoot(), 1e-3)
        for i in out.indices { out[i] *= k }
    }

    /// Best match by normalized correlation, first on every second pixel and then exactly, down to parts of a pixel.
    private static func search(_ model: [Float], _ g: GrayImage, near: Vec2, _ r: Int, _ reach: Int) -> (Vec2, Double)? {
        let cx = Int(near.x.rounded()), cy = Int(near.y.rounded()), n = r * 2 + 1, w = g.width, h = g.height
        guard cx > -reach, cy > -reach, cx < w + reach, cy < h + reach else { return nil }
        func score(_ x: Int, _ y: Int, _ skip: Int) -> Float {
            guard x >= 0, y >= 0, x < w, y < h else { return -1 }
            return g.data.withUnsafeBufferPointer { d in model.withUnsafeBufferPointer { m in
                var s: Float = 0, sum: Float = 0, square: Float = 0, count: Float = 0, own: Float = 0, ownSum: Float = 0
                for j in stride(from: 0, to: n, by: skip) {
                    let line = min(max(y + j - r, 0), h - 1) * w
                    for i in stride(from: 0, to: n, by: skip) {
                        let v = d[line + min(max(x + i - r, 0), w - 1)], q = m[j * n + i]
                        s += v * q; sum += v; square += v * v; count += 1; own += q * q; ownSum += q
                    }
                }
                let mean = sum / count, spread = max(square - sum * mean, 1e-3)
                return (s - mean * ownSum) / (spread * max(own - ownSum * ownSum / count, 1e-9)).squareRoot()
            } }
        }
        let skip = r >= 10 ? 2 : 1, stepSize = reach > 12 ? 2 : 1
        var best: Float = -1, bx = cx, by = cy
        for y in stride(from: cy - reach, through: cy + reach, by: stepSize) { for x in stride(from: cx - reach, through: cx + reach, by: stepSize) {
            // Equal matches go to the one closest to the expected place.
            let away = Float((x - cx) * (x - cx) + (y - cy) * (y - cy)) / Float(reach * reach), v = score(x, y, skip) - 0.03 * away
            if v > best { best = v; bx = x; by = y }
        } }
        best = -1
        let mx = bx, my = by
        for y in (my - 2)...(my + 2) { for x in (mx - 2)...(mx + 2) { let v = score(x, y, 1); if v > best { best = v; bx = x; by = y } } }
        func peak(_ a: Float, _ b: Float, _ c: Float) -> Double { let d = a - 2 * b + c; return d < -1e-6 ? Double(min(max(0.5 * (a - c) / d, -0.5), 0.5)) : 0 }
        let dx = peak(score(bx - 1, by, 1), best, score(bx + 1, by, 1)), dy = peak(score(bx, by - 1, 1), best, score(bx, by + 1, 1))
        return (Vec2(Double(bx) + dx, Double(by) + dy), Double(max(best, 0)))
    }

    /// Follows everything inside an outline, for masks and corner pins. With `perspective`, flat surfaces that turn are followed too.
    ///
    /// Tracked points give the rough movement since the last frame, however fast it is. Comparing the whole area with the first
    /// frame then settles the exact position.
    public func trackRegion(_ outline: [Vec2], perspective: Bool, from: Double, to: Double, progress: (Double, RegionSample) -> Bool) throws -> [RegionSample] {
        let all = times(from, to)
        var before = try picture(all[0]), out = [RegionSample(time: all[0], transform: matrix_identity_double3x3, confidence: 1)]
        let k = before.scale, toImage = simd_double3x3(columns: ([k, 0, 0], [0, k, 0], [-0.5, -0.5, 1])), toLayer = toImage.inverse, first = outline.map { RobustFit.project(toImage, $0) }
        func anchor(_ g: GrayImage, _ shape: [Vec2]) -> PlanarAligner? {
            guard let p = shape.first else { return nil }
            return PlanarAligner(g, from: shape.reduce(p, simd_min), to: shape.reduce(p, simd_max), model: perspective ? .perspective : .similarity) { Triangulator.contains(shape, $0) }
        }
        // `total` runs from the first picture to the current one, `base` from the first picture to the reference.
        var total = matrix_identity_double3x3, base = total, last = total, aligner = anchor(before, first)
        ending = .finished
        for (n, t) in all.enumerated().dropFirst() {
            let now = try picture(t), shape = first.map { RobustFit.project(total, $0) }
            let p = PointFlow.features(before, count: 160) { x, y in Triangulator.contains(shape, Vec2(x, y)) }, q = PointFlow.follow(p, from: before, to: now)
            let pairs = zip(p, q).compactMap { a, b in b.map { (a, $0) } }, from = pairs.map(\.0), to = pairs.map(\.1)
            var step: simd_double3x3?, share = 0.0
            if let (m, c) = RobustFit.similarity(from, to) { step = m.matrix; share = Double(c) / Double(max(p.count, 1)) }
            if perspective, let (m, c) = RobustFit.homography(from, to), c >= 16 { step = m; share = Double(c) / Double(p.count) }
            if share < 0.12 { step = nil }
            // Without enough points the area is expected to keep going the way it went before.
            let guess = (step ?? last) * total
            var found: simd_double3x3?, confidence = 0.0
            if let fine = aligner?.align(now, start: guess * base.inverse), fine.score > 0.5 { found = fine.matrix * base; confidence = fine.score }
            else if step != nil { found = guess; confidence = min(share, 0.5) }
            guard var next = found else { ending = .lost(confidence); break }
            next = next * (1 / next.columns.2.z)
            last = next * total.inverse
            total = next
            before = now
            if confidence < 0.8, confidence > 0.3 { base = total; aligner = anchor(now, first.map { RobustFit.project(total, $0) }) }
            var inLayer = toLayer * total * toImage
            inLayer = inLayer * (1 / inLayer.columns.2.z)
            let s = RegionSample(time: t, transform: inLayer, confidence: min(confidence, 1))
            out.append(s)
            if !progress(Double(n) / Double(all.count - 1), s) { ending = .stopped; break }
        }
        return out
    }

    /// Camera movement between neighbouring frames, in layer pixels.
    public func cameraMotion(from: Double, to: Double, progress: (Double) -> Bool) throws -> [(time: Double, move: Similarity)] {
        let all = times(from, to)
        var before = try picture(all[0]), last = Similarity.identity, out: [(time: Double, move: Similarity)] = [(all[0], .identity)]
        let k = before.scale
        for (n, t) in all.enumerated().dropFirst() {
            let now = try picture(t), p = PointFlow.features(before, count: 220)
            var q = PointFlow.follow(p, from: before, to: now)
            if q.reduce(0, { $0 + ($1 == nil ? 0 : 1) }) < p.count / 4 { q = PointFlow.follow(p, from: before, to: now, guess: last) }
            let pairs = zip(p, q).compactMap { a, b in b.map { (a, $0) } }
            var move = Similarity.identity
            // Too few matching points means a cut or a blank frame. Standing still is the safe answer there.
            if let (m, c) = RobustFit.similarity(pairs.map(\.0), pairs.map(\.1)), c * 5 > p.count { move = m }
            last = move
            // From picture pixels to layer pixels.
            let shift = Vec2(0.5, 0.5), moved = move.apply(-shift) + shift
            out.append((t, Similarity(a: move.a, b: moved / k)))
            before = now
            if !progress(Double(n) / Double(all.count - 1)) { throw ExportError.cancelled }
        }
        return out
    }
}

public struct StabilizeOptions: Hashable, Sendable {
    public enum Framing: Int, CaseIterable, Sendable { case zoom, mirror, none; public var title: String { ["Zoom to Fill", "Mirror Edges", "Show Edges"][rawValue] } }
    /// Seconds of movement that are averaged. Infinite holds the first frame still.
    public var smoothness = 0.8
    public var position = true
    public var rotation = true
    public var zoom = true
    public var framing = Framing.zoom
    /// Most enlargement allowed to hide the edges.
    public var maximumZoom = 1.35
    public init() {}
}

/// Turns measured camera movement into a calmer path.
public enum Stabilizer {
    public struct Frame: Hashable, Sendable { public var time: Double; public var offset: Vec2; public var rotation: Double; public var scale: Double }

    public static func solve(_ motion: [(time: Double, move: Similarity)], size: Vec2, fps: Double, _ o: StabilizeOptions) -> [Frame] {
        // The path of the picture's centre, its angle and its size since the first frame.
        let centre = size / 2
        var total = Similarity.identity, x: [Double] = [], y: [Double] = [], angle: [Double] = [], zoom: [Double] = []
        for m in motion {
            total = m.move.after(total)
            let c = total.apply(centre)
            x.append(c.x); y.append(c.y); zoom.append(log(total.scale))
            // Angles continue past half a turn instead of jumping.
            var a = total.rotation
            if let l = angle.last { a += ((l - a) / (2 * .pi)).rounded() * 2 * .pi }
            angle.append(a)
        }
        func frames(_ seconds: Double) -> [Frame] {
            let sx = smooth(x, seconds * fps), sy = smooth(y, seconds * fps), sa = smooth(angle, seconds * fps), sz = smooth(zoom, seconds * fps)
            return motion.indices.map { i in
                let turn = o.rotation ? sa[i] - angle[i] : 0, grow = o.zoom ? exp(sz[i] - zoom[i]) : 1
                // The picture turns about its own centre, while the measured path belongs to the first frame's centre point.
                let from = Vec2(x[i], y[i]) - centre, spin = Similarity(a: [cos(turn) * grow, sin(turn) * grow], b: [0, 0])
                let target = o.position ? Vec2(sx[i], sy[i]) - centre : from
                return Frame(time: motion[i].time, offset: o.position ? target - spin.apply(from) : Vec2(0, 0), rotation: turn * 180 / .pi, scale: grow)
            }
        }
        guard o.framing == .zoom else { return frames(o.smoothness) }
        // If hiding the edges would take too much zoom, the path is allowed to move more.
        var seconds = o.smoothness.isFinite ? o.smoothness : Double(motion.count) / fps * 4, best = o.smoothness.isFinite ? frames(o.smoothness) : frames(.infinity)
        for _ in 0..<12 {
            let need = best.map { fill($0, size) }.max() ?? 1
            if need <= o.maximumZoom { return best.map { var f = $0; f.offset *= need; f.scale *= need; return f } }
            seconds *= 0.7
            best = frames(seconds)
        }
        return best.map { var f = $0; f.offset *= o.maximumZoom; f.scale *= o.maximumZoom; return f }
    }

    /// Enlargement needed so that no corner of the frame shows what is outside the picture.
    static func fill(_ f: Frame, _ size: Vec2) -> Double {
        let half = size / 2, a = -f.rotation * .pi / 180
        var k = 1.0
        for corner in [Vec2(-half.x, -half.y), Vec2(half.x, -half.y), half, Vec2(-half.x, half.y)] {
            // With zoom k the corner shows source point R⁻¹(corner / k - offset) / scale, which has to lie inside.
            for _ in 0..<3 {
                let p = corner / k - f.offset, q = Vec2(p.x * cos(a) - p.y * sin(a), p.x * sin(a) + p.y * cos(a)) / f.scale
                k *= max(1, abs(q.x) / half.x, abs(q.y) / half.y)
            }
        }
        return k
    }

    /// Gaussian average along the path. Ends continue in the direction they were going, so the first and last frames do not drift.
    static func smooth(_ v: [Double], _ sigma: Double) -> [Double] {
        guard v.count > 2, sigma > 0.01 else { return v }
        guard sigma.isFinite else { return v.map { _ in v[0] } }
        let r = Int((sigma * 3).rounded(.up)), n = v.count, kernel = (0...r).map { exp(-0.5 * pow(Double($0) / sigma, 2)) }
        func at(_ i: Int) -> Double { i < 0 ? 2 * v[0] - v[min(-i, n - 1)] : i >= n ? 2 * v[n - 1] - v[max(2 * (n - 1) - i, 0)] : v[i] }
        return v.indices.map { i in
            var s = v[i], w = 1.0
            for k in 1...max(r, 1) where k <= r { s += (at(i - k) + at(i + k)) * kernel[k]; w += 2 * kernel[k] }
            return s / w
        }
    }

    /// The result as an ordinary effect with keyframes, which can be edited or removed like any other.
    public static func effect(_ frames: [Frame], layer: Layer, size: Vec2, _ o: StabilizeOptions) -> EffectInstance? {
        guard var e = EffectCatalog.spec("utility.transform")?.makeInstance() else { return nil }
        e.name = "Stabilize"
        func keys(_ value: (Frame) -> [Double]) -> Property { Property(value(frames[0]), keyframes: frames.map { Keyframe(time: layer.localTime($0.time), value: value($0)) }) }
        e.params["position"] = keys { [0.5 + $0.offset.x / size.x, 0.5 + $0.offset.y / size.y] }
        e.params["rotation"] = keys { [$0.rotation] }
        e.params["scaleX"] = keys { [$0.scale * 100] }
        e.params["scaleY"] = keys { [$0.scale * 100] }
        e.params["edges"] = Property(o.framing == .mirror ? 1 : 0)
        return e
    }
}
