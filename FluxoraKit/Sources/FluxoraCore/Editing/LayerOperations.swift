import Foundation
import simd

public extension Composition {

    /// A name that is not used by another layer. Expressions look layers up by name.
    func uniqueLayerName(_ base: String) -> String {
        let names = Set(layers.map(\.name))
        guard names.contains(base) else { return base }
        var n = 2
        while names.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    mutating func insert(_ layer: Layer, above id: UUID? = nil) {
        var l = layer
        l.name = uniqueLayerName(layer.name)
        layers.insert(l, at: id.flatMap { index(of: $0) } ?? 0)
    }

    /// Removes layers and every link that pointed at them.
    mutating func removeLayers(_ ids: Set<UUID>) {
        layers.removeAll { ids.contains($0.id) }
        for i in layers.indices {
            if let p = layers[i].parentID, ids.contains(p) { layers[i].parentID = nil }
            if let m = layers[i].matte, ids.contains(m.layerID) { layers[i].matte = nil }
            for e in layers[i].effects.indices {
                for (k, v) in layers[i].effects[e].layerRefs where ids.contains(v) { layers[i].effects[e].layerRefs[k] = nil }
            }
        }
        pruneGroups()
    }

    /// Copies layers in place, above the originals. Links between copied layers point at the copies.
    @discardableResult
    mutating func duplicateLayers(_ ids: Set<UUID>) -> [UUID] {
        let originals = layers.filter { ids.contains($0.id) }
        guard let top = layers.firstIndex(where: { ids.contains($0.id) }) else { return [] }
        let copies = Self.relinked(originals.map { l in
            var c = l
            c.name = uniqueLayerName(l.name)
            return c
        })
        layers.insert(contentsOf: copies, at: top)
        return copies.map(\.id)
    }

    /// Gives layers fresh identities while keeping their links to each other.
    static func relinked(_ source: [Layer]) -> [Layer] {
        var map: [UUID: UUID] = [:]
        for l in source { map[l.id] = UUID() }
        return source.map { l in
            var c = l
            c.id = map[l.id]!
            if let p = l.parentID { c.parentID = map[p] ?? p }
            if let m = l.matte { c.matte = MatteLink(layerID: map[m.layerID] ?? m.layerID, mode: m.mode) }
            for i in c.effects.indices {
                c.effects[i].id = UUID()
                c.effects[i].layerRefs = c.effects[i].layerRefs.mapValues { map[$0] ?? $0 }
            }
            for i in c.masks.indices { c.masks[i].id = UUID() }
            return c
        }
    }

    /// Cuts layers in two at a time. Keyframes stay on both halves, so motion continues across the cut.
    @discardableResult
    mutating func splitLayers(_ ids: Set<UUID>, at time: Double) -> [UUID] {
        var made: [UUID] = []
        for id in ids {
            guard let i = index(of: id) else { continue }
            let l = layers[i], t = snapped(time)
            guard t > l.inPoint + frameDuration / 2, t < l.outPoint - frameDuration / 2 else { continue }
            var tail = Self.relinked([l])[0]
            tail.name = uniqueLayerName(l.name)
            tail.inPoint = t
            tail.audio.fadeIn = 0
            layers[i].outPoint = t
            layers[i].audio.fadeOut = 0
            layers.insert(tail, at: i)
            made.append(tail.id)
        }
        return made
    }

    mutating func trimIn(_ id: UUID, to time: Double) {
        guard let i = index(of: id) else { return }
        layers[i].inPoint = min(max(snapped(time), 0), layers[i].outPoint - frameDuration)
    }

    mutating func trimOut(_ id: UUID, to time: Double) {
        guard let i = index(of: id) else { return }
        layers[i].outPoint = max(snapped(time), layers[i].inPoint + frameDuration)
    }

    /// Moves whole layers, including their keyframes.
    mutating func moveLayers(_ ids: Set<UUID>, by delta: Double) {
        for i in layers.indices where ids.contains(layers[i].id) && !layers[i].isLocked {
            layers[i].startTime += delta; layers[i].inPoint += delta; layers[i].outPoint += delta
        }
    }

    /// Changes which part of the source shows without moving the layer on the timeline.
    mutating func slip(_ id: UUID, by delta: Double) {
        guard let i = index(of: id) else { return }
        layers[i].startTime += delta
    }

    mutating func reorder(_ ids: Set<UUID>, to destination: Int) {
        let moving = layers.filter { ids.contains($0.id) }
        let offset = layers.prefix(destination).filter { !ids.contains($0.id) }.count
        layers.removeAll { ids.contains($0.id) }
        layers.insert(contentsOf: moving, at: min(offset, layers.count))
    }

    /// Places layers one after another, optionally overlapping for transitions.
    mutating func sequence(_ orderedIDs: [UUID], overlap: Double) {
        var cursor: Double?
        for id in orderedIDs {
            guard let i = index(of: id) else { continue }
            if let c = cursor { moveLayers([id], by: snapped(c - overlap) - layers[i].inPoint) }
            cursor = layers[i].outPoint
        }
    }

    // MARK: Groups

    @discardableResult
    mutating func group(_ ids: Set<UUID>, name: String) -> UUID {
        let g = LayerGroup(name: name, colorLabel: groups.count % 8)
        groups.append(g)
        guard let top = layers.firstIndex(where: { ids.contains($0.id) }) else { return g.id }
        for i in layers.indices where ids.contains(layers[i].id) { layers[i].groupID = g.id }
        reorder(ids, to: top)
        pruneGroups()
        return g.id
    }

    mutating func ungroup(_ groupID: UUID) {
        for i in layers.indices where layers[i].groupID == groupID { layers[i].groupID = nil }
        pruneGroups()
    }

    private mutating func pruneGroups() {
        let used = Set(layers.compactMap(\.groupID))
        groups.removeAll { !used.contains($0.id) }
    }

    // MARK: Parenting

    func canParent(_ child: UUID, to parent: UUID) -> Bool {
        var next: UUID? = parent, visited = Set<UUID>()
        while let id = next, visited.insert(id).inserted {
            if id == child { return false }
            next = layer(id)?.parentID
        }
        return true
    }
}

public extension Project {

    /// Links a layer to a parent without making it jump on screen.
    mutating func setParent(_ parent: UUID?, for child: UUID, in compID: UUID, at time: Double) {
        guard let comp = composition(compID), let layer = comp.layer(child) else { return }
        if let parent, !comp.canParent(child, to: parent) { return }
        let evaluator = Evaluator(project: self, comp: comp)
        let parentWorld = comp.layer(parent).map { evaluator.worldMatrix($0, at: time) } ?? .identity
        let parentAngle = atan2(parentWorld.columns.0.y, parentWorld.columns.0.x) * 180 / .pi
        let oldParent = comp.layer(layer.parentID).map { evaluator.worldMatrix($0, at: time) } ?? .identity
        let oldAngle = atan2(oldParent.columns.0.y, oldParent.columns.0.x) * 180 / .pi
        func size(_ m: simd_double4x4) -> Vec2 { Vec2(simd_length(m.columns.0), simd_length(m.columns.1)) }
        let ratio = size(oldParent) / simd_max(size(parentWorld), Vec2(1e-6, 1e-6))
        let toParent = abs(parentWorld.determinant) > 1e-12 ? parentWorld.inverse : .identity
        let relative = toParent * oldParent
        updateLayer(child, in: compID) { l in
            l.parentID = parent
            l.transform.mapPositions { p in
                let q = relative.project(SIMD3(p[0], p[1], p.count > 2 ? p[2] : 0))
                return [q.x, q.y, q.z]
            }
            l.transform.scale.mapValues { s in [s[0] * ratio.x, s[1] * ratio.y] + s.dropFirst(2) }
            l.transform.rotation.mapValues { [$0[0] + oldAngle - parentAngle] }
        }
    }

    /// Moves layers into a new composition and puts one nested layer in their place.
    @discardableResult
    mutating func precompose(_ ids: Set<UUID>, in compID: UUID, name: String) -> UUID? {
        guard let comp = composition(compID), let top = comp.layers.firstIndex(where: { ids.contains($0.id) }) else { return nil }
        // A matte source has to travel with the layer that uses it.
        var moving = ids
        for l in comp.layers where moving.contains(l.id) { if let m = l.matte { moving.insert(m.layerID) } }
        var nested = Composition(name: name, width: comp.width, height: comp.height, fps: comp.fps, duration: comp.duration)
        nested.background = [0, 0, 0, 0]
        nested.motionBlur = comp.motionBlur
        nested.blendsInLinearLight = comp.blendsInLinearLight
        nested.layers = comp.layers.filter { moving.contains($0.id) }.map { l in
            var c = l
            if let p = c.parentID, !moving.contains(p) { c.parentID = nil }
            c.groupID = nil
            return c
        }
        var holder = Layer(name: name, content: .composition(nested.id), startTime: 0, duration: comp.duration,
                           transform: Transform(anchor: [Double(comp.width) / 2, Double(comp.height) / 2, 0],
                                                position: [Double(comp.width) / 2, Double(comp.height) / 2, 0]))
        holder.inPoint = nested.layers.map(\.inPoint).min() ?? 0
        holder.outPoint = nested.layers.map(\.outPoint).max() ?? comp.duration
        compositions.append(nested)
        update(compID) { c in
            c.removeLayers(moving)
            c.insert(holder, above: c.layers.indices.contains(top) ? c.layers[top].id : nil)
            if top >= c.layers.count - 1 { c.reorder([holder.id], to: c.layers.count) }
        }
        return holder.id
    }

    /// Scale and position that fit or fill the frame.
    mutating func fitLayer(_ id: UUID, in compID: UUID, fill: Bool, at time: Double) {
        guard let comp = composition(compID), let layer = comp.layer(id) else { return }
        let s = size(of: layer, in: comp)
        guard s.x > 0, s.y > 0 else { return }
        let ratio = comp.size / s, k = (fill ? max(ratio.x, ratio.y) : min(ratio.x, ratio.y)) * 100
        updateLayer(id, in: compID) { l in
            let t = l.localTime(time)
            l.transform.anchor.set([s.x / 2, s.y / 2, 0], at: t)
            l.transform.scale.set([k, k, 100], at: t)
            l.transform.setPosition([comp.size.x / 2, comp.size.y / 2, 0], at: t)
        }
    }

    /// Moves the anchor point without moving the picture.
    mutating func setAnchor(_ anchor: Vec2, for id: UUID, in compID: UUID, at time: Double) {
        guard let comp = composition(compID), let layer = comp.layer(id) else { return }
        let e = Evaluator(project: self, comp: comp), m = e.localMatrix(layer, at: time)
        let old = layer.transform.anchor.value(at: layer.localTime(time))
        let delta = m.project(anchor) - m.project(Vec2(old[0], old[1]))
        updateLayer(id, in: compID) { l in
            l.transform.anchor.mapValues { [$0[0] + anchor.x - old[0], $0[1] + anchor.y - old[1]] + $0.dropFirst(2) }
            l.transform.mapPositions { [$0[0] + delta.x, $0[1] + delta.y] + $0.dropFirst(2) }
        }
    }
}

public extension Property {
    /// Changes every stored value, and scales handles by the same change so curves keep their shape.
    mutating func mapValues(_ f: ([Double]) -> [Double]) {
        base = f(base)
        let h = 1e-3
        replaceKeyframes(keyframes.map { k in
            var n = k
            n.value = f(k.value)
            func eases(_ e: [Ease]) -> [Ease] {
                let shifted = f(k.value.indices.map { k.value[$0] + (e.indices.contains($0) ? e[$0].speed : 0) * h })
                return n.value.indices.map { Ease(speed: (shifted[$0] - n.value[$0]) / h, influence: e.indices.contains($0) ? e[$0].influence : 1.0 / 3) }
            }
            func tangent(_ t: [Double]?) -> [Double]? {
                guard let t else { return nil }
                let moved = f(k.value.indices.map { k.value[$0] + (t.indices.contains($0) ? t[$0] : 0) })
                return n.value.indices.map { moved[$0] - n.value[$0] }
            }
            n.easeIn = eases(k.easeIn); n.easeOut = eases(k.easeOut)
            n.tangentIn = tangent(k.tangentIn); n.tangentOut = tangent(k.tangentOut)
            return n
        })
    }
}

public extension Transform {
    mutating func setPosition(_ p: [Double], at t: Double) {
        if separatesPosition {
            positionX.set([p[0]], at: t); positionY.set([p[1]], at: t)
            if p.count > 2 { positionZ.set([p[2]], at: t) }
        } else {
            position.set(p, at: t)
        }
    }

    mutating func mapPositions(_ f: ([Double]) -> [Double]) {
        if separatesPosition {
            // Axes with different keyframes can only be shifted as a whole.
            let p = [positionX.base[0], positionY.base[0], positionZ.base[0]]
            let q = f(p)
            positionX.mapValues { [$0[0] + q[0] - p[0]] }
            positionY.mapValues { [$0[0] + q[1] - p[1]] }
            positionZ.mapValues { [$0[0] + (q.count > 2 ? q[2] - p[2] : 0)] }
        } else {
            position.mapValues(f)
        }
    }
}

// MARK: - Speed

public extension Layer {
    /// One speed for the whole clip. The same part of the source stays in view, so the clip gets shorter or longer.
    /// `sourceFrame` is the length of a source frame. Backwards playback starts on the last frame, not after it.
    mutating func setConstantSpeed(_ percent: Double, sourceDuration: Double?, sourceFrame: Double = 0) {
        guard content.canRetime else { return }
        let head = localTime(inPoint), map = RetimeMap(retime: retime, sourceDuration: sourceDuration)
        let first = map.rawSourceTime(head), last = map.rawSourceTime(localTime(outPoint))
        var a = min(first, last), b = max(first, last)
        if let d = sourceDuration { a = min(max(a, 0), d); b = min(max(b, 0), d) }
        retime.mode = .speed
        retime.speed = Property(percent)
        retime.pin(percent < 0 ? max(b - sourceFrame, a) : a, at: head)
        if b > a, abs(percent) > 0.01 { outPoint = inPoint + (b - a) / abs(percent / 100) }
    }

    /// Lays a ready-made velocity curve over the clip. It begins on the same source frame as before, or later when the curve
    /// runs backwards past the start of the source and there is enough footage to avoid that.
    mutating func applyVelocity(_ shape: Retime.VelocityShape, sourceDuration: Double?) {
        guard content.canRetime else { return }
        let head = localTime(inPoint), tail = localTime(outPoint), start = RetimeMap(retime: retime, sourceDuration: sourceDuration).rawSourceTime(head)
        retime.apply(shape, from: head, to: tail)
        retime.pin(start, at: head)
        guard let d = sourceDuration else { return }
        let map = RetimeMap(retime: retime, sourceDuration: d), times = (0...240).map { map.rawSourceTime(head + (tail - head) * Double($0) / 240) }
        let low = times.min() ?? 0, high = times.max() ?? 0
        if low < 0 { retime.pin(start - low, at: head) } else if high > d, low > 0 { retime.pin(start - min(high - d, low), at: head) }
    }
}
// MARK: - Frame size

public extension Composition {
    /// What happens to layers when the frame changes size.
    enum ResizeMode: Int, CaseIterable, Sendable {
        case keep, center, scale
        public var title: String { ["Stay in place", "Stay centred", "Scale with the frame"][rawValue] }
    }

    mutating func resize(width newWidth: Int, height newHeight: Int, mode: ResizeMode) {
        let old = size
        width = newWidth; height = newHeight
        guard mode != .keep, old != size else { return }
        let k = mode == .scale ? min(size.x / old.x, size.y / old.y) : 1, from = old / 2, to = size / 2
        func move(_ p: inout Property, _ map: ([Double]) -> [Double]) {
            p.base = map(p.base)
            p.replaceKeyframes(p.keyframes.map { key in
                var n = key
                n.value = map(key.value)
                // Speeds and path handles are distances, so they grow with the frame.
                n.easeIn = key.easeIn.map { Ease(speed: $0.speed * k, influence: $0.influence) }
                n.easeOut = key.easeOut.map { Ease(speed: $0.speed * k, influence: $0.influence) }
                n.tangentIn = key.tangentIn?.map { $0 * k }; n.tangentOut = key.tangentOut?.map { $0 * k }
                return n
            })
        }
        func place(_ v: [Double]) -> [Double] { v.enumerated().map { i, x in i == 0 ? (x - from.x) * k + to.x : i == 1 ? (x - from.y) * k + to.y : x * k } }
        for i in layers.indices where layers[i].parentID == nil {
            move(&layers[i].transform.position, place)
            move(&layers[i].transform.positionX) { [($0[0] - from.x) * k + to.x] }
            move(&layers[i].transform.positionY) { [($0[0] - from.y) * k + to.y] }
            move(&layers[i].transform.positionZ) { [$0[0] * k] }
            switch layers[i].content {
            case .camera(var c):
                move(&c.pointOfInterest, place)
                for path in [\CameraContent.zoom, \CameraContent.focusDistance] { move(&c[keyPath: path]) { $0.map { $0 * k } } }
                layers[i].content = .camera(c)
            case .light(var l): move(&l.pointOfInterest, place); layers[i].content = .light(l)
            default: if k != 1 { move(&layers[i].transform.scale) { $0.map { $0 * k } } }
            }
        }
    }

    /// A new frame rate moves edit points to the nearest new frame. Keyframes keep their exact times.
    mutating func setFrameRate(_ rate: Double) {
        guard rate > 0, rate != fps else { return }
        fps = rate
        for i in layers.indices {
            let a = snapped(layers[i].inPoint)
            layers[i].outPoint = max(snapped(layers[i].outPoint), a + frameDuration)
            layers[i].inPoint = a
        }
        if let w = workArea { let a = snapped(w.lowerBound); workArea = a...max(snapped(w.upperBound), a + frameDuration) }
        for i in markers.indices { markers[i].time = snapped(markers[i].time) }
    }
}