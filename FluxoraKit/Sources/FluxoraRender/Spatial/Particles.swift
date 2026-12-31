import Foundation
import Metal
import simd
import FluxoraCore

/// Where a layer with real depth sits: how its own space reaches the frame.
struct SpatialPlacement {
    /// Layer space, centred on the layer, to composition pixels in homogeneous form.
    var toFrame: simd_double4x4
    var toWorld: simd_double4x4
    var eye: SIMD3<Double>

    init(_ layer: Layer, _ ev: Evaluator, at t: Double, camera: CameraState) {
        let c = ev.comp.size / 2, centre = simd_double4x4.translation(c.x, c.y)
        toWorld = ev.worldMatrix(layer, at: t) * centre
        if layer.is3D {
            toFrame = ev.screenMatrix(layer, at: t, camera: camera) * centre
            eye = camera.position
        } else {
            // A flat layer still shows depth inside itself, seen straight on.
            let z = ev.defaultCamera.zoom
            toFrame = ev.worldMatrix(layer, at: t) * simd_double4x4(columns: ([1, 0, 0, 0], [0, 1, 0, 0], [c.x / z, c.y / z, 0, 1 / z], [c.x, c.y, 0, 1]))
            eye = ev.defaultCamera.position
        }
        for i in 0..<4 { toFrame[i].z = i == 3 ? 1 : 0 }
    }

    /// Frame positions to Metal clip space. With a depth range, z runs from 0 at the nearest point to 1 at the
    /// farthest, which needs the constant 1 that placements carry in their z row.
    static func clip(_ size: Vec2, depth: ClosedRange<Double>? = nil) -> simd_double4x4 {
        guard let d = depth else { return simd_double4x4(columns: ([2 / size.x, 0, 0, 0], [0, -2 / size.y, 0, 0], [0, 0, 0, 0], [-1, 1, 0.5, 1])) }
        let k = d.upperBound / max(d.upperBound - d.lowerBound, 1e-6)
        return simd_double4x4(columns: ([2 / size.x, 0, 0, 0], [0, -2 / size.y, 0, 0], [0, 0, -k * d.lowerBound, 0], [-1, 1, k, 1]))
    }
}

struct ParticleInstance {
    var center: SIMD4<Float>
    var color: SIMD4<Float>
    var axis: SIMD2<Float>
    var size: Float
    var rotation: Float
    var stretch: Float
    var seed: Float
    var pad = SIMD2<Float>.zero
}

struct ParticleUniforms { var comp: SIMD2<Float>; var sprite: Int32; var additive: Int32 }

/// Every particle is worked out directly from the time, so any frame can be shown in any order and always looks the same.
enum ParticleSystem {
    static let limit = 6000

    static func instances(_ c: ParticleContent, _ v: LayerValues, placement: SpatialPlacement, compSize: Vec2) -> [ParticleInstance] {
        let t = v.time
        func reader(_ p: Property) -> (Double) -> [Double] { let now = v(p); return p.isAnimated ? { p.value(at: $0) } : { _ in now } }
        let life = reader(c.life), lifeRandom = v.s(c.lifeRandom) / 100, longest = max(0.05, max(life(t)[0], c.life.keyframes.map { $0.value[0] }.max() ?? 0)) * (1 + lifeRandom)
        let begin = -max(v.s(c.preRoll), 0), rate = c.rate, constantRate = rate.varies ? nil : max(v.s(rate), 0)
        func born(_ x: Double) -> Double { constantRate.map { ($0) * (x - begin) } ?? max(0, rate.integral(from: begin, to: x)) }
        let oldest = max(begin, t - longest)
        guard t > begin else { return [] }

        var births: [(index: Int, time: Double)] = []
        let first = born(oldest), last = born(t)
        if let r = constantRate {
            guard r > 0 else { return [] }
            for k in stride(from: max(Int(first.rounded(.up)), 0), through: Int(last.rounded(.down)), by: 1) { births.append((k, begin + Double(k) / r)) }
        } else {
            // Steps sit on a fixed grid, so a particle's birth never depends on the frame being drawn.
            let h = 1.0 / 120
            var x = (oldest / h).rounded(.down) * h, n = born(x)
            while x < t {
                let y = min(x + h, t), m = born(y)
                if m > n { for k in stride(from: Int(n.rounded(.down)) + 1, through: Int(m.rounded(.down)), by: 1) { births.append((k, x + (y - x) * (Double(k) - n) / (m - n))) } }
                x = y; n = m
            }
        }
        if births.count > limit { births.removeFirst(births.count - limit) }

        let origin = reader(c.emitterPosition), extent = reader(c.emitterSize), speed = reader(c.speed), direction = reader(c.direction), spread = reader(c.spread)
        let speedRandom = v.s(c.speedRandom) / 100, g = v(c.gravity), w = v(c.wind), drag = max(v.s(c.drag), 0) / 100 * 3, sizeRandom = v.s(c.sizeRandom) / 100
        let turbulence = v.s(c.turbulence), tScale = max(v.s(c.turbulenceScale), 1), tSpeed = v.s(c.turbulenceSpeed) / 100, size = v.s(c.size), sizes = v(c.sizeOverLife), opacity = v.s(c.opacity) / 100, fades = v(c.opacityOverLife)
        let twinkle = v.s(c.twinkle) / 100, spin = v.s(c.spin) * .pi / 180, a = v(c.startColor), b = v(c.endColor), seed = Double(c.seed) * 13.7
        let m = placement.toFrame, unit = (simd_length(SIMD2(m.columns.0.x, m.columns.0.y)) + simd_length(SIMD2(m.columns.1.x, m.columns.1.y))) / 2
        func over(_ s: [Double], _ x: Double) -> Double { (x < 0.5 ? s[0] + (s[1] - s[0]) * ease(x * 2) : s[1] + (s[2] - s[1]) * ease(x * 2 - 1)) / 100 }
        func ease(_ x: Double) -> Double { x * x * (3 - 2 * x) }

        var out: [ParticleInstance] = []
        out.reserveCapacity(births.count)
        for (k, birth) in births {
            func r(_ n: Double) -> Double { (steppedRandom(Double(k), seed + n * 5.31) + 1) / 2 }
            let age = t - birth, span = max(life(birth)[0] * (1 + (r(1) * 2 - 1) * lifeRandom), 0.02)
            guard age >= 0, age < span else { continue }
            let x = age / span, o = origin(birth), e = extent(birth)
            var p = SIMD3(o[0], o[1], o[2])
            switch c.emitter {
            case .point: break
            case .line: p.x += (r(2) - 0.5) * e[0]; p.z += (r(4) - 0.5) * e[2]
            case .box: p += SIMD3((r(2) - 0.5) * e[0], (r(3) - 0.5) * e[1], (r(4) - 0.5) * e[2])
            case .sphere, .disc:
                let u = r(2) * 2 * .pi, q = c.emitter == .disc ? 0 : r(3) * 2 - 1, ring = (1 - q * q).squareRoot(), far = c.emitter == .disc ? r(4).squareRoot() : pow(r(4), 1.0 / 3)
                p += SIMD3(cos(u) * ring * e[0], (c.emitter == .disc ? sin(u) : q) * e[1], sin(u) * ring * e[2] * (c.emitter == .disc ? 0 : 1)) * far / 2
            case .grid:
                let n = 12, i = k % (n * n)
                p.x += (Double(i % n) / Double(n - 1) - 0.5) * e[0]; p.y += (Double(i / n) / Double(n - 1) - 0.5) * e[1]
            }
            let angle = (direction(birth)[0] + (r(5) - 0.5) * spread(birth)[0] - 90) * .pi / 180, tilt = (r(6) - 0.5) * min(spread(birth)[0], 180) * .pi / 180 * (c.emitterSize.base.count > 2 && e[2] != 0 ? 1 : 0.35)
            let velocity = SIMD3(cos(angle) * cos(tilt), sin(angle) * cos(tilt), sin(tilt)) * speed(birth)[0] * (1 + (r(7) * 2 - 1) * speedRandom)
            // Closed form of motion with air resistance, so no step by step simulation is needed.
            func state(_ s: Double) -> SIMD3<Double> {
                let f = drag > 1e-4 ? (1 - exp(-drag * s)) / drag : s, fall = drag > 1e-4 ? (s - f) / drag : s * s / 2
                var q = p + velocity * f + SIMD3(g[0], g[1], g[2]) * fall + SIMD3(w[0], w[1], w[2]) * s
                if turbulence > 0 {
                    let z = (birth + s) * tSpeed, u = p / tScale, grow = min(s, 1), i = seed + 0.1
                    q += SIMD3(smoothNoise(u.x + z + u.y * 0.7, i), smoothNoise(u.y + z * 0.9 + u.x * 0.6 + 40, i + 2), smoothNoise(u.z + z * 0.8 + 90, i + 4) * 0.5) * turbulence * grow
                    q += SIMD3(smoothNoise(Double(k) * 0.37 + z * 1.7, i + 6), smoothNoise(Double(k) * 0.41 + z * 1.6, i + 8), 0) * turbulence * grow * 0.4
                }
                return q
            }
            let q = state(age), screen = m * SIMD4(q.x, q.y, q.z, 1)
            guard screen.w > 0.02 else { continue }
            let pixels = min(size * (1 + (r(8) * 2 - 1) * sizeRandom) * max(over(sizes, x), 0) * unit / screen.w, compSize.x * 4)
            var alpha = opacity * max(over(fades, x), 0)
            if twinkle > 0 { alpha *= 1 - twinkle * (0.5 + 0.5 * sin(t * (4 + r(9) * 14) + r(10) * 40)) }
            guard pixels > 0.05, alpha > 0.002 else { continue }
            var axis = SIMD2<Float>(1, 0), stretch: Float = 1
            if c.sprite == .streak {
                let before = m * SIMD4(state(max(age - 1 / 60, 0)), 1), d = SIMD2(screen.x / screen.w - before.x / before.w, screen.y / screen.w - before.y / before.w), l = simd_length(d)
                if l > 1e-5 { axis = SIMD2<Float>(d / l) }
                stretch = Float(max(2.2, l * 1.6 / max(pixels, 1)))
            }
            let col = zip(a, b).map { $0 + ($1 - $0) * x }
            out.append(ParticleInstance(center: SIMD4(Float(screen.x), Float(screen.y), 0, Float(screen.w)), color: SIMD4(Float(col[0]), Float(col[1]), Float(col[2]), Float(alpha * (col.count > 3 ? col[3] : 1))),
                                        axis: axis, size: Float(pixels), rotation: Float(r(11) * 6.28 + spin * age * (r(12) < 0.5 ? -1 : 1)), stretch: stretch, seed: Float(r(13))))
        }
        // Solid sprites need the far ones first.
        if !c.isAdditive { out.sort { $0.center.w > $1.center.w } }
        return out
    }

    static func draw(_ all: [ParticleInstance], _ c: ParticleContent, into target: Surface, compSize: Vec2, weight: Float, pass: Pass, clear: Bool) throws {
        var u = ParticleUniforms(comp: SIMD2<Float>(compSize), sprite: Int32(c.sprite.rawValue), additive: c.isAdditive ? 1 : 0)
        let pipeline = try pass.gpu.renderPipeline(vertex: "particleVertex", fragment: "particleFragment", blend: c.isAdditive ? .add : .over)
        var scaled = all
        if weight < 1 { for i in scaled.indices { scaled[i].color.w *= weight } }
        let buffer = scaled.isEmpty ? nil : pass.gpu.device.makeBuffer(bytes: scaled, length: MemoryLayout<ParticleInstance>.stride * scaled.count, options: .storageModeShared)
        pass.render(to: target.texture, clear: clear ? [0, 0, 0, 0] : nil) { e in
            guard let buffer else { return }
            e.setRenderPipelineState(pipeline)
            e.setVertexBuffer(buffer, offset: 0, index: 0)
            e.setVertexBytes(&u, length: MemoryLayout<ParticleUniforms>.stride, index: 1)
            e.setFragmentBytes(&u, length: MemoryLayout<ParticleUniforms>.stride, index: 0)
            e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: scaled.count)
        }
    }
}
