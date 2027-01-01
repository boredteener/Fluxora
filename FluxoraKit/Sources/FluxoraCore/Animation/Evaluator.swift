import Foundation
import simd

public struct CameraState {
    /// World to camera. The camera looks along +Z.
    public var view: simd_double4x4
    public var zoom: Double
    public var position: SIMD3<Double>
    public var depthOfField: Bool
    public var focusDistance: Double
    public var aperture: Double
    public var blurLevel: Double

    /// Projects to composition pixels. Camera depth stays in w, so larger w is farther away.
    public func projection(center: Vec2) -> simd_double4x4 {
        simd_double4x4(columns: ([zoom, 0, 0, 0], [0, zoom, 0, 0], [center.x, center.y, 0, 1], [0, 0, 1, 0]))
    }
}

public struct LightState {
    public var kind: LightContent.Kind
    public var position: SIMD3<Double>
    public var direction: SIMD3<Double>
    public var color: SIMD3<Double>
    public var coneAngle: Double
    public var coneFeather: Double
    public var falloffRadius: Double
}

/// Reads animated values for one composition at any time. The renderer and the editor both use it, so the
/// numbers on screen are the numbers that get rendered.
public final class Evaluator {
    public let project: Project
    public let comp: Composition
    public let engine: ExpressionEngine?
    /// Loudness 0...1 of a layer at a composition time, for audio reactive expressions.
    public var audioAmplitude: ((UUID, Double) -> Double)?
    private let indexByID: [UUID: Int]
    private var depth = 0

    public init(project: Project, comp: Composition, engine: ExpressionEngine? = nil) {
        self.project = project; self.comp = comp; self.engine = engine
        indexByID = Dictionary(comp.layers.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
    }

    public func layer(_ id: UUID?) -> Layer? { id.flatMap { indexByID[$0] }.map { comp.layers[$0] } }

    // MARK: Values

    public func value(_ p: Property, _ layer: Layer, at compTime: Double) -> [Double] {
        let t = layer.localTime(compTime)
        let raw = p.value(at: t)
        guard p.hasActiveExpression, let engine, let source = p.expression, depth < 8 else { return raw }
        depth += 1
        defer { depth -= 1 }
        let index = (indexByID[layer.id] ?? 0) + 1
        return engine.evaluate(source, value: raw, scope: ExpressionScope(
            time: t, compTime: compTime, fps: comp.fps, compWidth: Double(comp.width), compHeight: Double(comp.height),
            compDuration: comp.duration, layerIndex: index, layerName: layer.name, inPoint: layer.inPoint - layer.startTime,
            outPoint: layer.outPoint - layer.startTime, seed: index, valueAt: { p.value(at: $0) }, keyTimes: p.keyframes.map(\.time),
            lookup: { [unowned self] name, path, time in self.lookup(name, path, time) }))
    }

    public func scalar(_ p: Property, _ layer: Layer, at t: Double) -> Double { value(p, layer, at: t).first ?? 0 }

    private func lookup(_ name: String, _ path: String, _ time: Double) -> [Double]? {
        let target: Layer?
        if name.hasPrefix("#"), let i = Int(name.dropFirst()) { target = comp.layers.indices.contains(i - 1) ? comp.layers[i - 1] : nil }
        else { target = comp.layers.first { $0.name == name } }
        guard let layer = target else { return nil }
        let parts = path.split(separator: ".", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else { return nil }
        switch parts[0] {
        case "transform":
            let tr = layer.transform
            switch parts[1] {
            case "position": return position(layer, at: time)
            case "xPosition": return [position(layer, at: time)[0]]
            case "yPosition": return [position(layer, at: time)[1]]
            case "zPosition": return [position(layer, at: time)[2]]
            case "scale": return value(tr.scale, layer, at: time)
            case "rotation": return value(tr.rotation, layer, at: time)
            case "rotationX": return value(tr.rotationX, layer, at: time)
            case "rotationY": return value(tr.rotationY, layer, at: time)
            case "opacity": return value(tr.opacity, layer, at: time)
            case "anchorPoint": return value(tr.anchor, layer, at: time)
            default: return nil
            }
        case "effect":
            guard parts.count == 3, let effect = layer.effects.first(where: { $0.name == parts[1] }) else { return nil }
            let key = parts[2]
            let p = effect.params[key] ?? effect.params.first { $0.key.caseInsensitiveCompare(key.replacingOccurrences(of: " ", with: "")) == .orderedSame }?.value
            return p.map { value($0, layer, at: time) }
        case "audio": return [audioAmplitude?(layer.id, time) ?? 0]
        case "layer":
            switch parts[1] {
            case "index": return [Double((indexByID[layer.id] ?? 0) + 1)]
            case "inPoint": return [layer.inPoint]
            case "outPoint": return [layer.outPoint]
            default: return nil
            }
        default: return nil
        }
    }

    // MARK: Transforms

    public func position(_ layer: Layer, at t: Double) -> [Double] {
        let tr = layer.transform
        if tr.separatesPosition {
            return [scalar(tr.positionX, layer, at: t), scalar(tr.positionY, layer, at: t), scalar(tr.positionZ, layer, at: t)]
        }
        let v = value(tr.position, layer, at: t)
        return v.count > 2 ? v : v + Array(repeating: 0, count: 3 - v.count)
    }

    /// Layer pixels to parent space.
    public func localMatrix(_ layer: Layer, at t: Double) -> simd_double4x4 {
        let tr = layer.transform
        let a = value(tr.anchor, layer, at: t), p = position(layer, at: t), s = value(tr.scale, layer, at: t)
        var angle = scalar(tr.rotation, layer, at: t)
        if layer.autoOrients {
            let h = 0.5 / comp.fps
            let p0 = position(layer, at: t - h), p1 = position(layer, at: t + h)
            let dx = p1[0] - p0[0], dy = p1[1] - p0[1]
            if dx * dx + dy * dy > 1e-8 { angle += atan2(dy, dx) * 180 / .pi }
        }
        let anchor = simd_double4x4.translation(-a[0], -a[1], layer.is3D && a.count > 2 ? -a[2] : 0)
        let scale = simd_double4x4.scale(s[0] / 100, s[1] / 100, s.count > 2 ? s[2] / 100 : 1)
        guard layer.is3D else { return .translation(p[0], p[1]) * .rotationZ(angle) * scale * anchor }
        let o = value(tr.orientation, layer, at: t)
        let rotation = simd_double4x4.rotationX(o[0]) * .rotationY(o[1]) * .rotationZ(o[2])
            * .rotationX(scalar(tr.rotationX, layer, at: t)) * .rotationY(scalar(tr.rotationY, layer, at: t)) * .rotationZ(angle)
        return .translation(p[0], p[1], p[2]) * rotation * scale * anchor
    }

    /// Layer pixels to composition space, including parents.
    public func worldMatrix(_ layer: Layer, at t: Double) -> simd_double4x4 {
        var m = localMatrix(layer, at: t)
        var parent = self.layer(layer.parentID), visited: Set<UUID> = [layer.id]
        while let p = parent, visited.insert(p.id).inserted {
            m = localMatrix(p, at: t) * m
            parent = self.layer(p.parentID)
        }
        return m
    }

    /// Layer pixels to composition pixels, with perspective for 3D layers.
    public func screenMatrix(_ layer: Layer, at t: Double, camera: CameraState?) -> simd_double4x4 {
        let world = worldMatrix(layer, at: t)
        guard layer.is3D else { return world }
        let c = camera ?? defaultCamera
        return c.projection(center: comp.size / 2) * c.view * world
    }

    /// Straight-on view where a layer at depth 0 appears at its own size.
    public var defaultCamera: CameraState {
        let w = Double(comp.width), z = w * 50 / 36, p = SIMD3(w / 2, Double(comp.height) / 2, -z)
        return CameraState(view: .translation(-p.x, -p.y, -p.z), zoom: z, position: p, depthOfField: false, focusDistance: z, aperture: 0, blurLevel: 0)
    }

    /// The topmost visible camera at this time.
    public func camera(at t: Double) -> CameraState {
        for layer in comp.layers where layer.isVisible && layer.isActive(at: t) {
            guard case .camera(let c) = layer.content else { continue }
            let p = position(layer, at: t)
            var eye = SIMD3(p[0], p[1], p[2])
            var world: simd_double4x4
            let tr = layer.transform, o = value(tr.orientation, layer, at: t)
            let spin = simd_double4x4.rotationX(o[0]) * .rotationY(o[1]) * .rotationZ(o[2])
                * .rotationX(scalar(tr.rotationX, layer, at: t)) * .rotationY(scalar(tr.rotationY, layer, at: t)) * .rotationZ(scalar(tr.rotation, layer, at: t))
            if c.usesPointOfInterest {
                let q = value(c.pointOfInterest, layer, at: t)
                world = .translation(eye.x, eye.y, eye.z) * Self.lookRotation(SIMD3(q[0], q[1], q[2]) - eye) * spin
            } else {
                world = .translation(eye.x, eye.y, eye.z) * spin
            }
            var parent = self.layer(layer.parentID), visited: Set<UUID> = [layer.id]
            while let q = parent, visited.insert(q.id).inserted { world = localMatrix(q, at: t) * world; parent = self.layer(q.parentID) }
            eye = SIMD3(world.columns.3.x, world.columns.3.y, world.columns.3.z)
            return CameraState(view: world.inverse, zoom: max(scalar(c.zoom, layer, at: t), 1), position: eye, depthOfField: c.depthOfField,
                               focusDistance: scalar(c.focusDistance, layer, at: t), aperture: scalar(c.aperture, layer, at: t), blurLevel: scalar(c.blurLevel, layer, at: t))
        }
        return defaultCamera
    }

    /// Rotation that turns +Z towards a direction while keeping the horizon level.
    static func lookRotation(_ direction: SIMD3<Double>) -> simd_double4x4 {
        let n = simd_length(direction)
        guard n > 1e-9 else { return .identity }
        let z = direction / n
        let down: SIMD3<Double> = abs(z.y) > 0.9999 ? [0, 0, 1] : [0, 1, 0]
        let x = simd_normalize(simd_cross(down, z)), y = simd_cross(z, x)
        return simd_double4x4(columns: (SIMD4(x, 0), SIMD4(y, 0), SIMD4(z, 0), [0, 0, 0, 1]))
    }

    public func lights(at t: Double) -> [LightState] {
        comp.layers.compactMap { layer in
            guard layer.isVisible, layer.isActive(at: t), case .light(let l) = layer.content else { return nil }
            // Lights always live in 3D, whatever the layer's own switch says.
            var placed = layer
            placed.is3D = true
            let m = worldMatrix(placed, at: t).columns.3
            let p = SIMD3(m.x, m.y, m.z), q = value(l.pointOfInterest, layer, at: t), c = value(l.color, layer, at: t)
            let d = SIMD3(q[0], q[1], q.count > 2 ? q[2] : 0) - p
            return LightState(kind: l.kind, position: p, direction: simd_length(d) > 1e-6 ? simd_normalize(d) : [0, 0, 1],
                              color: SIMD3(c[0], c[1], c[2]) * scalar(l.intensity, layer, at: t) / 100,
                              coneAngle: scalar(l.coneAngle, layer, at: t), coneFeather: scalar(l.coneFeather, layer, at: t),
                              falloffRadius: scalar(l.falloffRadius, layer, at: t))
        }
    }

    // MARK: Time

    public func retimeMap(_ layer: Layer) -> RetimeMap {
        RetimeMap(retime: layer.retime, sourceDuration: project.sourceDuration(of: layer))
    }

    /// Fastest movement of the layer's corners during the shutter, in pixels. Sets the motion blur sample count.
    public func travel(of layer: Layer, size: Vec2, from t0: Double, to t1: Double) -> Double {
        let corners = [Vec2(0, 0), Vec2(size.x, 0), Vec2(size.x, size.y), Vec2(0, size.y)]
        let steps = 4
        var total = 0.0
        var previous = corners.map { screenMatrix(layer, at: t0, camera: layer.is3D ? camera(at: t0) : nil).project($0) }
        for s in 1...steps {
            let t = t0 + (t1 - t0) * Double(s) / Double(steps)
            let m = screenMatrix(layer, at: t, camera: layer.is3D ? camera(at: t) : nil)
            let now = corners.map { m.project($0) }
            total += zip(now, previous).map { simd_distance($0, $1) }.max() ?? 0
            previous = now
        }
        return total
    }
}
