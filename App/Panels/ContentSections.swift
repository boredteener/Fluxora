import SwiftUI
import UIKit
import FluxoraCore
import FluxoraRender

/// Controls for what a layer contains.
struct ContentSections: View {
    let editor: EditorModel
    let layer: Layer
    @Binding var source: MediaSource?

    var body: some View {
        switch layer.content {
        case .video(let id), .image(let id): footage(id)
        case .audio: EmptyView()
        case .text: TextSections(editor: editor, layer: layer)
        case .shape: ShapeSections(editor: editor, layer: layer)
        case .solid: solid
        case .composition(let id): Row("Contents") { Button("Open \(editor.project.composition(id)?.name ?? "")") { editor.openComp(id) }.buttonStyle(.panel).accessibilityIdentifier("openComposition") }.padding(.vertical, 4)
        case .camera: camera
        case .light: light
        case .particles: ParticleSections(editor: editor, layer: layer)
        case .text3D: Text3DSections(editor: editor, layer: layer)
        case .adjustment: Text("Effects on this layer change everything below it.").font(.small).foregroundStyle(Color.dim).padding(12).frame(maxWidth: .infinity, alignment: .leading)
        case .null: Text("Invisible. Make it the parent of other layers to move them together.").font(.small).foregroundStyle(Color.dim).padding(12).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Footage

    @ViewBuilder private func footage(_ id: UUID) -> some View {
        if let a = editor.project.asset(id) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(a.name).font(.ui).foregroundStyle(Color.ink).lineLimit(1)
                    Text(facts(a)).font(.smallNumber).foregroundStyle(Color.dim).lineLimit(1)
                }
                Spacer(minLength: 4)
                Menu("Replace") {
                    Button("From Photos", systemImage: "photo.on.rectangle") { source = .replacePhotos(id) }
                    Button("From Files", systemImage: "folder") { source = .replaceFiles(id) }
                }.buttonStyle(.panel)
            }.padding(.horizontal, 12).padding(.vertical, 8)
            Divide()
        }
    }

    private func facts(_ a: Asset) -> String {
        var parts = ["\(a.width)×\(a.height)"]
        if a.kind == .video { parts += [Say.rate(a.fps), Say.length(a.duration)] }
        if a.isHDR { parts.append("HDR") }
        if a.proxyFileName != nil { parts.append("preview copy") }
        return parts.joined(separator: "  ")
    }

    private var solid: some View {
        Section2("Solid", id: "solid") {
            ParamRow(editor: editor, ref: PropRef("solid.color", "Color", .color, \.solid.color), layer: layer)
            Row("Size") {
                Scrub(name: "Width", value: layer.solid.width, range: 1...8192, prefix: "W", isWhole: true) { v, g in editor.editLayer(layer.id, "Solid Size", gesture: g) { $0.solid.width = v } }
                Scrub(name: "Height", value: layer.solid.height, range: 1...8192, prefix: "H", isWhole: true) { v, g in editor.editLayer(layer.id, "Solid Size", gesture: g) { $0.solid.height = v } }
            }
        }
    }

    // MARK: Camera and light

    private var camera: some View {
        Section2("Camera", id: "camera") {
            ParamList(editor: editor, refs: PropIndex.camera(layer).filter { $0.id == "camera.zoom" }, layer: layer)
            Row("Lens", help: "Sets the zoom like a lens on a full frame camera.") {
                ChoiceMenu(options: [(0.0, "Custom")] + [15.0, 20, 24, 28, 35, 50, 80, 135, 200].map { ($0, "\(Int($0)) mm") }, value: lens, name: "Lens") { mm in if mm > 0 { let t = editor.time, w = editor.comp.size.x; editor.editLayer(layer.id, "Lens") { $0.cameraContent.zoom.set([w * mm / 36], at: $0.localTime(t)) } } }
            }
            Row("Looks at a point", help: "The camera always turns toward its point of interest. Without one it looks where its rotation points.") { Check(isOn: layer.cameraContent.usesPointOfInterest, name: "Looks at a point") { v in editor.editLayer(layer.id, "Point of Interest") { $0.cameraContent.usesPointOfInterest = v } } }
            ParamList(editor: editor, refs: PropIndex.camera(layer).filter { $0.id == "camera.target" }, layer: layer)
            Row("Depth of field") { Check(isOn: layer.cameraContent.depthOfField, name: "Depth of field") { v in editor.editLayer(layer.id, "Depth of Field") { $0.cameraContent.depthOfField = v } } }
            if layer.cameraContent.depthOfField {
                ParamList(editor: editor, refs: PropIndex.camera(layer).filter { ["camera.focus", "camera.aperture", "camera.blur"].contains($0.id) }, layer: layer)
                let targets = editor.comp.layers.filter { $0.is3D && $0.content.hasPicture }
                if !targets.isEmpty { Row("Focus on layer") { Menu { ForEach(targets) { t in Button(t.name) { focus(on: t) } } } label: { MenuLabel("Choose") } } }
            }
        }
    }

    private var lens: Double {
        let mm = (editor.value(PropRef("camera.zoom", "", .angle, \.cameraContent.zoom), layer).first ?? 0) * 36 / editor.comp.size.x
        return [15.0, 20, 24, 28, 35, 50, 80, 135, 200].first { abs($0 - mm) < 0.3 } ?? 0
    }

    private func focus(on target: Layer) {
        let e = editor.evaluator, t = editor.time, at = e.worldMatrix(target, at: t) * SIMD4(e.value(target.transform.anchor, target, at: t)[0], e.value(target.transform.anchor, target, at: t)[1], 0, 1)
        // Distance along the viewing direction, which is what decides sharpness.
        let depth = (e.camera(at: t).view * at).z
        guard depth > 1 else { editor.say("\(target.name) is behind the camera."); return }
        editor.editLayer(layer.id, "Focus on \(target.name)") { $0.cameraContent.focusDistance.set([depth], at: $0.localTime(t)) }
    }

    private var light: some View {
        Section2("Light", id: "light") {
            Row("Kind") { ChoiceMenu(options: LightContent.Kind.allCases.map { ($0, $0.title) }, value: layer.lightContent.kind, name: "Light kind") { v in editor.editLayer(layer.id, "Light Kind") { $0.lightContent.kind = v } } }
            ParamList(editor: editor, refs: PropIndex.light(layer), layer: layer)
        }
    }
}

// MARK: - Paint

/// Fill or stroke color: none, one color, or a gradient with any number of stops.
struct PaintEditor: View {
    let editor: EditorModel
    let layer: Layer
    let paint: Paint
    let refs: [PropRef]
    /// Changes the paint inside the layer.
    let set: (String, String?, (inout Paint) -> Void) -> Void

    var body: some View {
        Row("Paint") { ChoiceMenu(options: PaintKind.allCases.map { ($0, $0.title) }, value: paint.kind, name: "Paint") { k in set("Paint", nil) { $0.kind = k } } }
        if paint.kind == .linearGradient || paint.kind == .radialGradient { GradientEditor(stops: paint.stops) { s, g in set("Gradient", g) { $0.stops = s } } }
        ParamList(editor: editor, refs: refs, layer: layer)
    }
}

/// Gradient bar. Tap to add a stop, drag to move one, drag it off the bar to remove it.
struct GradientEditor: View {
    let stops: [GradientStop]
    let set: ([GradientStop], String?) -> Void
    @State private var picked = 0
    @State private var drag: (gesture: String, index: Int, start: [GradientStop])?

    private var sorted: [GradientStop] { stops.sorted { $0.position < $1.position } }

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { g in
                let w = g.size.width
                ZStack(alignment: .topLeading) {
                    LinearGradient(stops: sorted.map { Gradient.Stop(color: Color($0.color), location: $0.position) }, startPoint: .leading, endPoint: .trailing).frame(height: 20).border(Color.line)
                    ForEach(stops.indices, id: \.self) { i in
                        Rectangle().fill(Color(stops[i].color)).frame(width: 11, height: 15).border(i == picked ? Color.signal : Color.ink, width: i == picked ? 2 : 1).offset(x: stops[i].position * w - 5.5, y: 17)
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                    if drag == nil {
                        let x = v.startLocation.x
                        if let i = stops.indices.min(by: { abs(stops[$0].position * w - x) < abs(stops[$1].position * w - x) }), abs(stops[i].position * w - x) < 22 { picked = i; drag = ("gradient-\(UUID().uuidString)", i, stops) }
                        else if stops.count < 10 {
                            let at = min(max(Double(x / w), 0), 1)
                            var new = stops
                            new.append(GradientStop(at, color(at)))
                            picked = new.count - 1
                            drag = ("gradient-\(UUID().uuidString)", picked, new)
                            set(new, drag?.gesture)
                        }
                    }
                    guard let d = drag, hypot(v.translation.width, v.translation.height) > 3 else { return }
                    var new = d.start
                    new[d.index].position = min(max(d.start[d.index].position + Double(v.translation.width / w), 0), 1)
                    if v.translation.height > 46, new.count > 2 { new.remove(at: d.index) }
                    set(new, d.gesture)
                }.onEnded { _ in drag = nil; picked = min(picked, stops.count - 1) })
            }.frame(height: 36).padding(.horizontal, 18)
            if stops.indices.contains(picked) {
                Row("Stop") {
                    Scrub(name: "Stop Position", value: stops[picked].position * 100, range: 0...100, isBar: true, unit: "%") { v, g in var s = stops; s[picked].position = v / 100; set(s, g) }
                    ColorField(name: "Stop color", value: stops[picked].color) { c, g in var s = stops; if s.indices.contains(picked) { s[picked].color = c }; set(s, g) }
                }
            }
        }.padding(.vertical, 4)
    }

    private func color(_ x: Double) -> [Double] {
        let s = sorted
        guard let b = s.first(where: { $0.position >= x }) else { return s.last?.color ?? [1, 1, 1, 1] }
        guard let a = s.last(where: { $0.position < x }) else { return b.color }
        let k = (x - a.position) / max(b.position - a.position, 1e-6)
        return zip(a.color, b.color).map { $0 + ($1 - $0) * k }
    }
}

// MARK: - Shapes

struct ShapeSections: View {
    let editor: EditorModel
    let layer: Layer

    private func change(_ id: UUID, _ name: String, _ gesture: String? = nil, _ body: (inout ShapeItem) -> Void) {
        editor.editLayer(layer.id, name, gesture: gesture) { l in if let i = l.shapes.items.firstIndex(where: { $0.id == id }) { body(&l.shapes.items[i]) } }
    }

    var body: some View {
        ForEach(Array(layer.shapes.items.enumerated()), id: \.element.id) { i, s in item(s, i) }
        HStack {
            Menu("Add Shape to Layer") {
                ForEach(["Rectangle", "Ellipse", "Polygon", "Star", "Path"], id: \.self) { n in Button(n) { addItem(n) } }
            }.buttonStyle(.panel).accessibilityIdentifier("addShapeItem")
            Spacer()
        }.padding(12)
        Divide()
    }

    private func addItem(_ kind: String) {
        let s = min(editor.comp.size.x, editor.comp.size.y) * 0.3, g: ShapeGeometry
        switch kind {
        case "Ellipse": g = .ellipse(size: Property([s, s]))
        case "Polygon": g = .polygon(sides: Property(6), radius: Property(s / 2), roundness: Property(0))
        case "Star": g = .star(points: Property(5), outer: Property(s / 2), inner: Property(s / 4), roundness: Property(0))
        case "Path": g = .path(AnimatedPath(BezierPath(vertices: [], isClosed: false)))
        default: g = .rectangle(size: Property([s, s]), radius: Property(0))
        }
        let item = ShapeItem(name: kind, geometry: g, fill: Paint(color: [0.35, 0.65, 1, 1]))
        editor.editLayer(layer.id, "Add \(kind)") { $0.shapes.items.insert(item, at: 0) }
        if kind == "Path" { editor.pathTarget = .shape(item.id); editor.tool = .pen }
    }

    private static let geometryKeys: Set<String> = ["size", "radius", "sides", "points", "outer", "inner", "roundness", "path", "position", "scale", "rotation", "opacity"]
    private static let changeKeys: Set<String> = ["round", "offset", "pucker", "zigzag", "twist", "wiggle"]

    private func refs(_ s: ShapeItem, _ keep: (String) -> Bool) -> [PropRef] {
        let n = "shape.\(s.id).".count
        return PropIndex.shape(s).filter { keep(String($0.id.dropFirst(n))) }
    }

    @ViewBuilder private func item(_ s: ShapeItem, _ i: Int) -> some View {
        HStack(spacing: 0) {
            Button { Ask.text(title: "Shape Name", value: s.name) { n in change(s.id, "Rename Shape") { $0.name = n } } } label: { Text(s.name).font(.uiBold).foregroundStyle(Color.ink).lineLimit(1).frame(maxWidth: .infinity, minHeight: 34, alignment: .leading).contentShape(Rectangle()) }.buttonStyle(.plain)
            IconButton(s.isVisible ? "eye" : "eye.slash", s.isVisible ? "Hide shape" : "Show shape", size: 12, width: 32) { change(s.id, "Shape Visibility") { $0.isVisible.toggle() } }
            IconButton("chevron.up", "Move shape forward", size: 11, width: 30) { move(i, -1) }.disabled(i == 0)
            IconButton("chevron.down", "Move shape back", size: 11, width: 30) { move(i, 1) }.disabled(i == layer.shapes.items.count - 1)
            Menu {
                Button("Duplicate", systemImage: "plus.square.on.square") { editor.editLayer(layer.id, "Duplicate Shape") { l in var c = s; c.id = UUID(); l.shapes.items.insert(c, at: i) } }
                Button("Convert to Path", systemImage: "point.topleft.down.to.point.bottomright.curvepath") { convert(s) }.disabled(isPath(s))
                Toggle("Even-odd Fill", isOn: Binding(get: { s.usesEvenOddFill }, set: { v in change(s.id, "Fill Rule") { $0.usesEvenOddFill = v } }))
                Button("Delete", systemImage: "trash", role: .destructive) { editor.editLayer(layer.id, "Delete Shape") { $0.shapes.items.removeAll { $0.id == s.id } } }.disabled(layer.shapes.items.count < 2)
            } label: { Image(systemName: "ellipsis").font(.system(size: 13, weight: .medium)).foregroundStyle(Color.dim).frame(width: 32, height: 32).contentShape(Rectangle()) }.accessibilityLabel("Shape commands")
        }.padding(.leading, 12).padding(.trailing, 6).background(Color.track)
        Section2("Shape", id: "shape.geometry") { ParamList(editor: editor, refs: refs(s) { Self.geometryKeys.contains($0) }, layer: layer) }
        Section2("Fill", id: "shape.fill") {
            PaintEditor(editor: editor, layer: layer, paint: s.fill, refs: refs(s) { $0.hasPrefix("fill.") }) { n, g, body in change(s.id, n, g) { body(&$0.fill) } }
        }
        Section2("Stroke", id: "shape.stroke", open: false) {
            PaintEditor(editor: editor, layer: layer, paint: s.stroke.paint, refs: refs(s) { $0.hasPrefix("stroke.") || $0 == "dash" || $0 == "dashOffset" }) { n, g, body in change(s.id, n, g) { body(&$0.stroke.paint) } }
            Row("Ends") { ChoiceMenu(options: Stroke.Cap.allCases.map { ($0, $0.title) }, value: s.stroke.cap, name: "Line ends") { v in change(s.id, "Line Ends") { $0.stroke.cap = v } }; ChoiceMenu(options: Stroke.Join.allCases.map { ($0, $0.title) }, value: s.stroke.join, name: "Corners") { v in change(s.id, "Line Corners") { $0.stroke.join = v } } }
            Row("Behind fill") { Check(isOn: s.stroke.isBehindFill, name: "Behind fill") { v in change(s.id, "Stroke Order") { $0.stroke.isBehindFill = v } } }
        }
        Section2("Trim Path", id: "shape.trim", open: false, extra: { Check(isOn: s.trim.isEnabled, name: "Trim path") { v in change(s.id, "Trim Path") { $0.trim.isEnabled = v } } }) {
            if s.trim.isEnabled { ParamList(editor: editor, refs: refs(s) { $0.hasPrefix("trim.") }, layer: layer) } else { note("Draws only part of the outline. Animate Trim End to draw a line on.") }
        }
        Section2("Repeater", id: "shape.repeat", open: false, extra: { Check(isOn: s.repeater.isEnabled, name: "Repeater") { v in change(s.id, "Repeater") { $0.repeater.isEnabled = v } } }) {
            if s.repeater.isEnabled { ParamList(editor: editor, refs: refs(s) { $0.hasPrefix("repeat.") }, layer: layer) } else { note("Makes copies, each moved, turned and scaled a little more than the last.") }
        }
        Section2("Path Changes", id: "shape.changes", open: false) { ParamList(editor: editor, refs: refs(s) { Self.changeKeys.contains($0) }, layer: layer) }
    }

    private func note(_ s: String) -> some View { Text(s).font(.small).foregroundStyle(Color.dim).padding(.horizontal, 12).frame(maxWidth: .infinity, alignment: .leading) }
    private func isPath(_ s: ShapeItem) -> Bool { if case .path = s.geometry { return true }; return false }
    private func move(_ i: Int, _ d: Int) { editor.editLayer(layer.id, "Reorder Shapes") { l in if l.shapes.items.indices.contains(i + d) { l.shapes.items.swapAt(i, i + d) } } }

    /// Replaces a parametric shape with points that can be dragged one by one. Shape coordinates start at the centre of the layer.
    private func convert(_ s: ShapeItem) {
        let e = editor.evaluator
        func v(_ p: Property) -> [Double] { e.value(p, layer, at: editor.time) }
        let path: BezierPath
        switch s.geometry {
        case .rectangle(let size, let radius): let z = v(size); path = .rectangle(x: -z[0] / 2, y: -z[1] / 2, width: z[0], height: z[1], radius: v(radius)[0])
        case .ellipse(let size): let z = v(size); path = .ellipse(center: .zero, radius: Vec2(z[0] / 2, z[1] / 2))
        case .polygon(let n, let r, let o): path = .polygon(center: .zero, sides: Int(v(n)[0].rounded()), radius: v(r)[0], roundness: v(o)[0] / 100)
        case .star(let n, let a, let b, let o): path = .star(center: .zero, points: Int(v(n)[0].rounded()), outer: v(a)[0], inner: v(b)[0], outerRoundness: v(o)[0] / 100, innerRoundness: v(o)[0] / 100)
        case .path: return
        }
        change(s.id, "Convert to Path") { $0.geometry = .path(AnimatedPath(path)) }
        editor.pathTarget = .shape(s.id)
    }
}

// MARK: - Particles

private struct ParticleSections: View {
    let editor: EditorModel
    let layer: Layer
    private func change(_ name: String, _ gesture: String? = nil, _ body: (inout ParticleContent) -> Void) { editor.editLayer(layer.id, name, gesture: gesture) { body(&$0.particles) } }

    var body: some View {
        let c = layer.particles
        Section2("Particles", id: "particles") {
            Row("Start from") { Menu { ForEach(ParticleContent.presets, id: \.name) { p in Button(p.name) { let size = editor.comp.size; change(p.name) { $0 = p.content.fitted(to: size) } } } } label: { MenuLabel("Choose a preset") } }
            Row("Look") { ChoiceMenu(options: ParticleContent.Sprite.allCases.map { ($0, $0.title) }, value: c.sprite, name: "Particle look") { v in change("Particle Look") { $0.sprite = v } } }
            Row("Emitter") { ChoiceMenu(options: ParticleContent.Emitter.allCases.map { ($0, $0.title) }, value: c.emitter, name: "Emitter") { v in change("Emitter") { $0.emitter = v } } }
            Row("Adds light", help: "Overlapping particles get brighter, as sparks and glows do.") { Check(isOn: c.isAdditive, name: "Adds light") { v in change("Additive Particles") { $0.isAdditive = v } } }
            Row("Random seed") {
                Scrub(name: "Random Seed", value: Double(c.seed), range: 0...9999, isWhole: true) { v, g in change("Random Seed", g) { $0.seed = Int(v) } }.frame(width: 90)
                IconButton("dice", "New random seed", size: 14, width: 32) { change("Random Seed") { $0.seed = Int.random(in: 1...9999) } }
            }
        }
        ForEach(PropIndex.particles()) { g in Section2(g.title, id: g.id) { ParamList(editor: editor, refs: g.refs, layer: layer) } }
    }
}

// MARK: - 3D text

private struct Text3DSections: View {
    let editor: EditorModel
    let layer: Layer
    @State private var showsFonts = false
    private func change(_ name: String, _ gesture: String? = nil, _ body: (inout Text3DContent) -> Void) { editor.editLayer(layer.id, name, gesture: gesture) { body(&$0.text3D) } }

    var body: some View {
        let c = layer.text3D
        Section2("3D Text", id: "text3D") {
            Row("Text") { Button(c.string.isEmpty ? "Edit" : c.string) { editor.text = TextEntry(title: "3D Text", value: c.string) { s in change("Edit Text") { $0.string = s } } }.buttonStyle(.panel) }
            Row("Font") { Button(FontList.title(c.fontName)) { showsFonts = true }.buttonStyle(.panel).sheet(isPresented: $showsFonts) { FontPicker(editor: editor, current: c.fontName, sample: c.string) { n, a in change("Font") { $0.fontName = n; $0.fontAssetID = a } } } }
            Row("Front") { ChoiceMenu(options: MaterialStyle.allCases.map { ($0, $0.title) }, value: c.frontMaterial, name: "Front material") { v in change("Front Material") { $0.frontMaterial = v } } }
            Row("Sides") { ChoiceMenu(options: MaterialStyle.allCases.map { ($0, $0.title) }, value: c.sideMaterial, name: "Side material") { v in change("Side Material") { $0.sideMaterial = v } } }
            let pictures = editor.project.assets.filter { $0.kind == .image }
            if !pictures.isEmpty { Row("Reflects", help: "A picture that shiny letters reflect. Panoramas work best.") { ChoiceMenu(options: [(UUID?.none, "Studio lights")] + pictures.map { (Optional($0.id), $0.name) }, value: c.environmentAssetID, name: "Reflected picture") { v in change("Reflected Picture") { $0.environmentAssetID = v } } } }
            Row("Bevel smoothness") { Scrub(name: "Bevel Smoothness", value: Double(c.bevelSegments), range: 1...8, isBar: true, isWhole: true) { v, g in change("Bevel Smoothness", g) { $0.bevelSegments = Int(v) } }.frame(width: 140) }
            ParamList(editor: editor, refs: PropIndex.text3D(), layer: layer)
        }
    }
}
