import CoreGraphics
import CoreText
import Foundation
import Metal
import simd
import FluxoraCore

/// Splits outlines with holes into triangles by cutting off corners one at a time.
enum Triangulator {
    static func area(_ p: [Vec2]) -> Double {
        var sum = 0.0
        for i in p.indices { let a = p[i], b = p[(i + 1) % p.count]; sum += a.x * b.y - b.x * a.y }
        return sum / 2
    }

    static func contains(_ p: [Vec2], _ q: Vec2) -> Bool {
        var inside = false, j = p.count - 1
        for i in p.indices {
            if (p[i].y > q.y) != (p[j].y > q.y), q.x < (p[j].x - p[i].x) * (q.y - p[i].y) / (p[j].y - p[i].y) + p[i].x { inside.toggle() }
            j = i
        }
        return inside
    }

    @inline(__always) private static func cross(_ a: Vec2, _ b: Vec2, _ c: Vec2) -> Double { (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x) }

    /// Turns outer outlines one way and holes the other, by how deeply each is nested.
    static func oriented(_ rings: [[Vec2]]) -> [(points: [Vec2], isHole: Bool)] {
        rings.enumerated().map { i, ring in
            let test = (ring[0] + ring[1]) / 2, depth = rings.enumerated().filter { $0.offset != i && contains($0.element, test) }.count, hole = depth % 2 == 1
            return ((area(ring) > 0) == hole ? ring.reversed() : ring, hole)
        }
    }

    static func triangles(_ rings: [(points: [Vec2], isHole: Bool)]) -> [Vec2] {
        var out: [Vec2] = []
        let outers = rings.filter { !$0.isHole }.map(\.points)
        var holes = [[[Vec2]]](repeating: [], count: outers.count)
        for h in rings where h.isHole {
            // A hole belongs to the smallest outline around it.
            let owners = outers.indices.filter { contains(outers[$0], (h.points[0] + h.points[1]) / 2) }
            if let o = owners.min(by: { area(outers[$0]) < area(outers[$1]) }) { holes[o].append(h.points) }
        }
        for (i, o) in outers.enumerated() {
            var part: [Vec2] = []
            clip(join(o, holes[i]), into: &part)
            var covered = 0.0
            for t in stride(from: 0, to: part.count - 2, by: 3) { covered += abs(area([part[t], part[t + 1], part[t + 2]])) }
            let wanted = holes[i].reduce(abs(area(o))) { $0 - abs(area($1)) }
            // Outlines that touch or cross themselves cannot be cut corner by corner, so they are sliced instead.
            out += abs(covered - wanted) > wanted * 0.002 ? slices([o] + holes[i]) : part
        }
        return out
    }

    /// Cuts any outline into flat strips between neighbouring corner heights. Slower and with more triangles, but it cannot fail.
    static func slices(_ rings: [[Vec2]]) -> [Vec2] {
        var edges: [(a: Vec2, b: Vec2)] = []
        for r in rings { for i in r.indices { let a = r[i], b = r[(i + 1) % r.count]; if a.y != b.y { edges.append(a.y < b.y ? (a, b) : (b, a)) } } }
        var out: [Vec2] = []
        let levels = Set(edges.flatMap { [$0.a.y, $0.b.y] }).sorted()
        func x(_ e: (a: Vec2, b: Vec2), _ y: Double) -> Double { e.a.x + (e.b.x - e.a.x) * (y - e.a.y) / (e.b.y - e.a.y) }
        for (low, high) in zip(levels, levels.dropFirst()) where high - low > 1e-9 {
            let middle = (low + high) / 2
            let across = edges.filter { $0.a.y < middle && $0.b.y > middle }.sorted { x($0, middle) < x($1, middle) }
            for k in stride(from: 0, to: across.count - 1, by: 2) {
                let l = across[k], r = across[k + 1]
                let p0 = Vec2(x(l, low), low), p1 = Vec2(x(r, low), low), p2 = Vec2(x(r, high), high), p3 = Vec2(x(l, high), high)
                out += [p0, p1, p2, p0, p2, p3]
            }
        }
        return out
    }

    /// Connects holes to the outline with a cut of no width.
    private static func join(_ outer: [Vec2], _ holes: [[Vec2]]) -> [Vec2] {
        var p = outer
        for hole in holes.sorted(by: { ($0.map(\.x).max() ?? 0) > ($1.map(\.x).max() ?? 0) }) {
            guard let h = hole.indices.max(by: { hole[$0].x < hole[$1].x }) else { continue }
            let from = hole[h]
            var hit = Double.infinity, best = -1
            for i in p.indices {
                let a = p[i], b = p[(i + 1) % p.count]
                guard (a.y > from.y) != (b.y > from.y) || a.y == from.y else { continue }
                let x = a.y == b.y ? min(a.x, b.x) : a.x + (from.y - a.y) / (b.y - a.y) * (b.x - a.x)
                if x >= from.x - 1e-9, x < hit { hit = x; best = a.x > b.x ? i : (i + 1) % p.count }
            }
            guard best >= 0 else { continue }
            // A corner inside the triangle to that point would block the cut, so the corner is used instead.
            let wall = Vec2(hit, from.y), target = p[best]
            var angle = abs(target.y - from.y) / max(target.x - from.x, 1e-12)
            for i in p.indices where i != best {
                let q = p[i]
                guard q.x >= from.x, inTriangle(q, from, wall, target) || inTriangle(q, from, target, wall) else { continue }
                let steep = abs(q.y - from.y) / max(q.x - from.x, 1e-12)
                if steep < angle || (steep == angle && q.x < p[best].x) { angle = steep; best = i }
            }
            p = Array(p[...best]) + Array(hole[h...]) + Array(hole[...h]) + Array(p[best...])
        }
        return p
    }

    private static func inTriangle(_ q: Vec2, _ a: Vec2, _ b: Vec2, _ c: Vec2) -> Bool { cross(a, b, q) >= 0 && cross(b, c, q) >= 0 && cross(c, a, q) >= 0 }

    private static func clip(_ p: [Vec2], into out: inout [Vec2]) {
        guard p.count > 2 else { return }
        var next = p.indices.map { ($0 + 1) % p.count }, previous = p.indices.map { ($0 + p.count - 1) % p.count }
        var left = p.count, i = 0, misses = 0
        while left > 2 {
            let a = previous[i], c = next[i], turn = cross(p[a], p[i], p[c])
            var isEar = turn > 1e-12
            if isEar {
                var k = next[c]
                while k != a {
                    let q = p[k]
                    if cross(p[previous[k]], q, p[next[k]]) <= 0, q != p[a], q != p[i], q != p[c], inTriangle(q, p[a], p[i], p[c]) { isEar = false; break }
                    k = next[k]
                }
            }
            // Points on a straight line add nothing. After a full round without an ear, rounding has made the shape touch itself, and any corner will do.
            let flat = abs(turn) <= 1e-12
            if isEar || flat || misses > left {
                if !flat { out += [p[a], p[i], p[c]] }
                next[a] = c; previous[c] = a; left -= 1; misses = 0; i = c
            } else { i = c; misses += 1 }
        }
    }
}

/// Mirrors MeshVertex in Spatial.metal.
struct MeshVertex {
    var x, y, z, nx, ny, nz, material: Float
    init(_ p: Vec2, _ z: Double, _ n: SIMD3<Double>, _ m: Float) { x = Float(p.x); y = Float(p.y); self.z = Float(z); nx = Float(n.x); ny = Float(n.y); nz = Float(n.z); material = m }
}

private struct MeshUniforms {
    var toClip: simd_float4x4
    var toWorld: simd_float4x4
    var normalMatrix: simd_float3x3
    var eye: SIMD4<Float>
    var frontColor: SIMD4<Float>
    var sideColor: SIMD4<Float>
    var surface: SIMD4<Float>
    var extra: SIMD4<Float>
}

struct TextMesh {
    var buffer: MTLBuffer
    var count: Int
    var low: SIMD3<Double>
    var high: SIMD3<Double>
}

struct MeshCache {
    struct Outline { var rings: [(points: [Vec2], isHole: Bool)]; var triangles: [Vec2] }
    var outlines: [String: Outline] = [:]
    var meshes: [(key: String, mesh: TextMesh)] = []
}

extension Renderer {
    /// Letter outlines at a size of 100, with Y pointing down.
    private func outline(_ glyph: CGGlyph, _ name: String) -> MeshCache.Outline? {
        let key = "\(name)|\(glyph)"
        if let o = meshes.outlines[key] { return o }
        let font = FontLibrary.shared.font(name, size: 100)
        guard let path = FontLibrary.shared.outline(glyph, font) else { return nil }
        let rings = path.normalized(using: .winding).bezierPaths.compactMap { p -> [Vec2]? in
            var pts: [Vec2] = []
            for q in p.flattened(tolerance: 0.05) { let v = Vec2(q.x, -q.y); if pts.last.map({ simd_distance($0, v) > 0.02 }) ?? true { pts.append(v) } }
            if let a = pts.first, let b = pts.last, pts.count > 1, simd_distance(a, b) <= 0.02 { pts.removeLast() }
            return pts.count > 2 && abs(Triangulator.area(pts)) > 0.05 ? pts : nil
        }
        let sorted = Triangulator.oriented(rings), o = MeshCache.Outline(rings: sorted, triangles: Triangulator.triangles(sorted))
        meshes.outlines[key] = o
        return o
    }

    private func textMesh(_ c: Text3DContent, _ k: LayerValues, font name: String) -> TextMesh? {
        let size = max(k.s(c.size), 1), tracking = k.s(c.tracking) / 1000 * size, depth = max(k.s(c.depth), 0.5), bevel = min(max(k.s(c.bevelSize), 0), depth / 2 - 0.1, size / 8), parts = min(max(c.bevelSegments, 1), 8)
        let key = "\(c.string)|\(name)|\(size)|\(tracking)|\(depth)|\(bevel)|\(parts)"
        if let hit = meshes.meshes.first(where: { $0.key == key }) { return hit.mesh }

        // The cross section of the edge, from the front face over the bevel, along the side and around the back.
        struct Ring { var out, z: Double; var normal: Vec2 }
        var bands: [(Ring, Ring)] = []
        let front = -depth / 2, back = depth / 2
        if bevel > 0.05 {
            if parts == 1 {
                let n = 0.5.squareRoot()
                bands.append((Ring(out: 0, z: front, normal: Vec2(n, -n)), Ring(out: bevel, z: front + bevel, normal: Vec2(n, -n))))
                bands.append((Ring(out: bevel, z: back - bevel, normal: Vec2(n, n)), Ring(out: 0, z: back, normal: Vec2(n, n))))
            } else {
                let arc = (0...parts).map { i -> Ring in
                    let a: Double = Double(i) / Double(parts) * Double.pi / 2, s = sin(a), c = cos(a)
                    return Ring(out: bevel * s, z: front + bevel * (1 - c), normal: Vec2(s, -c))
                }
                for i in 0..<parts {
                    bands.append((arc[i], arc[i + 1]))
                    bands.append((Ring(out: arc[i + 1].out, z: -arc[i + 1].z, normal: Vec2(arc[i + 1].normal.x, -arc[i + 1].normal.y)), Ring(out: arc[i].out, z: -arc[i].z, normal: Vec2(arc[i].normal.x, -arc[i].normal.y))))
                }
            }
        }
        bands.append((Ring(out: bevel, z: front + bevel, normal: Vec2(1, 0)), Ring(out: bevel, z: back - bevel, normal: Vec2(1, 0))))

        let font = FontLibrary.shared.font(name, size: 100), unit = size / 100, lines = c.string.components(separatedBy: "\n"), cap = Double(CTFontGetCapHeight(font)) * unit, leading = size * 1.2
        var v: [MeshVertex] = []
        for (row, line) in lines.enumerated() where !line.isEmpty {
            let text = NSAttributedString(string: line, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font, NSAttributedString.Key(kCTLigatureAttributeName as String): 0]), ct = CTLineCreateWithAttributedString(text)
            var glyphs: [(CGGlyph, Double, String)] = [], n = 0
            for run in CTLineGetGlyphRuns(ct) as! [CTRun] {
                let count = CTRunGetGlyphCount(run), all = CFRange(location: 0, length: 0)
                var g = [CGGlyph](repeating: 0, count: count), p = [CGPoint](repeating: .zero, count: count)
                CTRunGetGlyphs(run, all, &g); CTRunGetPositions(run, all, &p)
                let used = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName as String] as! CTFont
                for i in 0..<count { glyphs.append((g[i], Double(p[i].x) * unit + tracking * Double(n), CTFontCopyPostScriptName(used) as String)); n += 1 }
            }
            let width = CTLineGetTypographicBounds(ct, nil, nil, nil) * unit + tracking * Double(max(n - 1, 0)), base = cap / 2 + (Double(row) - Double(lines.count - 1) / 2) * leading
            for (glyph, x, used) in glyphs {
                guard let o = outline(glyph, used) else { continue }
                let shift = Vec2(x - width / 2, base)
                for t in o.triangles { let p = t * unit + shift; v.append(MeshVertex(p, front, [0, 0, -1], 0)) }
                for t in o.triangles { let p = t * unit + shift; v.append(MeshVertex(p, back, [0, 0, 1], 0)) }
                for ring in o.rings { Self.wall(ring.points.map { $0 * unit + shift }, bands.map { (($0.0.out, $0.0.z, $0.0.normal), ($0.1.out, $0.1.z, $0.1.normal)) }, into: &v) }
            }
        }
        guard !v.isEmpty, let b = gpu.device.makeBuffer(bytes: v, length: v.count * MemoryLayout<MeshVertex>.stride, options: .storageModeShared) else { return nil }
        var low = SIMD3<Double>(repeating: .infinity), high = -low
        for q in v { let p = SIMD3<Double>(Double(q.x), Double(q.y), Double(q.z)); low = simd_min(low, p); high = simd_max(high, p) }
        let mesh = TextMesh(buffer: b, count: v.count, low: low, high: high)
        meshes.meshes.append((key, mesh))
        if meshes.meshes.count > 4 { meshes.meshes.removeFirst() }
        return mesh
    }

    private typealias Edge = (out: Double, z: Double, normal: Vec2)

    /// Sides of one outline. Curves get smooth shading, real corners stay hard.
    private static func wall(_ p: [Vec2], _ bands: [(Edge, Edge)], into v: inout [MeshVertex]) {
        let n = p.count
        let edges = p.indices.map { i -> Vec2 in let d = p[(i + 1) % n] - p[i], l = max(simd_length(d), 1e-9); return Vec2(d.y, -d.x) / l }
        var soft = [Vec2?](repeating: nil, count: n), miter = [Vec2](repeating: .zero, count: n)
        for i in 0..<n {
            let a = edges[(i + n - 1) % n], b = edges[i], d = simd_dot(a, b), sum = a + b
            if d > 0.8 { soft[i] = simd_normalize(sum) }
            // Long spikes at sharp corners are cut short.
            miter[i] = d > -0.9 ? sum / max(1 + d, 0.5) : b
        }
        v.reserveCapacity(v.count + n * bands.count * 6)
        for i in 0..<n {
            let j = (i + 1) % n, ni = soft[i] ?? edges[i], nj = soft[j] ?? edges[i]
            for (a, b) in bands {
                func corner(_ k: Int, _ normal: Vec2, _ e: Edge) -> MeshVertex { MeshVertex(p[k] + miter[k] * e.out, e.z, SIMD3(normal.x * e.normal.x, normal.y * e.normal.x, e.normal.y), 1) }
                let q0 = corner(i, ni, a), q1 = corner(j, nj, a), q2 = corner(i, ni, b), q3 = corner(j, nj, b)
                v += [q0, q1, q2, q2, q1, q3]
            }
        }
    }

    func drawText3D(_ c: Text3DContent, _ k: LayerValues, _ place: SpatialPlacement, _ s: Stage) throws -> Surface? {
        let font = fontName(c.fontName, c.fontAssetID)
        guard let mesh = textMesh(c, k, font: font) else { return nil }
        var near = Double.infinity, far = 0.0
        for i in 0..<8 {
            let p = SIMD4<Double>(i & 1 == 0 ? mesh.low.x : mesh.high.x, i & 2 == 0 ? mesh.low.y : mesh.high.y, i & 4 == 0 ? mesh.low.z : mesh.high.z, 1), w = (place.toFrame * p).w
            near = min(near, w); far = max(far, w)
        }
        guard far > 1e-3 else { return nil }
        near = max(near * 0.98, far * 0.002)
        let clip = SpatialPlacement.clip(s.comp.size, depth: near...(far * 1.02))
        var environment: Surface?
        if let id = c.environmentAssetID, let asset = project.asset(id) {
            let key = "environment|\(asset.fileName)"
            if let hit = rasters[key] { environment = hit.surface }
            else if let image = try? library.image(asset) { let made = try ImageFile.texture(image, gpu: gpu, pass: pass); rasters[key] = LayerImage(surface: made, origin: .zero, scale: 1); environment = made }
            else { note(missing: id) }
        }
        let w = place.toWorld, upper = simd_double3x3(columns: (SIMD3(w.columns.0.x, w.columns.0.y, w.columns.0.z), SIMD3(w.columns.1.x, w.columns.1.y, w.columns.1.z), SIMD3(w.columns.2.x, w.columns.2.y, w.columns.2.z)))
        let normal = abs(upper.determinant) > 1e-12 ? upper.inverse.transpose : matrix_identity_double3x3
        let lights = s.lights.map(LightUniform.init), front = k(c.frontColor), side = k(c.sideColor)
        var u = MeshUniforms(toClip: simd_float4x4(clip * place.toFrame), toWorld: simd_float4x4(w),
                             normalMatrix: simd_float3x3(columns: (SIMD3<Float>(normal.columns.0), SIMD3<Float>(normal.columns.1), SIMD3<Float>(normal.columns.2))),
                             eye: SIMD4(SIMD3<Float>(place.eye), Float(lights.count)), frontColor: SIMD4<Float>(SIMD4<Double>(front)), sideColor: SIMD4<Float>(SIMD4<Double>(side)),
                             surface: SIMD4(Float(c.frontMaterial.rawValue), Float(c.sideMaterial.rawValue), Float(k.s(c.roughness)), Float(k.s(c.reflection))),
                             extra: SIMD4(Float(k.s(c.environmentRotation) * .pi / 180), 1, environment == nil ? 0 : 1, Float(1 / max(mesh.high.y - mesh.low.y, 1))))
        let (color, depth) = try multisampled(s.width, s.height), out = try pass.surface(s.width, s.height)
        let pipeline = try gpu.renderPipeline(vertex: "meshVertex", fragment: "meshFragment", blend: .over, depth: true, samples: 4)
        pass.render(to: color, clear: .zero, depth: depth, resolve: out.texture) { e in
            e.setRenderPipelineState(pipeline)
            e.setDepthStencilState(gpu.depthState)
            e.setVertexBuffer(mesh.buffer, offset: 0, index: 0)
            e.setVertexBytes(&u, length: MemoryLayout<MeshUniforms>.stride, index: 1)
            e.setFragmentBytes(&u, length: MemoryLayout<MeshUniforms>.stride, index: 0)
            if lights.isEmpty { var none = [Float](repeating: 0, count: 16); e.setFragmentBytes(&none, length: 64, index: 1) }
            else { lights.withUnsafeBytes { e.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) } }
            e.setFragmentTexture(environment?.texture ?? gpu.blank, index: 0)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: mesh.count)
        }
        return out
    }

    private func multisampled(_ w: Int, _ h: Int) throws -> (MTLTexture, MTLTexture) {
        if let t = depthTargets, t.color.width == w, t.color.height == h { return (t.color, t.depth) }
        func make(_ f: MTLPixelFormat) throws -> MTLTexture {
            let d = MTLTextureDescriptor()
            d.textureType = .type2DMultisample; d.sampleCount = 4; d.pixelFormat = f; d.width = w; d.height = h; d.usage = .renderTarget
            #if targetEnvironment(simulator)
            d.storageMode = .private
            #else
            // The samples never leave the GPU's own tile memory, so they cost no RAM.
            d.storageMode = gpu.device.supportsFamily(.apple2) ? .memoryless : .private
            #endif
            guard let t = gpu.device.makeTexture(descriptor: d) else { throw RenderError.outOfMemory }
            return t
        }
        let t = (color: try make(.rgba16Float), depth: try make(.depth32Float))
        depthTargets = t
        return (t.color, t.depth)
    }
}
