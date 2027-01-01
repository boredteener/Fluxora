import SwiftUI
import FluxoraCore
import FluxoraRender

extension EditorModel {
    // MARK: Values

    /// Sets a value now. Animated properties get a keyframe, others simply change. Every selected layer that has the
    /// same property follows.
    func set(_ ref: PropRef, _ value: [Double], gesture: String? = nil) {
        let t = time
        editSelected(ref.title, gesture: gesture) { l in Self.put(value, ref, &l, t) }
    }

    static func put(_ value: [Double], _ ref: PropRef, _ l: inout Layer, _ t: Double) {
        guard var p = ref.get(l) else { return }
        var v = value
        // Layers can store more numbers than are shown, such as the depth of a flat layer.
        let old = p.value(at: l.localTime(t))
        if old.count > v.count { v += old.dropFirst(v.count) }
        p.set(v, at: l.localTime(t))
        if ref.style.isStepped, let k = p.keyframe(near: l.localTime(t)) { p.updateKeyframe(k.id) { $0.outgoing = .hold } }
        ref.set(&l, p)
    }

    func reset(_ ref: PropRef) { if let d = ref.defaults { set(ref, d) } }

    func keyframe(_ ref: PropRef, _ l: Layer) -> Keyframe? { ref.get(l)?.keyframe(near: l.localTime(time), tolerance: comp.frameDuration * 0.4) }

    /// Adds a keyframe at the playhead, or removes the one that is there.
    func toggleKey(_ ref: PropRef) {
        let t = time, near = comp.frameDuration * 0.4
        guard let first = primary, let mine = ref.get(first) else { return }
        let removes = mine.keyframe(near: first.localTime(t), tolerance: near) != nil
        editSelected(removes ? "Remove Keyframe" : "Add Keyframe") { l in
            let at = l.localTime(t)
            if let shape = ref.path, var p = shape.get(l) {
                if removes { if let k = p.timing.keyframe(near: at, tolerance: near) { p.removeKeyframe(k.id) } }
                else if p.isAnimated { p.set(p.path(at: at), at: at) } else { p.startAnimating(at: at) }
                shape.set(&l, p)
                return
            }
            guard var p = ref.get(l) else { return }
            if removes {
                if let k = p.keyframe(near: at, tolerance: near) { p.removeKeyframes([k.id], fallback: at) }
            } else {
                let id = p.addKeyframe(at: at)
                if ref.style.isStepped { p.updateKeyframe(id) { $0.outgoing = .hold } }
            }
            ref.set(&l, p)
        }
        if !removes { graphProp = ref.id }
    }

    func clearKeys(_ ref: PropRef) {
        let t = time
        editSelected("Remove Animation") { l in
            if let shape = ref.path, let p = shape.get(l) { shape.set(&l, AnimatedPath(p.path(at: l.localTime(t)))); return }
            guard var p = ref.get(l) else { return }
            p.removeAllKeyframes(keepingValueAt: l.localTime(t))
            ref.set(&l, p)
        }
    }

    func jumpKey(_ ref: PropRef, forward: Bool) {
        guard let l = primary, let p = ref.get(l) else { return }
        let now = l.localTime(time), e = comp.frameDuration / 2
        if let k = forward ? p.keyframes.first(where: { $0.time > now + e }) : p.keyframes.last(where: { $0.time < now - e }) { seek(k.time + l.startTime, snap: false) }
    }

    func editProperty(_ ref: PropRef, _ name: String, gesture: String? = nil, _ change: (inout Property) -> Void) {
        editLayer(primaryID, name, gesture: gesture) { l in
            guard var p = ref.get(l) else { return }
            change(&p)
            ref.set(&l, p)
        }
    }

    // MARK: Selected keyframes

    /// Selected keyframes of one property.
    func selectedKeys(_ prop: String, _ layer: UUID) -> Set<UUID> { Set(keys.filter { $0.prop == prop && $0.layer == layer }.map(\.key)) }

    func selectAllKeys(_ ref: PropRef) {
        guard let l = primary, let p = ref.get(l) else { return }
        keys = Set(p.keyframes.map { KeyRef(layer: l.id, prop: ref.id, key: $0.id) })
        graphProp = ref.id
    }

    /// Runs a change on every property that has selected keyframes.
    func editKeys(_ name: String, gesture: String? = nil, _ change: (inout Property, Set<UUID>) -> Void) {
        let groups = Dictionary(grouping: keys, by: { [$0.layer.uuidString, $0.prop] })
        guard !groups.isEmpty else { return }
        editComp(name, gesture: gesture) { c in
            for group in groups.values {
                guard let i = c.index(of: group[0].layer), !c.layers[i].isLocked, let ref = PropIndex.find(group[0].prop, in: c.layers[i]), var p = ref.get(c.layers[i]) else { continue }
                change(&p, Set(group.map(\.key)))
                ref.set(&c.layers[i], p)
            }
        }
    }

    func deleteKeys() {
        let groups = Dictionary(grouping: keys, by: { [$0.layer.uuidString, $0.prop] }), t = time
        editComp("Delete Keyframes") { c in
            for group in groups.values {
                guard let i = c.index(of: group[0].layer), let ref = PropIndex.find(group[0].prop, in: c.layers[i]) else { continue }
                if let shape = ref.path, var p = shape.get(c.layers[i]) {
                    group.forEach { p.removeKeyframe($0.key) }
                    shape.set(&c.layers[i], p)
                } else if var p = ref.get(c.layers[i]) {
                    p.removeKeyframes(Set(group.map(\.key)), fallback: c.layers[i].localTime(t))
                    ref.set(&c.layers[i], p)
                }
            }
        }
        keys = []
    }

    func applyEase(_ e: Property.EaseCommand) { editKeys(e.title) { $0.apply(e, to: $1) } }

    func moveKeys(from start: Project, by delta: Double, gesture: String) {
        // Every step of the drag starts again from the original, so passing over other keyframes never removes them.
        let groups = Dictionary(grouping: keys, by: { [$0.layer.uuidString, $0.prop] }), id = compID
        edit("Move Keyframes", gesture: gesture) { p in
            p = start
            p.update(id) { c in
                for group in groups.values {
                    guard let i = c.index(of: group[0].layer), !c.layers[i].isLocked, let ref = PropIndex.find(group[0].prop, in: c.layers[i]), var q = ref.get(c.layers[i]) else { continue }
                    q.moveKeyframes(Set(group.map(\.key)), by: delta)
                    ref.set(&c.layers[i], q)
                }
            }
        }
    }

    func reverseKeys() { editKeys("Reverse Keyframes") { $0.reverseKeyframes($1) } }

    /// Spreads or squeezes selected keyframes about the first of them.
    func stretchKeys(by k: Double) {
        editKeys("Stretch Keyframes") { p, ids in
            guard let first = p.keyframes.first(where: { ids.contains($0.id) }) else { return }
            p.stretchKeyframes(ids, about: first.time, by: k)
        }
    }

    func copyKeys() {
        let c = comp
        let groups = Dictionary(grouping: keys, by: { [$0.layer.uuidString, $0.prop] })
        var out: [Clipboard.Keys] = []
        for g in groups.values {
            guard let l = c.layer(g[0].layer), let ref = PropIndex.find(g[0].prop, in: l), let p = ref.get(l) else { continue }
            let ids = Set(g.map(\.key)), chosen = p.keyframes.filter { ids.contains($0.id) }.map { k -> Keyframe in var k = k; k.time += l.startTime; return k }
            var shapes: [BezierPath] = []
            if let path = ref.path?.get(l) { shapes = chosen.map { path.path(at: l.localTime($0.time)) } }
            out.append(.init(prop: ref.id, style: ref.style, frames: chosen, shapes: shapes))
        }
        guard !out.isEmpty else { return }
        Clipboard.keys = out
        say(keys.count == 1 ? "Keyframe copied" : "\(keys.count) keyframes copied")
    }

    /// Pastes at the playhead. Goes to the same property when the layer has it, otherwise to the one shown in the graph.
    func pasteKeys() {
        guard let l = primary, let first = Clipboard.keys.flatMap({ $0.frames.map(\.time) }).min() else { return }
        let t = time, single = Clipboard.keys.count == 1, graph = graphProp
        var made: Set<KeyRef> = []
        editLayer(l.id, "Paste Keyframes") { l in
            for item in Clipboard.keys {
                guard let ref = PropIndex.find(item.prop, in: l) ?? (single ? graph.flatMap { PropIndex.find($0, in: l) } : nil) else { continue }
                if let shape = ref.path {
                    guard var p = shape.get(l), !item.shapes.isEmpty else { continue }
                    for (k, s) in zip(item.frames, item.shapes) {
                        let at = l.localTime(t + k.time - first)
                        if !p.isAnimated { p.startAnimating(at: at) }
                        p.set(s, at: at)
                    }
                    shape.set(&l, p)
                    continue
                }
                guard var p = ref.get(l) else { continue }
                let n = p.dimensions
                let new = item.frames.map { k -> Keyframe in
                    var c = k
                    c.id = UUID(); c.time = l.localTime(t + k.time - first)
                    // Between properties with a different number of values the first one fills in.
                    if c.value.count != n { c.value = (0..<n).map { k.value.indices.contains($0) ? k.value[$0] : k.value[0] }; c.tangentIn = nil; c.tangentOut = nil }
                    return c
                }
                p.replaceKeyframes(p.keyframes.filter { old in !new.contains { abs($0.time - old.time) < 1e-3 } } + new)
                ref.set(&l, p)
                new.forEach { made.insert(KeyRef(layer: l.id, prop: ref.id, key: $0.id)) }
            }
        }
        if !made.isEmpty { keys = made; graphProp = made.first?.prop } else { say("This layer has no matching property.") }
    }

    // MARK: Graphs

    var graphRef: PropRef? { primary.flatMap { l in graphProp.flatMap { PropIndex.find($0, in: l) } } }

    /// Keyframes a graph command works on: the selected ones, or the two around the playhead.
    func graphKeys(_ ref: PropRef, _ l: Layer) -> Set<UUID> {
        let chosen = selectedKeys(ref.id, l.id)
        if chosen.count > 1 { return chosen }
        guard let p = ref.get(l), p.keyframes.count > 1 else { return chosen }
        let at = chosen.first.flatMap { id in p.keyframes.first { $0.id == id }?.time } ?? l.localTime(time)
        let i = min(max(p.keyframeIndex(atOrBefore: at) ?? 0, 0), p.keyframes.count - 2)
        return [p.keyframes[i].id, p.keyframes[i + 1].id]
    }

    func apply(curve: GraphCurve, name: String) {
        guard let l = primary else { return }
        if keys.count > 1 { editKeys("Apply \(name)") { curve.apply(to: &$0, ids: $1) }; return }
        guard let ref = graphRef, let p = ref.get(l), p.keyframes.count > 1 else { say("Select at least two keyframes first."); return }
        let ids = graphKeys(ref, l)
        editProperty(ref, "Apply \(name)") { curve.apply(to: &$0, ids: ids) }
    }

    func copyCurve() {
        guard let l = primary, let ref = graphRef, let p = ref.get(l), let c = GraphCurve(property: p, ids: graphKeys(ref, l)) else { say("Select at least two keyframes first."); return }
        Clipboard.curve = c
        say("Curve copied")
    }
    func pasteCurve() { if let c = Clipboard.curve { apply(curve: c, name: "Curve") } }

    func saveCurve(_ name: String) {
        guard let l = primary, let ref = graphRef, let p = ref.get(l), let c = GraphCurve(property: p, ids: graphKeys(ref, l)) else { say("Select at least two keyframes first."); return }
        var preset = Preset(name: name, kind: .curve)
        preset.curve = c
        app.save(preset)
        say("Curve saved")
    }

    // MARK: Expressions

    func setExpression(_ ref: PropRef, _ code: String?) {
        editProperty(ref, "Expression") { p in
            p.expression = code
            p.isExpressionEnabled = !(code ?? "").isEmpty
        }
    }
}
