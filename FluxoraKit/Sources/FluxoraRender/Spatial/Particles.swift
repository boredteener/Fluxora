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
        let speedRandom = v.s(c.speedRandom) / 100, gv = v(c.gravity), wv = v(c.wind), drag = max(v.s(c.drag), 0) / 100 * 3, sizeRandom = v.s(c.sizeRandom) / 100
        let gravity = SIMD3<Double>(gv[0], gv[1], gv[2]), wind = SIMD3<Double>(wv[0], wv[1], wv[2])
        let turbulence = v.s(c.turbulence), tScale = max(v.s(c.turbulenceScale), 1), tSpeed = v.s(c.turbulenceSpeed) / 100, size = v.s(c.size), sizes = v(c.sizeOverLife), opacity = v.s(c.opacity) / 100, fades = v(c.opacityOverLife)
        let twinkle = v.s(c.twinkle) / 100, spin = v.s(c.spin) * .pi / 180, a = v(c.startColor), b = v(c.endColor), seed = Double(c.seed) * 13.7
        let m = placement.toFrame, unit = (simd_length(SIMD2(m.columns.0.x, m.columns.0.y)) + simd_length(SIMD2(m.columns.1.x, m.columns.1.y))) / 2
        func over(_ s: [Double], _ x: Double) -> Double { (x < 0.5 ? s[0] + (s[1] - s[0]) * ease(x * 2) : s[1] + (s[2] - s[1]) * ease(x * 2 - 1)) / 100 }
        func ease(_ x: Double) -> Double { x * x * (3 - 2 * x) }
        func first4(_ c: [Double]) -> SIMD4<Double> { SIMD4<Double>(c[0], c[1], c[2], c.count > 3 ? c[3] : 1) }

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
            case .line:
                p.x += (r(2) - 0.5) * e[0]
                p.z += (r(4) - 0.5) * e[2]
            case .box:
                p.x += (r(2) - 0.5) * e[0]
                p.y += (r(3) - 0.5) * e[1]
                p.z += (r(4) - 0.5) * e[2]
            case .sphere:
                // Cube root keeps the ball evenly filled.
                let turn = r(2) * 2 * Double.pi, height = r(3) * 2 - 1, far = pow(r(4), 1.0 / 3) / 2
                let ring = (1 - height * height).squareRoot()
                p.x += cos(turn) * ring * e[0] * far
                p.y += height * e[1] * far
                p.z += sin(turn) * ring * e[2] * far
            case .disc:
                let turn = r(2) * 2 * Double.pi, far = r(4).squareRoot() / 2
                p.x += cos(turn) * e[0] * far
                p.y += sin(turn) * e[1] * far
            case .grid:
                let n = 12, i = k % (n * n)
                p.x += (Double(i % n) / Double(n - 1) - 0.5) * e[0]
                p.y += (Double(i / n) / Double(n - 1) - 0.5) * e[1]
            }
            let width = spread(birth)[0], angle = (direction(birth)[0] + (r(5) - 0.5) * width - 90) * Double.pi / 180
            let depthSpread = e.count > 2 && e[2] != 0 ? 1.0 : 0.35
            let tilt = (r(6) - 0.5) * min(width, 180) * Double.pi / 180 * depthSpread
            let pace: Double = speed(birth)[0] * (1 + (r(7) * 2 - 1) * speedRandom)
            let velocity = SIMD3<Double>(cos(angle) * cos(tilt), sin(angle) * cos(tilt), sin(tilt)) * pace
            let start = p
            // Closed form of motion with air resistance, so no step by step simulation is needed.
            func state(_ s: Double) -> SIMD3<Double> {
                var f = s, fall = s * s / 2
                if drag > 1e-4 { f = (1 - exp(-drag * s)) / drag; fall = (s - f) / drag }
                var q = start
                q += velocity * f
                q += gravity * fall
                q += wind * s
                guard turbulence > 0 else { return q }
                let z = (birth + s) * tSpeed, u = start / tScale, i = seed + 0.1, own = Double(k), reach = turbulence * min(s, 1)
                let nx = smoothNoise(u.x + z + u.y * 0.7, i)
                let ny = smoothNoise(u.y + z * 0.9 + u.x * 0.6 + 40, i + 2)
                let nz = smoothNoise(u.z + z * 0.8 + 90, i + 4) * 0.5
                let mx = smoothNoise(own * 0.37 + z * 1.7, i + 6) * 0.4
                let my = smoothNoise(own * 0.41 + z * 1.6, i + 8) * 0.4
                q += SIMD3<Double>(nx + mx, ny + my, nz) * reach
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
                let before = m * SIMD4<Double>(state(max(age - 1.0 / 60, 0)), 1)
                let now = SIMD2<Double>(screen.x, screen.y) / screen.w, then = SIMD2<Double>(before.x, before.y) / before.w
                let d = now - then, l = simd_length(d)
                if l > 1e-5 { axis = SIMD2<Float>(d / l) }
                stretch = Float(max(2.2, l * 1.6 / max(pixels, 1)))
            }
            let mixed = first4(a) + (first4(b) - first4(a)) * x
            let turn: Double = r(11) * 6.28 + spin * age * (r(12) < 0.5 ? -1 : 1)
            let color = SIMD4<Float>(Float(mixed.x), Float(mixed.y), Float(mixed.z), Float(alpha * mixed.w))
            out.append(ParticleInstance(center: SIMD4<Float>(Float(screen.x), Float(screen.y), 0, Float(screen.w)), color: color, axis: axis, size: Float(pixels), rotation: Float(turn), stretch: stretch, seed: Float(r(13))))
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
