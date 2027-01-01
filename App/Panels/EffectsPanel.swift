import SwiftUI
import UIKit
import FluxoraCore
import FluxoraRender

/// The effects of the selected layer in the order they run, with the layer's transform as one of the steps.
struct EffectsPanel: View {
    let editor: EditorModel
    @State private var reorders = false
    @State private var showsPresets = false

    var body: some View {
        if let l = editor.primary, l.takesEffects {
            VStack(spacing: 0) {
                bar(l)
                Divide()
                if l.effects.isEmpty { Hint("No effects yet. Add one, or start from a preset.") }
                else if reorders { order(l) }
                else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(l.effects.enumerated()), id: \.element.id) { i, e in
                                if l.transformStage == i { transformStep(l) }
                                EffectCard(editor: editor, layer: l, effect: e, isFirst: i == 0, isLast: i == l.effects.count - 1)
                                Divide()
                            }
                        }.padding(.bottom, 24)
                    }.id(l.id).accessibilityIdentifier("effectList")
                }
            }
            .sheet(isPresented: $showsPresets) { PresetSheet(editor: editor, kinds: [.effects, .color, .shake, .transition]) }
        } else { Hint(editor.primary == nil ? "Select a layer to add effects." : "This kind of layer has no picture for effects.") }
    }

    private func bar(_ l: Layer) -> some View {
        HStack(spacing: 6) {
            Button { editor.showsEffectBrowser = true } label: { Label("Add Effect", systemImage: "plus") }.buttonStyle(.primaryPanel).accessibilityIdentifier("addEffect")
            Button("Presets") { showsPresets = true }.buttonStyle(.panel).accessibilityIdentifier("effectPresets")
            Spacer(minLength: 0)
            IconButton("arrow.up.arrow.down", "Change the order", isOn: reorders, size: 13, width: 34) { reorders.toggle() }.disabled(l.effects.isEmpty).accessibilityIdentifier("reorderEffects")
            IconButton(l.effectsEnabled ? "eye" : "eye.slash", "Turn all effects on or off", isOn: !l.effectsEnabled, size: 13, width: 34) { let v = !l.effectsEnabled; editor.editSelected("Effects On/Off") { $0.effectsEnabled = v } }
            Menu {
                Button("Copy All Effects", systemImage: "doc.on.doc") { editor.copyEffects() }.disabled(l.effects.isEmpty)
                Button("Paste Effects", systemImage: "doc.on.clipboard") { editor.pasteEffects() }.disabled(Clipboard.effects.isEmpty)
                Divider()
                ForEach([PresetKind.effects, .color, .shake, .transition], id: \.self) { k in Button("Save as \(k.title) Preset") { Ask.text(title: "Save Preset", value: l.effects.first?.name ?? "Preset", button: "Save") { editor.savePreset(k, name: $0) } }.disabled(l.effects.isEmpty) }
                Divider()
                Button("Open All") { expand(true) }
                Button("Fold All") { expand(false) }
                Button("Remove All Effects", systemImage: "trash", role: .destructive) { editor.editSelected("Remove Effects") { $0.effects = []; $0.transformStage = nil } }.disabled(l.effects.isEmpty)
            } label: { Image(systemName: "ellipsis").font(.system(size: 14, weight: .medium)).foregroundStyle(Color.ink).frame(width: 34, height: 38).contentShape(Rectangle()) }.accessibilityLabel("Effect commands").accessibilityIdentifier("effectsMore")
        }.padding(.leading, 10).padding(.trailing, 4).frame(height: 42)
    }

    private func expand(_ on: Bool) { editor.editLayer(editor.primaryID, on ? "Open Effects" : "Fold Effects") { l in for i in l.effects.indices { l.effects[i].isExpanded = on } } }

    private func transformStep(_ l: Layer) -> some View {
        HStack {
            Image(systemName: "arrow.down").font(.system(size: 10, weight: .bold))
            Text("Transform").font(.uiBold)
            Text("effects below work on the whole frame").font(.small)
            Spacer()
        }.foregroundStyle(Color.dim).padding(.horizontal, 12).frame(height: 30).background(Color.track)
    }

    // MARK: Order

    private enum Step: Hashable { case effect(UUID), transform }

    private func order(_ l: Layer) -> some View {
        var steps = l.effects.map { Step.effect($0.id) }
        steps.insert(.transform, at: min(l.transformStage ?? steps.count, steps.count))
        return List {
            ForEach(steps, id: \.self) { s in
                HStack {
                    switch s {
                    case .effect(let id): Text(l.effects.first { $0.id == id }?.name ?? "").font(.ui)
                    case .transform: Label("Transform", systemImage: "move.3d").font(.uiBold).foregroundStyle(Color.signal)
                    }
                }.foregroundStyle(Color.ink).listRowBackground(Color.panel).frame(minHeight: 30)
            }
            .onMove { from, to in
                var new = steps
                new.move(fromOffsets: from, toOffset: to)
                editor.editLayer(l.id, "Reorder Effects") { l in
                    let old = Dictionary(uniqueKeysWithValues: l.effects.map { ($0.id, $0) })
                    l.effects = new.compactMap { if case .effect(let id) = $0 { return old[id] }; return nil }
                    let at = new.firstIndex(of: .transform) ?? l.effects.count
                    l.transformStage = at == l.effects.count ? nil : at
                }
            }
        }
        .listStyle(.plain).environment(\.editMode, .constant(.active)).scrollContentBackground(.hidden)
        .safeAreaInset(edge: .bottom) { Text("Effects run from top to bottom. Those after Transform see the layer in place, including what lies outside its edges.").font(.small).foregroundStyle(Color.dim).padding(8).frame(maxWidth: .infinity).background(Color.panel) }
    }
}

/// One effect with all its controls.
private struct EffectCard: View {
    let editor: EditorModel
    let layer: Layer
    let effect: EffectInstance
    let isFirst: Bool
    let isLast: Bool

    private var spec: EffectSpec? { EffectCatalog.spec(effect.typeID) }
    private var hasPoints: Bool { spec?.params.contains { $0.kind == .point } ?? false }

    var body: some View {
        VStack(spacing: 0) {
            head.background(editor.activeEffect == effect.id ? Color.raised : Color.panel)
            if effect.isExpanded {
                if let spec {
                    ForEach(spec.params) { p in
                        if p.canKeyframe { ParamRow(editor: editor, ref: .effect(effect.id, p), layer: layer) } else { LinkRow(editor: editor, effect: effect, param: p, layer: layer) }
                    }
                } else { Text("This effect comes from a newer version of Fluxora.").font(.small).foregroundStyle(Color.warn).padding(12) }
            }
        }.opacity(effect.isEnabled ? 1 : 0.55)
    }

    private var head: some View {
        HStack(spacing: 0) {
            Check(isOn: effect.isEnabled, name: "\(effect.name) on") { v in editor.editEffect(effect.id, v ? "Turn On Effect" : "Turn Off Effect") { $0.isEnabled = v } }
            Button { editor.editEffect(effect.id, "Fold Effect") { $0.isExpanded.toggle() }; if hasPoints, !effect.isExpanded { editor.activeEffect = effect.id } } label: {
                HStack(spacing: 6) {
                    Text(effect.name).font(.uiBold).foregroundStyle(Color.ink).lineLimit(1)
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).rotationEffect(.degrees(effect.isExpanded ? 90 : 0)).foregroundStyle(Color.dim)
                    Spacer(minLength: 0)
                }.frame(minHeight: 38).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityIdentifier("effect.\(effect.name)")
            if hasPoints { IconButton("scope", "Move this effect's points on the preview", isOn: editor.activeEffect == effect.id, size: 14, width: 32) { editor.activeEffect = editor.activeEffect == effect.id ? nil : effect.id } }
            IconButton("arrow.uturn.backward", "Reset effect", size: 12, width: 32) { editor.resetEffect(effect.id) }
            Menu {
                if let s = spec { Section(s.summary) { EmptyView() } }
                Button("Move Up", systemImage: "arrow.up") { editor.moveEffect(effect.id, by: -1) }.disabled(isFirst && layer.transformStage != 0)
                Button("Move Down", systemImage: "arrow.down") { editor.moveEffect(effect.id, by: 1) }.disabled(isLast && layer.transformStage != nil)
                Button("Duplicate", systemImage: "plus.square.on.square") { editor.duplicateEffect(effect.id) }
                Button("Copy", systemImage: "doc.on.doc") { editor.copyEffects([effect.id]) }
                Button("Rename", systemImage: "pencil") { Ask.text(title: "Effect Name", value: effect.name) { s in editor.editEffect(effect.id, "Rename Effect") { $0.name = s } } }
                Button("Save as Preset", systemImage: "square.and.arrow.down") { Ask.text(title: "Save Preset", value: effect.name, button: "Save") { n in editor.savePreset(kind, name: n, effects: [effect.id]) } }
                Button("Remove", systemImage: "trash", role: .destructive) { editor.removeEffect(effect.id) }
            } label: { Image(systemName: "ellipsis").font(.system(size: 13, weight: .medium)).foregroundStyle(Color.dim).frame(width: 34, height: 38).contentShape(Rectangle()) }.accessibilityLabel("\(effect.name) commands").accessibilityIdentifier("effectMenu.\(effect.name)")
        }.padding(.trailing, 2)
    }

    private var kind: PresetKind { switch spec?.category { case .shake?: return .shake; case .transition?: return .transition; case .color?, .grade?: return .color; default: return .effects } }
}

// MARK: - Browser

/// Still of what an effect does, made by the same renderer that runs it.
struct EffectThumb: View {
    let id: String
    let symbol: String
    @MainActor private static var cache: [String: UIImage] = [:]
    @MainActor private static func picture(_ id: String) -> UIImage? {
        if let hit = cache[id] { return hit }
        guard let u = Bundle.main.url(forResource: id, withExtension: "jpg"), let i = UIImage(contentsOfFile: u.path) else { return nil }
        cache[id] = i
        return i
    }
    var body: some View {
        Group {
            if let i = Self.picture(id) { Image(uiImage: i).resizable().aspectRatio(contentMode: .fill) }
            else { ZStack { Color.track; Image(systemName: symbol).font(.system(size: 18)).foregroundStyle(Color.faint) } }
        }.frame(height: 62).frame(maxWidth: .infinity).clipped()
    }
}

/// All effects: by category, by search, recently used and favourites.
struct EffectBrowser: View {
    let editor: EditorModel
    private enum Shelf: Hashable { case all, favourites, recent, category(EffectCategory) }
    @State private var query = ""
    @State private var shelf = Shelf.all
    @State private var favourites = Set(UserDefaults.standard.stringArray(forKey: Pref.favourites) ?? [])
    @State private var explained: EffectSpec?
    @Environment(\.dismiss) private var dismiss

    private var found: [EffectSpec] {
        if !query.isEmpty { return EffectCatalog.search(query) }
        switch shelf {
        case .all: return EffectCatalog.all
        case .favourites: return EffectCatalog.all.filter { favourites.contains($0.id) }
        case .recent: return (UserDefaults.standard.stringArray(forKey: Pref.recents) ?? []).compactMap { EffectCatalog.spec($0) }
        case .category(let c): return EffectCatalog.all.filter { $0.category == c }
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if query.isEmpty { TabStrip(options: [(Shelf.all, "All"), (.recent, "Recent"), (.favourites, "Favourites")] + EffectCategory.allCases.map { (Shelf.category($0), $0.title) }, value: $shelf); Divide() }
                if shelf == .category(.transition), query.isEmpty { Text("Transitions are placed on both clips at the nearest cut. On a single clip, hold a tile to add it at the closest end.").font(.small).foregroundStyle(Color.dim).padding(.horizontal, 12).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading) }
                let list = found
                if list.isEmpty { Hint(query.isEmpty ? (shelf == .favourites ? "Hold an effect to add it to your favourites." : "Effects you use appear here.") : "Nothing found for “\(query)”.") } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 102), spacing: 8)], spacing: 10) { ForEach(list) { tile($0) } }.padding(10)
                    }.id(shelf)
                }
            }
            .background(Color.panel).searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search \(EffectCatalog.all.count) effects")
            .navigationTitle("Effects").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .alert(explained?.name ?? "", isPresented: Binding(get: { explained != nil }, set: { if !$0 { explained = nil } }), presenting: explained) { _ in Button("OK") {} } message: { s in Text(s.summary) }
        }.presentationDetents([.medium, .large])
    }

    private func tile(_ s: EffectSpec) -> some View {
        Button { add(s) } label: {
            VStack(alignment: .leading, spacing: 3) {
                EffectThumb(id: s.id, symbol: s.category.symbol).overlay(alignment: .topTrailing) { if favourites.contains(s.id) { Image(systemName: "star.fill").font(.system(size: 10)).foregroundStyle(Color.key).padding(4) } }.border(Color.line)
                Text(s.name).font(.small).foregroundStyle(Color.ink).lineLimit(1).minimumScaleFactor(0.8)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(s.name).accessibilityHint(s.summary).accessibilityIdentifier("fx.\(s.id)")
        .contextMenu {
            Button(favourites.contains(s.id) ? "Remove from Favourites" : "Add to Favourites", systemImage: "star") {
                if favourites.contains(s.id) { favourites.remove(s.id) } else { favourites.insert(s.id) }
                UserDefaults.standard.set(favourites.sorted(), forKey: Pref.favourites)
            }
            if s.category == .transition { Button("Add to This Layer Only", systemImage: "square") { editor.addEffect(s); dismiss() } }
            Button("About This Effect", systemImage: "info.circle") { explained = s }
        }
    }

    private func add(_ s: EffectSpec) {
        // A cut nearby means a transition between clips is wanted, not one on a single clip.
        if s.category == .transition, editor.hasCutNearby { editor.addTransitionAcrossCut(s, length: 0.7) } else { editor.addEffect(s) }
        dismiss()
    }
}

extension EditorModel {
    /// True when two clips meet within a second and a half of the playhead.
    var hasCutNearby: Bool {
        let c = comp, visual = c.layers.filter { $0.takesEffects && $0.content.isVisual }
        return visual.contains { a in abs(a.outPoint - time) < 1.5 && visual.contains { b in a.id != b.id && abs(a.outPoint - b.inPoint) < c.frameDuration * 1.5 } }
    }
}

// MARK: - Presets

/// Ready-made and saved presets.
struct PresetSheet: View {
    let editor: EditorModel
    let kinds: [PresetKind]
    @State private var kind: PresetKind
    @State private var imports = false
    @AppStorage("presetStretch") private var stretch = false
    @Environment(\.dismiss) private var dismiss

    init(editor: EditorModel, kinds: [PresetKind]) { self.editor = editor; self.kinds = kinds; _kind = State(initialValue: kinds[0]) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if kinds.count > 1 { TabStrip(options: kinds.map { ($0, $0.title) }, value: $kind); Divide() }
                List {
                    let mine = editor.app.presetList.filter { $0.kind == kind }, ready = StarterPresets.all.filter { $0.kind == kind }
                    if !mine.isEmpty {
                        Section("Saved") {
                            ForEach(mine) { p in
                                row(p).swipeActions {
                                    Button("Delete", role: .destructive) { editor.app.deletePreset(p.id) }
                                    Button("Share") { send(p) }
                                }.contextMenu {
                                    Button("Share", systemImage: "square.and.arrow.up") { send(p) }
                                    Button("Rename", systemImage: "pencil") { Ask.text(title: "Preset Name", value: p.name) { n in var c = p; c.name = n; editor.app.save(c) } }
                                    Button("Delete", systemImage: "trash", role: .destructive) { editor.app.deletePreset(p.id) }
                                }
                            }
                        }
                    }
                    if !ready.isEmpty { Section("Included") { ForEach(ready) { row($0) } } }
                    if mine.isEmpty && ready.isEmpty { Text("Saved \(kind.title.lowercased()) presets appear here.").font(.ui).foregroundStyle(Color.dim).listRowBackground(Color.panel) }
                }.listStyle(.plain).scrollContentBackground(.hidden)
                Divide()
                Row("Stretch to layer length", help: "Spreads the preset's keyframes over the whole layer instead of keeping their original timing.") { Check(isOn: stretch, name: "Stretch to layer length") { stretch = $0 } }
            }
            .background(Color.panel).navigationTitle("Presets").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Import") { imports = true } }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .fileImporter(isPresented: $imports, allowedContentTypes: [.init(filenameExtension: PresetStore.fileExtension) ?? .data]) { r in if case .success(let u) = r { editor.app.open(file: u) } }
        }.presentationDetents([.medium, .large])
    }

    private func row(_ p: Preset) -> some View {
        Button { editor.apply(p, stretch: stretch); dismiss() } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(p.name).font(.ui).foregroundStyle(Color.ink)
                Text(detail(p)).font(.small).foregroundStyle(Color.dim).lineLimit(1)
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).listRowBackground(Color.panel).accessibilityIdentifier("preset.\(p.name)")
    }

    private func detail(_ p: Preset) -> String {
        if !p.effects.isEmpty { return p.effects.map(\.name).joined(separator: ", ") }
        if !p.animators.isEmpty { return "By " + p.animators[0].selector.unit.title.lowercased() }
        return p.content?.typeTitle ?? p.kind.title
    }

    private func send(_ p: Preset) {
        if let u = try? editor.app.presets.export(p, to: FileManager.default.temporaryDirectory) { share([u]) }
    }
}
