import SwiftUI
import FluxoraCore
import FluxoraRender

/// Copied pieces. Kept for the whole app, so things can be pasted into another project.
@MainActor enum Clipboard {
    struct Keys { var prop: String; var style: PropStyle; var frames: [Keyframe]; var shapes: [BezierPath] }
    static var layers: [Layer] = []
    static var layerAssets: [Asset] = []
    static var layerProject: UUID?
    static var effects: [EffectInstance] = []
    static var keys: [Keys] = []
    static var curve: GraphCurve?
    static var transform: FluxoraCore.Transform?
}

extension EditorModel {
    // MARK: Adding

    private var center: [Double] { [comp.size.x / 2, comp.size.y / 2, 0] }

    /// Puts a layer above the selected one and selects it.
    @discardableResult
    func add(_ layer: Layer, name: String? = nil) -> UUID {
        let above = primaryID
        editComp(name ?? "Add \(layer.content.typeTitle)") { c in
            c.insert(layer, above: above)
        }
        select(layer.id)
        tab = .layer
        return layer.id
    }

    private func still(_ name: String, _ content: LayerContent, size: Vec2, whole: Bool = false) -> Layer {
        let c = comp, start = whole || time > c.duration - 0.2 ? 0 : time, length = whole ? c.duration : min(5, c.duration - start)
        return Layer(name: name, content: content, startTime: start, duration: max(length, c.frameDuration), transform: Transform(anchor: [size.x / 2, size.y / 2, 0], position: center))
    }

    func addText(_ string: String = "Text") {
        var t = TextContent(string: string, size: (min(comp.size.x, comp.size.y) * 0.12).rounded())
        t.fill = Paint(color: [1, 1, 1, 1])
        add(still("Text", .text(t), size: comp.size))
    }
    func addText3D(_ string: String = "Fluxora") {
        var t = Text3DContent(string: string)
        t.size = Property((min(comp.size.x, comp.size.y) * 0.2).rounded()); t.depth = Property((min(comp.size.x, comp.size.y) * 0.06).rounded())
        var l = still("3D Text", .text3D(t), size: comp.size)
        l.is3D = true
        l.transform.rotationY = Property(-20)
        add(l)
    }
    func addShape(_ geometry: ShapeGeometry? = nil, name: String = "Shape") {
        let s = min(comp.size.x, comp.size.y) * 0.4
        let item = ShapeItem(name: geometry?.title ?? "Rectangle", geometry: geometry ?? .rectangle(size: Property([s, s]), radius: Property(0)), fill: Paint(color: [1, 0.42, 0.24, 1]))
        add(still(name, .shape(ShapeContent(items: [item])), size: comp.size))
    }
    func addSolid(_ color: [Double] = [1, 1, 1, 1], name: String = "Solid") {
        add(still(name, .solid(SolidContent(width: comp.size.x, height: comp.size.y, color: color)), size: comp.size, whole: true))
    }
    func addAdjustment() { add(still("Adjustment", .adjustment, size: comp.size, whole: true)) }
    func addNull() { var l = still("Null", .null, size: Vec2(100, 100), whole: true); l.colorLabel = 7; add(l) }
    func addParticles(_ preset: (name: String, content: ParticleContent)) {
        add(still(preset.name, .particles(preset.content.fitted(to: comp.size)), size: comp.size, whole: true))
    }
    func addCamera() {
        let content = CameraContent(width: comp.size.x, height: comp.size.y)
        var l = Layer(name: "Camera", content: .camera(content), startTime: 0, duration: comp.duration, transform: Transform(position: [comp.size.x / 2, comp.size.y / 2, -content.zoom.base[0]]))
        l.colorLabel = 5
        add(l)
        if !comp.layers.contains(where: { $0.is3D && $0.content.isVisual }) { say("The camera moves 3D layers. Turn on 3D for the layers it should see.") }
    }
    func addLight(_ kind: LightContent.Kind) {
        var l = Layer(name: "\(kind.title) Light", content: .light(LightContent(kind: kind, pointOfInterest: center)), startTime: 0, duration: comp.duration, transform: Transform(position: [comp.size.x * 0.7, comp.size.y * 0.25, -comp.size.x * 0.7]))
        l.colorLabel = 3
        add(l)
        if !comp.layers.contains(where: { $0.is3D && $0.content.isVisual }) { say("Lights shine on 3D layers. Turn on 3D for the layers it should light.") }
    }
    func addComposition(_ id: UUID) {
        guard let nested = project.composition(id) else { return }
        guard !project.wouldCreateCycle(nesting: id, in: compID) else { say("A composition cannot contain itself."); return }
        add(Layer(name: nested.name, content: .composition(id), startTime: time, duration: nested.duration, transform: Transform(anchor: [nested.size.x / 2, nested.size.y / 2, 0], position: center)))
    }

    /// Places an imported file on the timeline.
    func addAsset(_ a: Asset, at start: Double? = nil) -> Layer? {
        let c = comp, at = start ?? (c.layers.isEmpty ? 0 : time), size = Vec2(Double(max(a.width, 1)), Double(max(a.height, 1)))
        var t = Transform(anchor: [size.x / 2, size.y / 2, 0], position: center)
        let k = min(c.size.x / size.x, c.size.y / size.y) * 100
        t.scale = Property([k, k, 100])
        switch a.kind {
        case .video: return Layer(name: a.name, content: .video(a.id), startTime: at, duration: max(a.duration, c.frameDuration), transform: t)
        case .image: return Layer(name: a.name, content: .image(a.id), startTime: at, duration: min(5, max(c.duration - at, 1)), transform: t)
        case .audio: var l = Layer(name: a.name, content: .audio(a.id), startTime: at, duration: max(a.duration, c.frameDuration)); l.colorLabel = 5; return l
        default: return nil
        }
    }

    // MARK: Editing layers

    func deleteSelected() {
        guard !selection.isEmpty else { return }
        let ids = Set(selected.filter { !$0.isLocked }.map(\.id))
        guard !ids.isEmpty else { say("This layer is locked."); return }
        editComp("Delete Layer") { $0.removeLayers(ids) }
    }

    func duplicateSelected() {
        let ids = selection
        var made: [UUID] = []
        editComp("Duplicate Layer") { made = $0.duplicateLayers(ids) }
        if !made.isEmpty { selection = Set(made) }
    }

    func splitAtPlayhead() {
        let t = time, c = comp
        let ids = selection.isEmpty ? Set(c.layers.filter { $0.isActive(at: t) && !$0.isLocked && $0.content.isVisual }.map(\.id)) : selection
        var made: [UUID] = []
        editComp("Split Layer") { made = $0.splitLayers(ids, at: t) }
        if made.isEmpty { say("Move the playhead inside a layer to split it.") } else if !selection.isEmpty { selection = Set(made) }
    }

    func trimToPlayhead(start: Bool) {
        let t = time, ids = selection
        editComp(start ? "Trim Start" : "Trim End") { c in for id in ids { if start { c.trimIn(id, to: t) } else { c.trimOut(id, to: t) } } }
    }

    /// Moves layers so they begin at the playhead.
    func moveToPlayhead() {
        guard let first = selected.map(\.inPoint).min() else { return }
        let d = time - first, ids = selection
        editComp("Move Layer") { $0.moveLayers(ids, by: d) }
    }

    func copyLayers() {
        guard !selection.isEmpty else { return }
        Clipboard.layers = selected
        let used = Set(selected.compactMap(\.content.assetID) + selected.flatMap { $0.effects.flatMap(\.assetRefs.values) })
        Clipboard.layerAssets = project.assets.filter { used.contains($0.id) }
        Clipboard.layerProject = project.id
        say(selection.count == 1 ? "Layer copied" : "\(selection.count) layers copied")
    }

    func pasteLayers() {
        guard !Clipboard.layers.isEmpty else { return }
        var assets: [Asset] = []
        if Clipboard.layerProject != project.id, let from = Clipboard.layerProject {
            // Files belong to one project each, so pasting elsewhere brings copies along.
            guard !Clipboard.layers.contains(where: { if case .composition = $0.content { return true }; return false }) else { say("Nested compositions can only be pasted in their own project."); return }
            for a in Clipboard.layerAssets where project.asset(a.id) == nil {
                let target = mediaFolder.appendingPathComponent(a.fileName)
                try? FileManager.default.copyItem(at: app.store.media(from).appendingPathComponent(a.fileName), to: target)
                var copy = a; copy.proxyFileName = nil
                assets.append(copy)
            }
        }
        let first = Clipboard.layers.map(\.inPoint).min() ?? 0, d = time - first, new = Composition.relinked(Clipboard.layers), above = primaryID, id = compID
        edit("Paste Layer") { p in
            p.assets += assets
            p.update(id) { c in
                for l in new.reversed() {
                    var n = l
                    n.startTime += d; n.inPoint += d; n.outPoint += d; n.groupID = nil
                    if c.layer(n.parentID) == nil, !new.contains(where: { $0.id == n.parentID }) { n.parentID = nil }
                    if let m = n.matte, c.layer(m.layerID) == nil, !new.contains(where: { $0.id == m.layerID }) { n.matte = nil }
                    c.insert(n, above: above)
                }
            }
        }
        selection = Set(new.map(\.id))
    }

    func precomposeSelected() {
        guard !selection.isEmpty else { return }
        let ids = selection, id = compID, name = "Composition \(project.compositions.count + 1)"
        var made: UUID?
        edit("Precompose") { made = $0.precompose(ids, in: id, name: name) }
        if let made { select(made) }
    }

    func groupSelected() {
        let ids = selection, name = "Group \(comp.groups.count + 1)"
        editComp("Group Layers") { $0.group(ids, name: name) }
    }
    func ungroupSelected() {
        let groups = Set(selected.compactMap(\.groupID))
        editComp("Ungroup Layers") { c in groups.forEach { c.ungroup($0) } }
    }

    /// Lines clips up one after another in their current order.
    func sequenceSelected(overlap: Double) {
        let order = selected.sorted { $0.inPoint < $1.inPoint }.map(\.id)
        editComp("Arrange in Sequence") { $0.sequence(order, overlap: overlap) }
        extendToFit()
    }

    func fit(fill: Bool) {
        let ids = selection, id = compID, t = time
        edit(fill ? "Fill Frame" : "Fit to Frame") { p in for l in ids { p.fitLayer(l, in: id, fill: fill, at: t) } }
    }

    func setParent(_ parent: UUID?) {
        let ids = selection, id = compID, t = time
        edit("Parent") { p in for l in ids where l != parent { p.setParent(parent, for: l, in: id, at: t) } }
    }

    func setAnchor(_ fraction: Vec2) {
        guard let l = primary else { return }
        let r = LayerBounds.rect(of: l, in: evaluator, at: time, mediaFolder: mediaFolder), id = compID, t = time, lid = l.id
        edit("Move Anchor Point") { $0.setAnchor(Vec2(r.minX + r.width * fraction.x, r.minY + r.height * fraction.y), for: lid, in: id, at: t) }
    }

    /// Makes the composition long enough for its content.
    func extendToFit() {
        let end = comp.layers.map(\.outPoint).max() ?? 0
        if end > comp.duration + 1e-6 { editComp("Extend Composition") { $0.duration = $0.snapped(end) } }
    }

    /// The first clip that is trimmed or moved on its own still decides the length, so no empty time is left behind.

    // MARK: Markers and work area

    func addMarker(at t: Double, name: String = "") {
        editComp("Add Marker") { c in
            guard !c.markers.contains(where: { abs($0.time - t) < c.frameDuration / 2 && $0.kind == .note }) else { return }
            c.markers.append(Marker(time: t, name: name)); c.markers.sort { $0.time < $1.time }
        }
    }
    func setWorkArea(start: Double? = nil, end: Double? = nil) {
        editComp("Work Area") { c in
            var a = start ?? c.workArea?.lowerBound ?? 0, b = end ?? c.workArea?.upperBound ?? c.duration
            if let start, start >= b { b = c.duration; a = min(start, b - c.frameDuration) }
            if let end, end <= a { a = 0; b = max(end, c.frameDuration) }
            c.workArea = a <= 1e-6 && b >= c.duration - 1e-6 ? nil : a...b
        }
    }

    // MARK: Masks

    func addMask(_ shape: BezierPath?, name: String) {
        guard let l = primary else { return }
        let path = shape ?? BezierPath(vertices: [], isClosed: false)
        var m = Mask(name: "\(name) \(l.masks.count + 1)", path: path)
        if !l.masks.isEmpty { m.mode = .add }
        editLayer(l.id, "Add Mask") { $0.masks.append(m) }
        pathTarget = .mask(m.id)
        tool = shape == nil ? .pen : .select
    }
    func maskFrame() -> CGRect {
        guard let l = primary else { return .zero }
        let r = LayerBounds.rect(of: l, in: evaluator, at: time, mediaFolder: mediaFolder)
        return r.insetBy(dx: r.width * 0.2, dy: r.height * 0.2)
    }

    // MARK: Paths

    func pathRef(_ target: PathTarget) -> PropRef? {
        switch target {
        case .mask(let id): return PropIndex.maskPath(id)
        case .shape(let id): return PropIndex.shapePath(id)
        case .text: return PropIndex.textPath
        }
    }
    /// The outline being edited, at the current time.
    var editedPath: BezierPath? {
        guard let target = pathTarget, let l = primary, let p = pathRef(target)?.path?.get(l) else { return nil }
        return p.path(at: l.localTime(time))
    }
    func setPath(_ path: BezierPath, gesture: String?) {
        guard let target = pathTarget, let access = pathRef(target)?.path else { return }
        let t = time
        editLayer(primaryID, "Edit Path", gesture: gesture) { l in
            guard var p = access.get(l) else { return }
            p.set(path, at: l.localTime(t))
            access.set(&l, p)
        }
    }
    /// Adding or removing points has to happen in every keyframed shape, or they could not blend.
    func changeAllShapes(_ name: String, _ change: (inout BezierPath) -> Void) {
        guard let target = pathTarget, let access = pathRef(target)?.path else { return }
        editLayer(primaryID, name) { l in
            guard var p = access.get(l) else { return }
            p.editAllShapes(change)
            access.set(&l, p)
        }
    }

    // MARK: Effects

    func addEffect(_ spec: EffectSpec) {
        guard !selection.isEmpty else { say("Select a layer first."); return }
        guard selected.contains(where: \.takesEffects) else { say("This kind of layer has no picture for effects."); return }
        let c = comp, t = time
        editSelected("Add \(spec.name)") { l in
            guard l.takesEffects else { return }
            var e = spec.makeInstance()
            if spec.category == .transition { Self.animateTransition(&e, l, at: t, fps: c.fps) }
            l.effects.append(e)
        }
        noteUse(spec.id)
        tab = .effects
    }

    /// Gives a new transition its keyframes, at whichever end of the layer is closer to the playhead.
    static func animateTransition(_ e: inout EffectInstance, _ l: Layer, at time: Double, fps: Double) {
        guard e.params["completion"] != nil else { return }
        let length = min(0.5, l.duration / 2), leaving = abs(l.outPoint - time) < abs(time - l.inPoint)
        let a = l.localTime(leaving ? l.outPoint - length : l.inPoint), b = l.localTime(leaving ? l.outPoint : l.inPoint + length)
        let signed = EffectCatalog.signedTransitions.contains(e.typeID), start = signed ? -100.0 : 100.0
        let from = leaving ? 0 : start, to = leaving ? 100.0 : 0
        // Fastest at the cut and at rest in the clip, so a pair of them reads as one movement.
        let speed = (to - from) / length * 2.4
        var p = Property([0], keyframes: [
            Keyframe(time: a, value: [from], incoming: .bezier, outgoing: .bezier, easeIn: [.easy], easeOut: [leaving ? Ease(speed: 0, influence: 0.6) : Ease(speed: speed, influence: 0.25)]),
            Keyframe(time: b, value: [to], incoming: .bezier, outgoing: .bezier, easeIn: [leaving ? Ease(speed: speed, influence: 0.25) : Ease(speed: 0, influence: 0.6)], easeOut: [.easy]),
        ])
        p.before = .hold; p.after = .hold
        e.params["completion"] = p
    }

    /// Adds a matching transition across the cut nearest to the playhead: the clip before leaves as the clip after arrives,
    /// on one curve that keeps its speed through the cut.
    func addTransitionAcrossCut(_ spec: EffectSpec, length: Double) {
        let c = comp, e = c.frameDuration * 1.5
        let visual = c.layers.filter { $0.takesEffects && $0.content.isVisual }
        var best: (out: Layer, into: Layer, gap: Double)?
        for a in visual { for b in visual where a.id != b.id && abs(a.outPoint - b.inPoint) < e { let d = abs(a.outPoint - time); if d < (best?.gap ?? .infinity) { best = (a, b, d) } } }
        guard let pair = best else { say("Put two clips next to each other first."); return }
        let cut = pair.into.inPoint, half = length / 2
        editComp("Add \(spec.name)") { comp in
            for (id, leaving) in [(pair.out.id, true), (pair.into.id, false)] {
                guard let i = comp.index(of: id) else { continue }
                var fx = spec.makeInstance()
                Self.animateTransition(&fx, comp.layers[i], at: leaving ? comp.layers[i].outPoint : comp.layers[i].inPoint, fps: comp.fps)
                if var p = fx.params["completion"], p.keyframes.count == 2 {
                    let ids = Set(p.keyframes.map(\.id)), span = p.keyframes[1].time - p.keyframes[0].time
                    let pivot = comp.layers[i].localTime(cut)
                    if span > 0 { p.stretchKeyframes(ids, about: pivot, by: min(half, comp.layers[i].duration) / span) }
                    fx.params["completion"] = p
                }
                comp.layers[i].effects.append(fx)
            }
        }
        noteUse(spec.id)
        selection = [pair.out.id, pair.into.id]
        tab = .effects
    }

    private func noteUse(_ id: String) {
        var r = UserDefaults.standard.stringArray(forKey: Pref.recents) ?? []
        r.removeAll { $0 == id }; r.insert(id, at: 0)
        UserDefaults.standard.set(Array(r.prefix(24)), forKey: Pref.recents)
    }

    func editEffect(_ id: UUID, _ name: String, gesture: String? = nil, _ change: (inout EffectInstance) -> Void) {
        editLayer(primaryID, name, gesture: gesture) { l in if let i = l.effects.firstIndex(where: { $0.id == id }) { change(&l.effects[i]) } }
    }
    func removeEffect(_ id: UUID) {
        editLayer(primaryID, "Remove Effect") { l in
            guard let i = l.effects.firstIndex(where: { $0.id == id }) else { return }
            l.effects.remove(at: i)
            if let s = l.transformStage, i < s { l.transformStage = s - 1 }
        }
    }
    func duplicateEffect(_ id: UUID) {
        editLayer(primaryID, "Duplicate Effect") { l in
            guard let i = l.effects.firstIndex(where: { $0.id == id }) else { return }
            var c = l.effects[i]
            c.id = UUID()
            l.effects.insert(c, at: i + 1)
            if let s = l.transformStage, i < s { l.transformStage = s + 1 }
        }
    }
    func resetEffect(_ id: UUID) {
        editEffect(id, "Reset Effect") { e in if let s = EffectCatalog.spec(e.typeID) { e.params = s.makeInstance().params } }
    }
    /// Moves one effect up or down the stack. The transform counts as one of the steps.
    func moveEffect(_ id: UUID, by d: Int) {
        editLayer(primaryID, "Reorder Effects") { l in
            guard let i = l.effects.firstIndex(where: { $0.id == id }) else { return }
            var stage = l.transformStage ?? l.effects.count
            if d < 0, i == stage { stage += 1; l.transformStage = stage == l.effects.count ? nil : stage; return }
            if d > 0, i == stage - 1, i < l.effects.count { l.transformStage = stage - 1; return }
            let j = i + d
            guard l.effects.indices.contains(j) else { return }
            l.effects.swapAt(i, j)
        }
    }
    func copyEffects(_ ids: Set<UUID>? = nil) {
        guard let l = primary, !l.effects.isEmpty else { return }
        Clipboard.effects = l.effects.filter { ids?.contains($0.id) ?? true }
        say(Clipboard.effects.count == 1 ? "Effect copied" : "\(Clipboard.effects.count) effects copied")
    }
    func pasteEffects() {
        let new = Clipboard.effects, known = Set(comp.layers.map(\.id)), assets = Set(project.assets.map(\.id))
        guard !new.isEmpty else { return }
        editSelected("Paste Effects") { l in
            guard l.takesEffects else { return }
            l.effects += new.map { var e = $0; e.id = UUID(); e.layerRefs = e.layerRefs.filter { known.contains($0.value) }; e.assetRefs = e.assetRefs.filter { assets.contains($0.value) }; return e }
        }
    }

    // MARK: Presets

    func apply(_ preset: Preset, stretch: Bool) {
        if preset.kind == .curve, let c = preset.curve { apply(curve: c, name: preset.name); return }
        guard !selection.isEmpty else { say("Select a layer first."); return }
        // Files that travel inside the preset, such as LUTs, are added to the project.
        var assets: [Asset] = [], renamed: [UUID: UUID] = [:]
        for (key, data) in preset.files {
            guard let old = UUID(uuidString: key) else { continue }
            let name = preset.fileNames[key] ?? "LUT.cube", temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + (name as NSString).pathExtension)
            guard (try? data.write(to: temp)) != nil, let a = try? MediaImporter.importFile(temp, name: (name as NSString).deletingPathExtension, into: project.id, store: app.store) else { continue }
            try? FileManager.default.removeItem(at: temp)
            assets.append(a); renamed[old] = a.id
        }
        var p = preset
        for i in p.effects.indices { p.effects[i].assetRefs = p.effects[i].assetRefs.mapValues { renamed[$0] ?? $0 } }
        let ids = selection, comp = compID
        edit("Apply \(preset.name)") { project in
            project.assets += assets
            project.update(comp) { c in for i in c.layers.indices where ids.contains(c.layers[i].id) { p.apply(to: &c.layers[i], stretchToFit: stretch) } }
        }
        tab = preset.kind == .velocity ? .time : preset.kind == .text || preset.kind == .shape || preset.kind == .layer ? .layer : .effects
    }

    func savePreset(_ kind: PresetKind, name: String, effects: Set<UUID>? = nil) {
        guard let l = primary else { return }
        var p = Preset.capture(l, name: name, kind: kind, effectIDs: effects)
        for id in Set(p.effects.flatMap(\.assetRefs.values)) {
            guard let a = project.asset(id), a.kind == .lut, let data = try? Data(contentsOf: mediaFolder.appendingPathComponent(a.fileName)) else { continue }
            p.files[id.uuidString] = data
            p.fileNames[id.uuidString] = a.name + ".cube"
        }
        app.save(p)
        say("Preset saved")
    }
}
