import SwiftUI
import FluxoraCore
import FluxoraRender

/// The open panel.
struct PanelHost: View {
    let editor: EditorModel
    @Binding var source: MediaSource?
    var body: some View {
        Group {
            switch editor.tab {
            case .layer: LayerPanel(editor: editor, source: $source)
            case .effects: EffectsPanel(editor: editor)
            case .graph: GraphPanel(editor: editor)
            case .media: MediaPanel(editor: editor, source: $source)
            case .time: TimePanel(editor: editor)
            case .audio: AudioPanel(editor: editor)
            case nil: Color.clear
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.panel)
    }
}

/// Rows for a list of values.
struct ParamList: View {
    let editor: EditorModel
    let refs: [PropRef]
    let layer: Layer
    var body: some View { ForEach(refs) { ParamRow(editor: editor, ref: $0, layer: layer) } }
}

/// Everything a layer has apart from effects, speed and sound.
struct LayerPanel: View {
    let editor: EditorModel
    @Binding var source: MediaSource?

    var body: some View {
        if let l = editor.primary {
            ScrollView {
                LazyVStack(spacing: 0) {
                    LayerHead(editor: editor, layer: l)
                    Divide()
                    ContentSections(editor: editor, layer: l, source: $source)
                    if l.content.hasPlace { TransformSection(editor: editor, layer: l) }
                    if l.content.hasPicture {
                        CompositingSection(editor: editor, layer: l)
                        MaskSection(editor: editor, layer: l)
                        if l.is3D { MaterialSection(editor: editor, layer: l) }
                    }
                    if case .video = l.content { TrackSection(editor: editor, layer: l) }
                    PresetSaver(editor: editor, layer: l)
                }.padding(.bottom, 24)
            }.id(l.id).accessibilityIdentifier("layerPanel")
        } else { Hint(editor.comp.layers.isEmpty ? "Add a clip, text or shape to begin." : "Select a layer on the timeline or the preview to edit it.") }
    }
}

/// Name and switches. The switches change every selected layer.
private struct LayerHead: View {
    let editor: EditorModel
    let layer: Layer

    private func flip(_ name: String, _ path: WritableKeyPath<Layer, Bool>) { let v = !layer[keyPath: path]; editor.editSelected(name) { $0[keyPath: path] = v } }

    var body: some View {
        HStack(spacing: 0) {
            Menu {
                ForEach(Theme.labels.indices, id: \.self) { i in
                    Button { editor.editSelected("Layer Color") { $0.colorLabel = i } } label: { Label(["Blue", "Violet", "Rose", "Ochre", "Olive", "Green", "Teal", "Gray"][i], systemImage: i == layer.colorLabel ? "checkmark.square.fill" : "square.fill") }
                }
            } label: { RoundedRectangle(cornerRadius: 2).fill(Color(Theme.labels[layer.colorLabel % 8])).frame(width: 14, height: 14).frame(width: 34, height: 38).contentShape(Rectangle()) }.accessibilityLabel("Layer color")
            Button { Ask.text(title: "Layer Name", value: layer.name) { s in editor.editLayer(layer.id, "Rename Layer") { $0.name = s } } } label: {
                Text(editor.selection.count > 1 ? "\(editor.selection.count) layers" : layer.name).font(.uiBold).foregroundStyle(Color.ink).lineLimit(1).frame(maxWidth: .infinity, minHeight: 38, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityHint("Renames the layer").accessibilityIdentifier("layerName")
            if layer.content.hasPicture || layer.content.isNull {
                Button { flip("3D Layer", \.is3D) } label: { Text("3D").font(.system(size: 12, weight: .bold)).foregroundStyle(layer.is3D ? Color.signal : Color.ink).frame(width: 34, height: 38).contentShape(Rectangle()) }.buttonStyle(.plain).accessibilityLabel("3D layer").accessibilityValue(layer.is3D ? "On" : "Off").accessibilityIdentifier("toggle3D")
                IconButton("wind", "Motion blur", isOn: layer.motionBlur, size: 13, width: 34) { flip("Motion Blur", \.motionBlur) }.accessibilityIdentifier("toggleMotionBlur")
            }
            if !layer.content.isCameraOrLight { IconButton("s.circle", "Solo: show only this layer", isOn: layer.isSolo, size: 14, width: 34) { flip("Solo", \.isSolo) } }
            IconButton(layer.isVisible ? "eye" : "eye.slash", layer.isVisible ? "Hide layer" : "Show layer", size: 13, width: 34) { flip("Visibility", \.isVisible) }
            IconButton(layer.isLocked ? "lock.fill" : "lock.open", layer.isLocked ? "Unlock layer" : "Lock layer", isOn: layer.isLocked, size: 12, width: 34) { flip("Lock", \.isLocked) }
        }.padding(.trailing, 4)
    }
}

// MARK: Transform

struct TransformSection: View {
    let editor: EditorModel
    let layer: Layer

    var body: some View {
        Section2("Transform", id: "transform", extra: { more }) {
            ParamList(editor: editor, refs: PropIndex.transform(layer), layer: layer)
            if layer.content.hasPicture {
                Row("Anchor at", help: "Moves the anchor point to a corner, an edge or the middle. The layer stays where it is.") { AnchorGrid { editor.setAnchor($0) } }
            }
            Row("Face along path", help: "Turns the layer so it points where it is moving.") { Check(isOn: layer.autoOrients, name: "Face along path") { v in editor.editSelected("Auto-orient") { $0.autoOrients = v } } }
        }
    }

    private var more: some View {
        Menu {
            if layer.content.hasPicture {
                Button("Fit to Frame", systemImage: "arrow.down.right.and.arrow.up.left") { editor.fit(fill: false) }
                Button("Fill Frame", systemImage: "arrow.up.left.and.arrow.down.right") { editor.fit(fill: true) }
            }
            Button("Centre in Frame", systemImage: "dot.squareshape") { centre() }
            if layer.content.hasPicture {
                Button("Flip Horizontally", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right") { flip(0) }
                Button("Flip Vertically", systemImage: "arrow.up.and.down.righttriangle.up.righttriangle.down") { flip(1) }
            }
            Toggle("Separate Position Axes", isOn: Binding(get: { layer.transform.separatesPosition }, set: { editor.separatePosition($0) }))
            if !layer.transform.separatesPosition {
                Toggle("Curved Motion Path", isOn: Binding(get: { layer.transform.position.usesMotionPath }, set: { on in editor.editLayer(layer.id, "Curved Motion Path") { $0.transform.position.usesMotionPath = on } }))
            }
            Divider()
            Button("Copy Transform", systemImage: "doc.on.doc") { Clipboard.transform = layer.transform; editor.say("Transform copied") }
            Button("Paste Transform", systemImage: "doc.on.clipboard") { if let t = Clipboard.transform { editor.editSelected("Paste Transform") { let a = $0.transform.anchor; $0.transform = t; $0.transform.anchor = a } } }.disabled(Clipboard.transform == nil)
            Button("Reset Transform", systemImage: "arrow.uturn.backward", role: .destructive) { reset() }
        } label: { Image(systemName: "ellipsis").font(.system(size: 13, weight: .medium)).foregroundStyle(Color.dim).frame(width: 34, height: 32).contentShape(Rectangle()) }.accessibilityLabel("Transform commands").accessibilityIdentifier("transformMore")
    }

    private func centre() {
        let c = editor.comp.size, t = editor.time
        editor.editSelected("Centre in Frame") { l in
            let at = l.localTime(t)
            if l.transform.separatesPosition { l.transform.positionX.set([c.x / 2], at: at); l.transform.positionY.set([c.y / 2], at: at) }
            else { var p = l.transform.position.value(at: at); p[0] = c.x / 2; p[1] = c.y / 2; l.transform.position.set(p, at: at) }
        }
    }
    private func flip(_ axis: Int) { editor.editSelected("Flip") { l in l.transform.scale.mapValues { v in var w = v; w[axis] = -w[axis]; return w } } }
    private func reset() {
        let c = editor.comp.size, p = editor.project, comp = editor.comp
        editor.editSelected("Reset Transform") { l in
            let s = p.size(of: l, in: comp), z = l.content.isCameraOrLight ? l.transform.position.base[2] : 0
            l.transform = FluxoraCore.Transform(anchor: l.content.isCameraOrLight ? [0, 0, 0] : [s.x / 2, s.y / 2, 0], position: [c.x / 2, c.y / 2, z])
        }
    }
}

/// Nine spots for the anchor point.
private struct AnchorGrid: View {
    let pick: (Vec2) -> Void
    var body: some View {
        VStack(spacing: 0) {
            ForEach(0..<3, id: \.self) { y in
                HStack(spacing: 0) {
                    ForEach(0..<3, id: \.self) { x in
                        Button { pick(Vec2(Double(x) / 2, Double(y) / 2)) } label: { Rectangle().fill(Color.dim).frame(width: 6, height: 6).frame(width: 30, height: 24).contentShape(Rectangle()) }
                            .buttonStyle(.plain).accessibilityLabel(["Top", "Middle", "Bottom"][y] + " " + ["left", "centre", "right"][x])
                    }
                }
            }
        }.background(Rectangle().strokeBorder(Color.line).padding(.horizontal, 14).padding(.vertical, 11)).padding(.vertical, 3)
    }
}

// MARK: Compositing

private struct CompositingSection: View {
    let editor: EditorModel
    let layer: Layer

    private var others: [(UUID?, String)] { [(nil, "None")] + editor.comp.layers.filter { $0.id != layer.id }.map { (Optional($0.id), $0.name) } }

    var body: some View {
        Section2("Blending and Links", id: "compositing") {
            Row("Blend mode") {
                Menu {
                    ForEach(BlendMode.groups, id: \.0) { g in
                        Section(g.0) { ForEach(g.1, id: \.self) { m in Button { editor.editSelected("Blend Mode") { $0.blendMode = m } } label: { if m == layer.blendMode { Label(m.title, systemImage: "checkmark") } else { Text(m.title) } } } }
                    }
                } label: { MenuLabel(layer.blendMode.title) }.accessibilityLabel("Blend mode").accessibilityValue(layer.blendMode.title).accessibilityIdentifier("blendMode")
            }
            Row("Matte", help: "Shows this layer only where another layer is opaque or bright. The other layer is hidden.") {
                if let m = layer.matte { ChoiceMenu(options: MatteMode.allCases.map { ($0, $0.title) }, value: m.mode, name: "Matte mode") { v in editor.editSelected("Matte Mode") { $0.matte?.mode = v } } }
                ChoiceMenu(options: others.filter { o in o.0.map { id in editor.comp.layer(id)?.content.isVisual ?? false } ?? true }, value: layer.matte?.layerID, name: "Matte layer") { setMatte($0) }
            }
            Row("Parent", help: "This layer follows the movement, rotation and scale of its parent.") {
                ChoiceMenu(options: others.filter { o in o.0.map { editor.comp.canParent(layer.id, to: $0) } ?? true }, value: layer.parentID, name: "Parent layer") { editor.setParent($0) }
            }
            Row("Keep transparency", help: "Draws the layer only where something is already visible below it.") { Check(isOn: layer.preservesTransparency, name: "Keep transparency") { v in editor.editSelected("Preserve Transparency") { $0.preservesTransparency = v } } }
            Row("Guide layer", help: "Guide layers show while editing and are left out of exports.") { Check(isOn: layer.isGuide, name: "Guide layer") { v in editor.editSelected("Guide Layer") { $0.isGuide = v } } }
        }
    }

    private func setMatte(_ id: UUID?) {
        let me = layer.id, old = layer.matte?.layerID
        editor.editComp("Matte") { c in
            guard let i = c.index(of: me) else { return }
            c.layers[i].matte = id.map { MatteLink(layerID: $0, mode: c.layers[i].matte?.mode ?? .alpha) }
            if let id, let k = c.index(of: id) { c.layers[k].isVisible = false }
            // A layer that is no longer used as a matte comes back.
            if let old, old != id, let k = c.index(of: old), !c.layers.contains(where: { $0.matte?.layerID == old }) { c.layers[k].isVisible = true }
        }
    }
}

/// Text that looks like the other value menus, for menus with sections.
struct MenuLabel: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        HStack(spacing: 4) {
            Text(title).font(.ui).lineLimit(1)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(Color.dim)
        }.foregroundStyle(Color.ink).padding(.horizontal, 8).frame(minHeight: 28).background(Color.raised).overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.line)).contentShape(Rectangle())
    }
}

// MARK: Masks

private struct MaskSection: View {
    let editor: EditorModel
    let layer: Layer

    var body: some View {
        Section2("Masks", id: "masks", extra: { adder }) {
            if layer.masks.isEmpty { Text("A mask cuts the layer to a shape you draw.").font(.small).foregroundStyle(Color.dim).padding(.horizontal, 12).padding(.bottom, 6).frame(maxWidth: .infinity, alignment: .leading) }
            ForEach(layer.masks) { m in mask(m) }
        }
    }

    private var adder: some View {
        Menu {
            Button("Rectangle", systemImage: "rectangle") { let r = editor.maskFrame(); editor.addMask(.rectangle(x: r.minX, y: r.minY, width: r.width, height: r.height), name: "Mask") }
            Button("Rounded Rectangle", systemImage: "app") { let r = editor.maskFrame(); editor.addMask(.rectangle(x: r.minX, y: r.minY, width: r.width, height: r.height, radius: min(r.width, r.height) * 0.2), name: "Mask") }
            Button("Ellipse", systemImage: "circle") { let r = editor.maskFrame(); editor.addMask(.ellipse(center: Vec2(r.midX, r.midY), radius: Vec2(r.width / 2, r.height / 2)), name: "Mask") }
            Button("Star", systemImage: "star") { let r = editor.maskFrame(), s = min(r.width, r.height) / 2; editor.addMask(.star(center: Vec2(r.midX, r.midY), points: 5, outer: s, inner: s / 2), name: "Mask") }
            Button("Draw with Pen", systemImage: "pencil.tip") { editor.addMask(nil, name: "Mask") }
        } label: { Image(systemName: "plus").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.ink).frame(width: 34, height: 32).contentShape(Rectangle()) }.accessibilityLabel("Add mask").accessibilityIdentifier("addMask")
    }

    private func change(_ id: UUID, _ name: String, _ body: (inout Mask) -> Void) { editor.editLayer(layer.id, name) { l in if let i = l.masks.firstIndex(where: { $0.id == id }) { body(&l.masks[i]) } } }

    @ViewBuilder private func mask(_ m: Mask) -> some View {
        HStack(spacing: 4) {
            Button { Ask.text(title: "Mask Name", value: m.name) { s in change(m.id, "Rename Mask") { $0.name = s } } } label: { Text(m.name).font(.uiBold).foregroundStyle(Color.ink).lineLimit(1).frame(maxWidth: .infinity, minHeight: 34, alignment: .leading).contentShape(Rectangle()) }.buttonStyle(.plain)
            ChoiceMenu(options: MaskMode.allCases.map { ($0, $0.title) }, value: m.mode, name: "Mask mode") { v in change(m.id, "Mask Mode") { $0.mode = v } }
            IconButton("circle.righthalf.filled.inverse", "Invert mask", isOn: m.isInverted, size: 14, width: 32) { change(m.id, "Invert Mask") { $0.isInverted.toggle() } }
            Menu {
                Section("Follow what is inside") {
                    Button("Track Forward", systemImage: "forward") { editor.trackMask(m.id, forward: true, perspective: false) }
                    Button("Track Backward", systemImage: "backward") { editor.trackMask(m.id, forward: false, perspective: false) }
                    Button("Track Forward with Perspective", systemImage: "perspective") { editor.trackMask(m.id, forward: true, perspective: true) }
                }
                Button("Duplicate", systemImage: "plus.square.on.square") { editor.editLayer(layer.id, "Duplicate Mask") { l in var c = m; c.id = UUID(); c.name += " copy"; l.masks.append(c) } }
                Button("Delete", systemImage: "trash", role: .destructive) { editor.editLayer(layer.id, "Delete Mask") { $0.masks.removeAll { $0.id == m.id } } }
            } label: { Image(systemName: "ellipsis").font(.system(size: 13, weight: .medium)).foregroundStyle(Color.dim).frame(width: 32, height: 32).contentShape(Rectangle()) }.accessibilityLabel("Mask commands")
        }.padding(.leading, 12).padding(.trailing, 8)
        ParamList(editor: editor, refs: PropIndex.mask(m), layer: layer)
    }
}

private struct MaterialSection: View {
    let editor: EditorModel
    let layer: Layer
    var body: some View {
        Section2("3D Material", id: "material", open: false) {
            Row("Lit by lights", help: "When off, the layer keeps its own colors no matter which lights there are.") { Check(isOn: layer.material.acceptsLights, name: "Lit by lights") { v in editor.editSelected("Accept Lights") { $0.material.acceptsLights = v } } }
            if layer.material.acceptsLights { ParamList(editor: editor, refs: PropIndex.material(), layer: layer) }
        }
    }
}

/// Saves the layer, or what is special about it, for reuse in other projects.
private struct PresetSaver: View {
    let editor: EditorModel
    let layer: Layer
    @State private var shows = false
    var body: some View {
        HStack(spacing: 8) {
            Button("Layer Presets") { shows = true }.buttonStyle(.panel).accessibilityIdentifier("layerPresets")
            Button("Save as Preset") { Ask.text(title: "Save Layer Preset", value: layer.name, button: "Save") { editor.savePreset(.layer, name: $0) } }.buttonStyle(.panel)
            Spacer()
        }.padding(12).sheet(isPresented: $shows) { PresetSheet(editor: editor, kinds: [.layer, .shape, .text]) }
    }
}
