import CoreGraphics
import Foundation
import simd
import FluxoraCore

extension BezierPath {
    /// Rounds corners that have no handles of their own.
    func roundingCorners(_ radius: Double) -> BezierPath {
        guard radius > 0.01, vertices.count > 2 else { return self }
        var out: [PathVertex] = []
        let n = vertices.count
        for (i, v) in vertices.enumerated() {
            let isEnd = !isClosed && (i == 0 || i == n - 1)
            guard !isEnd, simd_length(v.inTangent) < 1e-6, simd_length(v.outTangent) < 1e-6 else { out.append(v); continue }
            let a = vertices[(i + n - 1) % n].point - v.point, b = vertices[(i + 1) % n].point - v.point, la = simd_length(a), lb = simd_length(b)
            guard la > 1e-6, lb > 1e-6 else { out.append(v); continue }
            let half = acos(min(max(simd_dot(a / la, b / lb), -1), 1)) / 2, reach = min(radius / max(tan(half), 1e-4), la / 2, lb / 2)
            let p = v.point + a / la * reach, q = v.point + b / lb * reach
            // Handle length for a circular arc through this angle.
            let h = reach * (4.0 / 3) * tan((.pi - 2 * half) / 4) * tan(half)
            out.append(PathVertex(p, out: -a / la * h)); out.append(PathVertex(q, in: -b / lb * h))
        }
        return BezierPath(vertices: out, isClosed: isClosed)
    }

    var centroid: Vec2 { vertices.isEmpty ? .zero : vertices.map(\.point).reduce(.zero, +) / Double(vertices.count) }

    /// Pulls points in and pushes curves out, or the reverse.
    func puckered(_ amount: Double) -> BezierPath {
        guard abs(amount) > 0.01 else { return self }
        let c = centroid, k = amount / 100
        return BezierPath(vertices: vertices.map { v in
            let p = c + (v.point - c) * (1 - k), a = c + (v.point + v.inTangent - c) * (1 + k), b = c + (v.point + v.outTangent - c) * (1 + k)
            return PathVertex(p, in: a - p, out: b - p)
        }, isClosed: isClosed)
    }

    /// Same outline with extra vertices.
    func subdivided(_ parts: Int) -> BezierPath {
        guard parts > 1 else { return self }
        var p = self
        for i in stride(from: segmentCount - 1, through: 0, by: -1) {
            for s in 0..<(parts - 1) { p.insertVertex(segment: i + s, at: 1 / Double(parts - s)) }
        }
        return p
    }

    private func normal(_ i: Int) -> Vec2 {
        let n = vertices.count, v = vertices[i]
        func direction(_ a: Vec2, _ b: Vec2) -> Vec2 { let d = b - a, l = simd_length(d); return l > 1e-9 ? d / l : .zero }
        let next = simd_length(v.outTangent) > 1e-6 ? v.outTangent : vertices[(i + 1) % n].point - v.point
        let previous = simd_length(v.inTangent) > 1e-6 ? -v.inTangent : v.point - vertices[(i + n - 1) % n].point
        let d = direction(.zero, (!isClosed && i == n - 1 ? .zero : direction(.zero, next)) + (!isClosed && i == 0 ? .zero : direction(.zero, previous)))
        return Vec2(-d.y, d.x)
    }

    func zigZagged(size: Double, detail: Int) -> BezierPath {
        guard abs(size) > 0.01, detail > 0 else { return self }
        let p = subdivided(detail + 1)
        return BezierPath(vertices: p.vertices.indices.map { i in
            i % 2 == 1 ? PathVertex(p.vertices[i].point + p.normal(i) * size) : PathVertex(p.vertices[i].point - p.normal(i) * size)
        }, isClosed: isClosed)
    }

    func twisted(_ degrees: Double) -> BezierPath {
        guard abs(degrees) > 0.01 else { return self }
        let c = centroid, p = subdivided(8), far = max(p.vertices.map { simd_distance($0.point, c) }.max() ?? 1, 1e-6)
        return p.transformed { q in
            let d = q - c, a = degrees * .pi / 180 * simd_length(d) / far
            return c + Vec2(d.x * cos(a) - d.y * sin(a), d.x * sin(a) + d.y * cos(a))
        }
    }

    func wiggled(size: Double, detail: Int, time: Double, seed: Double) -> BezierPath {
        guard size > 0.01 else { return self }
        var p = subdivided(max(detail, 1))
        for i in p.vertices.indices {
            let k = Double(i) * 3.7 + seed * 11
            let d = Vec2(smoothNoise(time, k), smoothNoise(time, k + 1.3)) * size
            p.vertices[i].point += d
        }
        return p
    }

    /// Part of the outline between two fractions of its length. Values past 1 wrap around.
    func trimmed(from a: Double, to b: Double) -> [BezierPath] {
        guard b - a > 1e-6 else { return [] }
        if b - a >= 1 - 1e-6 { return [self] }
        let m = PathMeasure(self, tolerance: 0.05), total = m.length
        guard total > 0 else { return [] }
        func piece(_ x: Double, _ y: Double) -> BezierPath? {
            guard y - x > 1e-9 else { return nil }
            var pts = [m.sample(at: x * total).point], travelled = 0.0
            for i in m.points.indices.dropFirst() {
                travelled += simd_distance(m.points[i], m.points[i - 1])
                if travelled > x * total + 1e-6, travelled < y * total - 1e-6 { pts.append(m.points[i]) }
            }
            pts.append(m.sample(at: y * total).point)
            return BezierPath(vertices: pts.map { PathVertex($0) }, isClosed: false)
        }
        let base = a.rounded(.down), x = a - base, y = b - base
        if y <= 1 { return [piece(x, y)].compactMap { $0 } }
        guard isClosed else { return [piece(x, 1), piece(0, y - 1)].compactMap { $0 } }
        // A closed outline continues through its start without a gap.
        guard var first = piece(x, 1), let second = piece(0, y - 1) else { return [] }
        first.vertices += second.vertices.dropFirst()
        return [first]
    }
}

extension ShapeGeometry {
    func path(_ v: LayerValues) -> BezierPath {
        switch self {
        case .rectangle(let size, let radius): let s = v.v2(size); return .rectangle(x: -s.x / 2, y: -s.y / 2, width: s.x, height: s.y, radius: v.s(radius))
        case .ellipse(let size): return .ellipse(center: .zero, radius: v.v2(size) / 2)
        case .polygon(let sides, let radius, let round): return .polygon(center: .zero, sides: Int(v.s(sides).rounded()), radius: v.s(radius), roundness: v.s(round) / 100)
        case .star(let points, let outer, let inner, let round): return .star(center: .zero, points: Int(v.s(points).rounded()), outer: v.s(outer), inner: v.s(inner), outerRoundness: v.s(round) / 100, innerRoundness: v.s(round) / 100)
        case .path(let p): return p.path(at: v.time)
        }
    }
}

extension ShapeItem {
    /// Outline after every path operation, around the item's own origin.
    func outline(_ v: LayerValues) -> CGPath {
        var p = geometry.path(v).roundingCorners(v.s(roundCorners)).puckered(v.s(puckerBloat))
        let z = v(zigZag), w = v(wigglePath)
        p = p.zigZagged(size: z[0], detail: Int((z.count > 1 ? z[1] : 4).rounded())).twisted(v.s(twist))
        if w.count > 2 { p = p.wiggled(size: w[0], detail: Int(w[1].rounded()), time: v.time * w[2], seed: Double(id.uuid.0)) }
        var paths = [p]
        let grow = v.s(offsetPath)
        if abs(grow) > 0.01, p.isClosed {
            let base = p.cgPath, ring = base.copy(strokingWithWidth: CGFloat(abs(grow) * 2), lineCap: .round, lineJoin: .round, miterLimit: 4)
            paths = (grow > 0 ? base.union(ring) : base.subtracting(ring)).bezierPaths
        }
        if trim.isEnabled {
            var a = v.s(trim.start) / 100, b = v.s(trim.end) / 100
            if a > b { swap(&a, &b) }
            let o = v.s(trim.offset) / 360
            paths = paths.flatMap { $0.trimmed(from: min(max(a, 0), 1) + o, to: min(max(b, 0), 1) + o) }
        }
        let out = CGMutablePath()
        for q in paths { out.addPath(q.cgPath) }
        return out
    }
}

extension VectorDrawing {
    static func shapes(_ content: ShapeContent, _ v: LayerValues, center: Vec2) -> VectorDrawing? {
        struct Piece { var path: CGPath; var bounds: CGRect; var transform: CGAffineTransform; var opacity: Double; var fill: ResolvedPaint; var stroke: ResolvedStroke; var evenOdd: Bool }
        var pieces: [Piece] = [], bounds = CGRect.null
        for item in content.items.reversed() where item.isVisible {
            let path = item.outline(v)
            guard !path.isEmpty else { continue }
            let box = path.boundingBoxOfPath, fill = ResolvedPaint(item.fill, v), stroke = ResolvedStroke(item.stroke, v)
            let position = v.v2(item.position), scale = v.v2(item.scale) / 100, opacity = v.s(item.opacity) / 100
            let own = CGAffineTransform(scaleX: scale.x, y: scale.y).concatenating(CGAffineTransform(rotationAngle: v.s(item.rotation) * .pi / 180))
                .concatenating(CGAffineTransform(translationX: position.x + center.x, y: position.y + center.y))
            let r = item.repeater, copies = r.isEnabled ? max(0, min(Int(v.s(r.copies).rounded()), 500)) : 1
            let step = r.isEnabled ? (move: v.v2(r.position), scale: v.v2(r.scale) / 100, turn: v.s(r.rotation), from: v.s(r.startOpacity) / 100, to: v.s(r.endOpacity) / 100, offset: v.s(r.offset)) : (.zero, Vec2(1, 1), 0, 1, 1, 0)
            for i in 0..<copies {
                let k = Double(i) + step.offset
                var m = CGAffineTransform.identity
                if r.isEnabled {
                    m = CGAffineTransform(scaleX: pow(max(step.scale.x, 1e-6), k), y: pow(max(step.scale.y, 1e-6), k)).concatenating(CGAffineTransform(rotationAngle: step.turn * k * .pi / 180))
                        .concatenating(CGAffineTransform(translationX: step.move.x * k, y: step.move.y * k))
                }
                let full = m.concatenating(own), fade = copies > 1 ? step.from + (step.to - step.from) * Double(i) / Double(copies - 1) : step.from
                pieces.append(Piece(path: path, bounds: box, transform: full, opacity: opacity * fade, fill: fill, stroke: stroke, evenOdd: item.usesEvenOddFill))
                bounds = bounds.union(box.insetBy(dx: -stroke.width - 2, dy: -stroke.width - 2).applying(full))
            }
        }
        guard !bounds.isNull, !bounds.isInfinite else { return nil }
        return VectorDrawing(bounds: bounds) { ctx, _ in
            for p in pieces where p.opacity > 0 {
                ctx.saveGState(); ctx.concatenate(p.transform)
                if p.stroke.isBehind { p.stroke.draw(p.path, in: ctx, bounds: p.bounds, opacity: p.opacity) }
                p.fill.fill(p.path, in: ctx, bounds: p.bounds, evenOdd: p.evenOdd, opacity: p.opacity)
                if !p.stroke.isBehind { p.stroke.draw(p.path, in: ctx, bounds: p.bounds, opacity: p.opacity) }
                ctx.restoreGState()
            }
        }
    }
}
