import ImageIO
import SwiftUI
import FluxoraCore
import FluxoraRender

/// Files and compositions that belong to the project.
struct MediaPanel: View {
    let editor: EditorModel
    @Binding var source: MediaSource?

    private let columns = [GridItem(.adaptive(minimum: 98), spacing: 8)]

    var body: some View {
        let p = editor.project, missing = Set(editor.missingAssets.map(\.id)), used = p.usedAssetIDs
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Button { source = .photos } label: { Label("Photos", systemImage: "photo.on.rectangle") }.buttonStyle(.primaryPanel).accessibilityIdentifier("importPhotos")
                    Button { source = .files } label: { Label("Files", systemImage: "folder") }.buttonStyle(.panel).accessibilityIdentifier("importFiles")
                    Spacer(minLength: 0)
                    Button("Clean Up") { clean(unused: p.assets.filter { !used.contains($0.id) }.count) }.buttonStyle(.panel).disabled(p.assets.isEmpty)
                }.padding(10)
                if !missing.isEmpty { Label("\(missing.count) files are missing. Replace them to restore the layers that use them.", systemImage: "exclamationmark.triangle").font(.small).foregroundStyle(Color.warn).padding(.horizontal, 12).padding(.bottom, 8) }
                if p.assets.isEmpty { Text("Videos, pictures, sound, fonts and LUTs that you import are copied into the project and listed here.").font(.ui).foregroundStyle(Color.dim).padding(.horizontal, 12).padding(.bottom, 12) }
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(p.assets) { a in
                        Menu { commands(a, isUsed: used.contains(a.id)) } label: { AssetTile(asset: a, folder: editor.mediaFolder, isMissing: missing.contains(a.id), isUsed: used.contains(a.id)) }
                            .accessibilityLabel(a.name).accessibilityIdentifier("asset.\(a.name)")
                    }
                }.padding(.horizontal, 10).padding(.bottom, 10)
                Divide()
                compositions(p)
            }.padding(.bottom, 24)
        }.accessibilityIdentifier("mediaPanel")
    }

    // MARK: Files

    @ViewBuilder private func commands(_ a: Asset, isUsed: Bool) -> some View {
        if a.kind != .lut && a.kind != .font { Button("Add to Timeline", systemImage: "plus") { add(a) } }
        if a.kind == .lut { Button("Apply as Color Look", systemImage: "camera.filters") { applyLook(a) }.disabled(!(editor.primary?.takesEffects ?? false)) }
        if a.kind == .font { Button("Use for Selected Text", systemImage: "textformat") { useFont(a) }.disabled(!editor.selected.contains { if case .text = $0.content { return true }; return false }) }
        Button("Select Layers That Use It", systemImage: "checkmark.circle") { editor.selection = Set(editor.comp.layers.filter { $0.content.assetID == a.id }.map(\.id)) }.disabled(!isUsed)
        Divider()
        if a.kind == .video || a.kind == .image { Button("Replace from Photos", systemImage: "photo") { source = .replacePhotos(a.id) } }
        Button("Replace from Files", systemImage: "folder") { source = .replaceFiles(a.id) }
        if a.kind == .video {
            if a.proxyFileName == nil { Button("Make Preview Copy", systemImage: "hare") { editor.makeProxy(a) } }
            else { Button("Remove Preview Copy", systemImage: "hare") { editor.removeProxy(a) } }
        }
        Button("Rename", systemImage: "pencil") { Ask.text(title: "File Name", value: a.name) { n in editor.edit("Rename File") { p in if let i = p.assets.firstIndex(where: { $0.id == a.id }) { p.assets[i].name = n } } } }
        Divider()
        Button(isUsed ? "Remove with Its Layers" : "Remove", systemImage: "trash", role: .destructive) { editor.removeAsset(a.id) }
        Section(details(a)) { EmptyView() }
    }

    private func details(_ a: Asset) -> String {
        var parts: [String] = []
        if a.width > 0 { parts.append("\(a.width)×\(a.height)") }
        if a.fps > 0 { parts.append(Say.rate(a.fps)) }
        if a.duration > 0 { parts.append(Say.length(a.duration)) }
        if a.isHDR { parts.append("HDR") }
        if a.proxyFileName != nil { parts.append("preview copy") }
        return parts.joined(separator: "  ")
    }

    private func add(_ a: Asset) { if let l = editor.addAsset(a) { editor.add(l, name: "Add \(a.name)"); editor.extendToFit() } }

    private func applyLook(_ a: Asset) {
        guard let spec = EffectCatalog.all.first(where: { $0.params.contains { $0.kind == .lut } }), let key = spec.params.first(where: { $0.kind == .lut })?.id else { return }
        editor.editSelected("Apply Look") { l in
            guard l.takesEffects else { return }
            var e = spec.makeInstance()
            e.assetRefs[key] = a.id; e.name = a.name
            l.effects.append(e)
        }
        editor.tab = .effects
    }

    private func useFont(_ a: Asset) {
        guard let name = FontLibrary.shared.register(editor.mediaFolder.appendingPathComponent(a.fileName)) else { return }
        editor.editSelected("Font") { l in if case .text = l.content { l.text.fontName = name; l.text.fontAssetID = a.id } }
    }

    private func clean(unused: Int) {
        editor.app.message = Message(title: "Remove unused files?", text: "\(unused) files are not used by any layer. Removing them frees space and cannot be undone. It also clears the undo history of this project. Your photo library is not touched.", actionTitle: "Remove") { editor.removeUnusedMedia() }
    }

    // MARK: Compositions

    private func compositions(_ p: Project) -> some View {
        Section2("Compositions", id: "compositions", extra: {
            IconButton("plus", "New composition", size: 13, width: 34) { editor.newComposition() }.accessibilityIdentifier("newComposition")
        }) {
            ForEach(p.compositions) { c in
                HStack(spacing: 8) {
                    Button { editor.openComp(c.id) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: c.id == p.mainCompositionID ? "star.square" : "square.stack.3d.up").font(.system(size: 13)).foregroundStyle(c.id == editor.compID ? Color.signal : Color.dim).frame(width: 20)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(c.name).font(c.id == editor.compID ? .uiBold : .ui).foregroundStyle(Color.ink).lineLimit(1)
                                Text("\(c.width)×\(c.height)  \(Say.rate(c.fps))  \(Say.length(c.duration))").font(.smallNumber).foregroundStyle(Color.dim).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }.frame(minHeight: 40).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Menu {
                        Button("Add to Timeline", systemImage: "plus") { editor.addComposition(c.id) }.disabled(p.wouldCreateCycle(nesting: c.id, in: editor.compID))
                        Button("Rename", systemImage: "pencil") { Ask.text(title: "Composition Name", value: c.name) { n in editor.edit("Rename Composition") { $0.update(c.id) { $0.name = n } } } }
                        Button("Duplicate", systemImage: "plus.square.on.square") { editor.duplicateComposition(c.id) }
                        Button("Export This One by Default", systemImage: "star") { editor.edit("Main Composition") { $0.mainCompositionID = c.id } }.disabled(c.id == p.mainCompositionID)
                        Button("Delete", systemImage: "trash", role: .destructive) { editor.deleteComposition(c.id) }.disabled(p.compositions.count == 1 || c.id == p.mainCompositionID)
                    } label: { Image(systemName: "ellipsis").font(.system(size: 14, weight: .medium)).foregroundStyle(Color.dim).frame(width: 38, height: 38).contentShape(Rectangle()) }.accessibilityLabel("\(c.name) commands")
                }.padding(.leading, 12).padding(.trailing, 4)
            }
        }
    }
}

/// Picture and facts of one file.
private struct AssetTile: View {
    let asset: Asset
    let folder: URL
    let isMissing: Bool
    let isUsed: Bool
    @State private var picture: CGImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ZStack {
                Color.track
                if let picture { Image(decorative: picture, scale: 1).resizable().aspectRatio(contentMode: .fit) }
                else { Image(systemName: isMissing ? "questionmark.square.dashed" : icon).font(.system(size: 20)).foregroundStyle(isMissing ? Color.warn : Color.faint) }
            }
            .frame(height: 64).frame(maxWidth: .infinity).clipped().border(Color.line)
            .overlay(alignment: .bottomTrailing) { if asset.duration > 0 { Text(Say.length(asset.duration)).font(.system(size: 9.5, weight: .medium).monospacedDigit()).foregroundStyle(.white).padding(.horizontal, 4).padding(.vertical, 1).background(.black.opacity(0.65)).padding(3) } }
            .overlay(alignment: .topLeading) { if asset.proxyFileName != nil { Image(systemName: "hare.fill").font(.system(size: 9)).foregroundStyle(.white).padding(3).background(.black.opacity(0.65)).padding(3) } }
            Text(asset.name).font(.small).foregroundStyle(isUsed ? Color.ink : Color.dim).lineLimit(1).truncationMode(.middle)
        }
        .contentShape(Rectangle())
        .task(id: asset) { picture = await Self.load(asset, folder) }
    }

    private var icon: String { switch asset.kind { case .video: return "film"; case .image: return "photo"; case .audio: return "waveform"; case .lut: return "camera.filters"; case .font: return "textformat" } }

    private static func load(_ a: Asset, _ folder: URL) async -> CGImage? {
        let url = folder.appendingPathComponent(a.fileName)
        switch a.kind {
        case .video: return await ClipThumbnails(url: url, height: 160).image(at: min(a.duration * 0.1, 1))
        case .image:
            return await Task.detached(priority: .utility) { () -> CGImage? in
                guard let s = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                return CGImageSourceCreateThumbnailAtIndex(s, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 240] as CFDictionary)
            }.value
        default: return nil
        }
    }
}

extension EditorModel {
    /// An empty composition with the settings of the current one.
    func newComposition() {
        let c = comp
        Ask.text(title: "New Composition", value: "Composition \(project.compositions.count + 1)", button: "Create") { [weak self] name in
            guard let self else { return }
            var n = Composition(name: name, width: c.width, height: c.height, fps: c.fps, duration: c.duration)
            n.motionBlur = c.motionBlur; n.blendsInLinearLight = c.blendsInLinearLight
            self.edit("New Composition") { $0.compositions.append(n) }
            self.openComp(n.id)
        }
    }

    func duplicateComposition(_ id: UUID) {
        guard var c = project.composition(id) else { return }
        c.id = UUID(); c.name += " Copy"
        edit("Duplicate Composition") { $0.compositions.append(c) }
    }

    /// Layers that show the composition go with it.
    func deleteComposition(_ id: UUID) {
        guard id != project.mainCompositionID else { return }
        if trail.contains(id) { openComp(project.mainCompositionID) }
        edit("Delete Composition") { p in
            for i in p.compositions.indices { p.compositions[i].removeLayers(Set(p.compositions[i].layers.filter { if case .composition(let c) = $0.content { return c == id }; return false }.map(\.id))) }
            p.compositions.removeAll { $0.id == id }
        }
    }
}
