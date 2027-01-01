import CoreText
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import FluxoraCore
import FluxoraRender

/// Words, font, paint, strokes, shadow, path, warp and per-character animation of a text layer.
struct TextSections: View {
    let editor: EditorModel
    let layer: Layer
    @State private var showsFonts = false
    @State private var showsPresets = false

    private func change(_ name: String, _ gesture: String? = nil, _ body: (inout TextContent) -> Void) { editor.editLayer(layer.id, name, gesture: gesture) { body(&$0.text) } }

    var body: some View {
        let t = layer.text, groups = Dictionary(uniqueKeysWithValues: PropIndex.text(layer).map { ($0.id, $0.refs) })
        Section2("Text", id: "text") { words(t, groups["text"] ?? []) }
        Section2("Animation", id: "text.animation", extra: { animatorMenu }) { animators(t, groups) }
        Section2("Fill", id: "text.fill") { PaintEditor(editor: editor, layer: layer, paint: t.fill, refs: groups["text.fill"] ?? []) { n, g, body in change(n, g) { body(&$0.fill) } } }
        Section2("Strokes", id: "text.strokes", open: false, extra: { IconButton("plus", "Add stroke", size: 13, width: 34) { change("Add Stroke") { $0.strokes.append(Stroke(paint: Paint(color: $0.strokes.isEmpty ? [0, 0, 0, 1] : [1, 0.42, 0.24, 1]), width: ($0.size.base[0] * 0.06).rounded(.up))) } } }) { strokes(t, groups) }
        Section2("Shadow", id: "text.shadow", open: false, extra: { Check(isOn: t.shadow.isEnabled, name: "Shadow") { v in change("Shadow") { $0.shadow.isEnabled = v } } }) { ParamList(editor: editor, refs: groups["text.shadow"] ?? [], layer: layer) }
        Section2("Warp", id: "text.warp", open: false) {
            Row("Shape") { ChoiceMenu(options: TextWarp.Style.allCases.map { ($0, $0.title) }, value: t.warp.style, name: "Warp shape") { v in change("Warp") { $0.warp.style = v } } }
            ParamList(editor: editor, refs: groups["text.warp"] ?? [], layer: layer)
        }
        Section2("Text on a Path", id: "text.path", open: false, extra: { Check(isOn: t.pathOptions != nil, name: "Text on a path") { v in usePath(v) } }) {
            if let o = t.pathOptions {
                ParamList(editor: editor, refs: [PropIndex.textPath], layer: layer)
                Row("Shape") { Menu { Button("Circle") { setPath(circle) }; Button("Arc") { setPath(arc) }; Button("Wave") { setPath(wave) } } label: { MenuLabel("Replace with") } }
                Row("Letters follow") { Check(isOn: o.isPerpendicular, name: "Letters follow the direction") { v in change("Text Path") { $0.pathOptions?.isPerpendicular = v } } }
                Row("Other side") { Check(isOn: o.isReversed, name: "Reverse path") { v in change("Text Path") { $0.pathOptions?.isReversed = v } } }
            } else { Text("Letters run along a line you draw.").font(.small).foregroundStyle(Color.dim).padding(.horizontal, 12).frame(maxWidth: .infinity, alignment: .leading) }
        }
    }

    // MARK: Words

    @ViewBuilder private func words(_ t: TextContent, _ refs: [PropRef]) -> some View {
        Button { editor.text = TextEntry(title: "Text", value: t.string, hasLines: true) { s in change("Edit Text") { $0.string = s } } } label: {
            HStack { Text(t.string.isEmpty ? "Tap to write" : t.string).font(.ui).foregroundStyle(Color.ink).lineLimit(2).multilineTextAlignment(.leading); Spacer(); Image(systemName: "character.cursor.ibeam").foregroundStyle(Color.dim) }
                .padding(.horizontal, 10).frame(minHeight: 40).background(Color.raised).border(Color.line).contentShape(Rectangle())
        }.buttonStyle(.plain).padding(.horizontal, 12).padding(.bottom, 4).accessibilityIdentifier("editText")
        Row("Font") {
            Button(FontList.title(t.fontName)) { showsFonts = true }.buttonStyle(.panel).accessibilityIdentifier("font")
                .sheet(isPresented: $showsFonts) { FontPicker(editor: editor, current: t.fontName, sample: t.string) { n, a in change("Font") { $0.fontName = n; $0.fontAssetID = a } } }
        }
        Row("Align") {
            HStack(spacing: 0) {
                ForEach(TextAlignment.allCases, id: \.self) { a in IconButton(["text.alignleft", "text.aligncenter", "text.alignright", "text.justify"][a.rawValue], ["Left", "Centre", "Right", "Justified"][a.rawValue], isOn: t.alignment == a, size: 14, width: 32) { change("Alignment") { $0.alignment = a } } }
                IconButton("textformat.size.larger", "All capitals", isOn: t.isAllCaps, size: 14, width: 34) { change("All Capitals") { $0.isAllCaps.toggle() } }
            }
        }
        ParamList(editor: editor, refs: refs.filter { $0.id != "text.path" && $0.id != "text.margin" }, layer: layer)
        if t.pathOptions != nil { ParamList(editor: editor, refs: refs.filter { $0.id == "text.margin" }, layer: layer) }
        timed(t)
    }

    /// Different words from a moment on, for captions and countdowns.
    @ViewBuilder private func timed(_ t: TextContent) -> some View {
        Row("Change words at", help: "Shows other words from the playhead on, in the same style.") {
            Button("Playhead") { let at = max(layer.localTime(editor.time), 0); editor.text = TextEntry(title: "New Words", value: t.string(at: at), hasLines: true) { s in change("Change Words") { c in c.timedStrings.removeAll { abs($0.time - at) < 1e-4 }; c.timedStrings.append(.init(time: at, string: s)); c.timedStrings.sort { $0.time < $1.time } } } }.buttonStyle(.panel)
        }
        ForEach(Array(t.timedStrings.enumerated()), id: \.offset) { i, s in
            HStack(spacing: 8) {
                Button(editor.comp.timecode(s.time + layer.startTime)) { editor.seek(s.time + layer.startTime) }.font(.smallNumber).foregroundStyle(Color.signal)
                Button { editor.text = TextEntry(title: "Words", value: s.string, hasLines: true) { v in change("Change Words") { if $0.timedStrings.indices.contains(i) { $0.timedStrings[i].string = v } } } } label: { Text(s.string).font(.ui).foregroundStyle(Color.ink).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading) }
                IconButton("xmark", "Remove", size: 10, width: 30) { change("Remove Words") { if $0.timedStrings.indices.contains(i) { $0.timedStrings.remove(at: i) } } }
            }.buttonStyle(.plain).padding(.leading, 32).padding(.trailing, 8).frame(height: 32)
        }
    }

    @ViewBuilder private func strokes(_ t: TextContent, _ groups: [String: [PropRef]]) -> some View {
        ForEach(Array(t.strokes.enumerated()), id: \.offset) { i, s in
            HStack(spacing: 4) {
                Text("Stroke \(i + 1)").font(.uiBold).foregroundStyle(Color.ink)
                Spacer()
                Text("Behind fill").font(.small).foregroundStyle(Color.dim)
                Check(isOn: s.isBehindFill, name: "Behind fill") { v in change("Stroke Order") { if $0.strokes.indices.contains(i) { $0.strokes[i].isBehindFill = v } } }
                IconButton("trash", "Remove stroke", size: 12, width: 32) { change("Remove Stroke") { if $0.strokes.indices.contains(i) { $0.strokes.remove(at: i) } } }
            }.padding(.leading, 12).padding(.trailing, 8)
            PaintEditor(editor: editor, layer: layer, paint: s.paint, refs: groups["text.stroke\(i)"] ?? []) { n, g, body in change(n, g) { if $0.strokes.indices.contains(i) { body(&$0.strokes[i].paint) } } }
        }
        if t.strokes.isEmpty { Text("Outlines around the letters. Add several for stacked outlines.").font(.small).foregroundStyle(Color.dim).padding(.horizontal, 12).frame(maxWidth: .infinity, alignment: .leading) }
    }

    // MARK: Animators

    private var animatorMenu: some View {
        Menu {
            Button("Ready-made Animations", systemImage: "sparkles.rectangle.stack") { showsPresets = true }
            Section("Animate") {
                ForEach(["Position", "Scale", "Rotation", "Opacity", "Blur", "Tracking", "Color"], id: \.self) { n in Button(n) { addAnimator(n) } }
            }
            Button("Wiggle", systemImage: "waveform.path") { addAnimator("Wiggle") }
            if !layer.text.animators.isEmpty { Button("Save as Preset", systemImage: "square.and.arrow.down") { Ask.text(title: "Save Text Animation", value: "My Animation", button: "Save") { editor.savePreset(.text, name: $0) } } }
        } label: { Image(systemName: "plus").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.ink).frame(width: 34, height: 32).contentShape(Rectangle()) }
            .accessibilityLabel("Add text animation").accessibilityIdentifier("addAnimator")
            .sheet(isPresented: $showsPresets) { PresetSheet(editor: editor, kinds: [.text]) }
    }

    private func addAnimator(_ kind: String) {
        var a = TextAnimator(name: kind)
        let size = layer.text.size.base[0]
        switch kind {
        case "Position": a.position = Property([0, size, 0])
        case "Scale": a.scale = Property([0, 0])
        case "Rotation": a.rotation = Property([0, 0, 90])
        case "Opacity": a.opacity = Property(0)
        case "Blur": a.blur = Property(size * 0.3)
        case "Tracking": a.tracking = Property(200)
        case "Color": a.fillColor = Property([1, 0.42, 0.24, 1])
        default: a.selector.kind = .wiggly; a.position = Property([0, size * 0.2, 0]); a.rotation = Property([0, 0, 8])
        }
        if a.selector.kind == .range {
            // Letters leave the range one after another, so each settles into its normal place.
            let from = layer.localTime(layer.inPoint), to = from + min(1.2, layer.duration / 2)
            a.selector.shape = .rampUp
            a.selector.offset = Property([-100], keyframes: [Keyframe(time: from, value: [-100], incoming: .bezier, outgoing: .bezier), Keyframe(time: to, value: [100], incoming: .bezier, outgoing: .bezier)])
        }
        change("Add \(kind) Animator") { $0.animators.append(a) }
    }

    private func animator(_ id: UUID, _ name: String, _ body: (inout TextAnimator) -> Void) { change(name) { if let i = $0.animators.firstIndex(where: { $0.id == id }) { body(&$0.animators[i]) } } }

    /// Values that do nothing are folded away, so an animator shows what it really changes.
    private func active(_ r: PropRef) -> Bool {
        guard let p = r.get(layer) else { return false }
        return p.isAnimated || p.expression != nil || p.base != (r.defaults.map { Array($0.prefix(p.base.count)) } ?? [])
    }

    private static let selectorKeys: Set<String> = ["start", "end", "offset", "easeHigh", "easeLow", "smoothness", "wiggles", "correlation", "amount"]

    @ViewBuilder private func animators(_ t: TextContent, _ groups: [String: [PropRef]]) -> some View {
        if t.animators.isEmpty { Text("Moves letters, words or lines one after another. Start with a ready-made animation or build your own.").font(.small).foregroundStyle(Color.dim).padding(.horizontal, 12).frame(maxWidth: .infinity, alignment: .leading) }
        ForEach(t.animators) { a in
            let refs = groups["animator.\(a.id)"] ?? [], cut = "animator.\(a.id).".count
            let range = refs.filter { Self.selectorKeys.contains(String($0.id.dropFirst(cut))) }, values = refs.filter { !Self.selectorKeys.contains(String($0.id.dropFirst(cut))) }
            HStack(spacing: 4) {
                Button { Ask.text(title: "Animator Name", value: a.name) { s in animator(a.id, "Rename Animator") { $0.name = s } } } label: { Text(a.name).font(.uiBold).foregroundStyle(Color.ink).frame(maxWidth: .infinity, minHeight: 34, alignment: .leading).contentShape(Rectangle()) }.buttonStyle(.plain)
                Menu {
                    ForEach(values.filter { !active($0) }) { r in Button(r.title) { show(r) } }
                    if a.fillColor == nil { Button("Fill Color") { animator(a.id, "Animate Color") { $0.fillColor = Property([1, 0.42, 0.24, 1]) } } }
                } label: { Text("Add").font(.ui).foregroundStyle(Color.signal).frame(width: 40, height: 32).contentShape(Rectangle()) }.accessibilityLabel("Add a value to this animator")
                IconButton("trash", "Remove animator", size: 12, width: 32) { change("Remove Animator") { $0.animators.removeAll { $0.id == a.id } } }
            }.padding(.leading, 12).padding(.trailing, 8).background(Color.track)
            ParamList(editor: editor, refs: values.filter { active($0) }, layer: layer)
            DisclosureRow(title: "Which letters", id: "animator.range") {
                Row("Selector") { ChoiceMenu(options: TextSelector.Kind.allCases.map { ($0, $0.title) }, value: a.selector.kind, name: "Selector") { v in animator(a.id, "Selector") { $0.selector.kind = v } } }
                Row("Count by") { ChoiceMenu(options: SelectorUnit.allCases.map { ($0, $0.title) }, value: a.selector.unit, name: "Count by") { v in animator(a.id, "Selector Unit") { $0.selector.unit = v } } }
                if a.selector.kind == .range {
                    Row("Shape") { ChoiceMenu(options: SelectorShape.allCases.map { ($0, $0.title) }, value: a.selector.shape, name: "Selector shape") { v in animator(a.id, "Selector Shape") { $0.selector.shape = v } } }
                    Row("Random order") { Check(isOn: a.selector.randomizesOrder, name: "Random order") { v in animator(a.id, "Random Order") { $0.selector.randomizesOrder = v } } }
                }
                if a.selector.randomizesOrder || a.selector.kind == .wiggly { Row("Random seed") { Scrub(name: "Random Seed", value: Double(a.selector.seed), range: 0...9999, isWhole: true) { v, g in change("Random Seed", g) { if let i = $0.animators.firstIndex(where: { $0.id == a.id }) { $0.animators[i].selector.seed = Int(v) } } }.frame(width: 90) } }
                ParamList(editor: editor, refs: range, layer: layer)
            }
        }
    }

    /// A value only stays in the list once it differs from neutral, so it starts with a small change.
    private func show(_ r: PropRef) {
        guard var p = r.get(layer) else { return }
        let size = layer.text.size.base[0], key = r.id.split(separator: ".").last.map(String.init) ?? ""
        let start: [String: [Double]] = ["position": [0, size * 0.5, 0], "anchor": [0, 50], "scale": [50, 50], "rotation": [0, 0, 20], "skew": [20], "opacity": [0], "tracking": [100], "baseline": [size * 0.3], "blur": [size * 0.15], "stroke": [size * 0.03], "hue": [90], "characters": [5]]
        p.base = start[key] ?? p.base.map { $0 + 1 }
        editor.editLayer(layer.id, "Animate \(r.title)") { r.set(&$0, p) }
    }

    // MARK: Path

    private var reach: Double { min(editor.comp.size.x, editor.comp.size.y) * 0.35 }
    private var middle: Vec2 { editor.comp.size / 2 }
    private var circle: BezierPath { .ellipse(center: middle, radius: Vec2(reach, reach)) }
    private var arc: BezierPath { BezierPath(vertices: [PathVertex(middle + Vec2(-reach, 0), out: Vec2(reach * 0.5, -reach * 0.7)), PathVertex(middle + Vec2(reach, 0), in: Vec2(-reach * 0.5, -reach * 0.7))], isClosed: false) }
    private var wave: BezierPath { BezierPath(vertices: [PathVertex(middle + Vec2(-reach, 0), out: Vec2(reach * 0.35, -reach * 0.5)), PathVertex(middle, in: Vec2(-reach * 0.35, -reach * 0.5), out: Vec2(reach * 0.35, reach * 0.5)), PathVertex(middle + Vec2(reach, 0), in: Vec2(-reach * 0.35, reach * 0.5))], isClosed: false) }
    private func usePath(_ on: Bool) {
        let p = arc
        change("Text on a Path") { $0.pathOptions = on ? TextPathOptions(path: p) : nil }
        editor.pathTarget = on ? .text : nil
    }
    private func setPath(_ p: BezierPath) { change("Text Path") { $0.pathOptions?.path = AnimatedPath(p) } }
}

/// Folds a few rows away inside a section.
struct DisclosureRow<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    @AppStorage private var isOpen: Bool
    init(title: String, id: String, @ViewBuilder content: () -> Content) { self.title = title; self.content = content(); _isOpen = AppStorage(wrappedValue: false, "section." + id) }
    var body: some View {
        Button { isOpen.toggle() } label: {
            HStack(spacing: 6) { Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).rotationEffect(.degrees(isOpen ? 90 : 0)).frame(width: 12); Text(title).font(.ui); Spacer() }.foregroundStyle(Color.dim).padding(.leading, 12).frame(height: 32).contentShape(Rectangle())
        }.buttonStyle(.plain)
        if isOpen { content }
    }
}

// MARK: - Fonts

@MainActor enum FontList {
    struct Family: Identifiable { let id: String; let faces: [String] }
    static let system: [Family] = UIFont.familyNames.sorted().map { Family(id: $0, faces: UIFont.fontNames(forFamilyName: $0)) }.filter { !$0.faces.isEmpty }
    /// Readable name of a font, such as "Avenir Next Bold".
    static func title(_ name: String) -> String { UIFont(name: name, size: 12).map { CTFontCopyFullName($0 as CTFont) as String } ?? name }
}

/// Every installed font, shown in its own letters, plus the fonts imported into this project.
struct FontPicker: View {
    let editor: EditorModel
    let current: String
    let sample: String
    let choose: (String, UUID?) -> Void
    @State private var query = ""
    @State private var opened: String?
    @State private var imports = false
    @Environment(\.dismiss) private var dismiss

    private var mine: [(name: String, asset: Asset)] {
        editor.project.assets.filter { $0.kind == .font }.compactMap { a in FontLibrary.shared.register(editor.mediaFolder.appendingPathComponent(a.fileName)).map { ($0, a) } }
    }
    private var families: [FontList.Family] { query.isEmpty ? FontList.system : FontList.system.filter { f in f.id.localizedCaseInsensitiveContains(query) || f.faces.contains { $0.localizedCaseInsensitiveContains(query) } } }

    var body: some View {
        NavigationStack {
            List {
                if !mine.isEmpty { Section("Imported") { ForEach(mine, id: \.asset.id) { m in face(m.name, title: m.asset.name, asset: m.asset.id) } } }
                Section("Installed") {
                    ForEach(families) { f in
                        if f.faces.count == 1 { face(f.faces[0], title: f.id, asset: nil) } else {
                            Button { opened = opened == f.id ? nil : f.id } label: {
                                HStack { Text(f.id).font(.custom(f.faces[0], size: 17)).foregroundStyle(Color.ink); Spacer(); Text("\(f.faces.count)").font(.smallNumber).foregroundStyle(Color.dim); Image(systemName: opened == f.id ? "chevron.down" : "chevron.right").font(.system(size: 10, weight: .bold)).foregroundStyle(Color.dim) }
                            }
                            if opened == f.id { ForEach(f.faces, id: \.self) { n in face(n, title: FontList.title(n), asset: nil).padding(.leading, 16) } }
                        }
                    }
                }
            }
            .listStyle(.plain).searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search fonts")
            .navigationTitle("Font").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Import") { imports = true } }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .fileImporter(isPresented: $imports, allowedContentTypes: [.font], allowsMultipleSelection: true) { r in
                guard case .success(let urls) = r else { return }
                editor.importFiles(urls.map { ($0, nil) }, place: false) { made in
                    if let a = made.first(where: { $0.kind == .font }), let n = FontLibrary.shared.register(editor.mediaFolder.appendingPathComponent(a.fileName)) { choose(n, a.id) }
                }
            }
        }.onAppear { opened = FontList.system.first { $0.faces.contains(current) }?.id }
    }

    private func face(_ name: String, title: String, asset: UUID?) -> some View {
        Button { choose(name, asset) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.small).foregroundStyle(Color.dim)
                    Text(sample.split(separator: "\n").first.map(String.init) ?? "Fluxora").font(.custom(name, size: 19)).foregroundStyle(Color.ink).lineLimit(1)
                }
                Spacer()
                if name == current { Image(systemName: "checkmark").foregroundStyle(Color.signal) }
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(title)
    }
}
