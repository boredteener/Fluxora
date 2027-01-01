import SwiftUI
import UIKit
import UniformTypeIdentifiers
import FluxoraCore
import FluxoraRender

/// The project library.
struct HomeScreen: View {
    let app: AppModel
    private enum Sheet: Int, Identifiable { case new, settings, queue, trash; var id: Int { rawValue } }
    enum Order: Int, CaseIterable { case modified, name, length; var title: String { ["Last Edited", "Name", "Length"][rawValue] } }
    @State private var sheet: Sheet?
    @State private var query = ""
    @State private var imports = false
    @AppStorage("projectOrder") private var order = 0

    private var shown: [ProjectSummary] {
        let list = query.isEmpty ? app.projects : app.projects.filter { $0.name.localizedCaseInsensitiveContains(query) }
        switch Order(rawValue: order) ?? .modified {
        case .modified: return list.sorted { $0.modified > $1.modified }
        case .name: return list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .length: return list.sorted { $0.duration > $1.duration }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divide()
            if app.projects.isEmpty { empty } else { search; grid }
        }
        .background(Color.panel.ignoresSafeArea())
        .sheet(item: $sheet) { s in
            switch s {
            case .new: NewProjectSheet(app: app)
            case .settings: SettingsSheet(app: app)
            case .queue: sheetFrame("Exports") { QueueList(app: app) }
            case .trash: sheetFrame("Recently Deleted") { TrashList(app: app) }
            }
        }
        .fileImporter(isPresented: $imports, allowedContentTypes: [.init(filenameExtension: "fluxora") ?? .data, .init(filenameExtension: PresetStore.fileExtension) ?? .data]) { r in if case .success(let u) = r { app.open(file: u) } }
    }

    private func sheetFrame<V: View>(_ title: String, @ViewBuilder _ content: () -> V) -> some View {
        NavigationStack {
            content().frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.panel).navigationTitle(title).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { sheet = nil } } }
        }
    }

    private var header: some View {
        HStack(spacing: 0) {
            Text("Fluxora").font(.system(size: 20, weight: .bold)).foregroundStyle(Color.ink).padding(.leading, 14)
            Spacer()
            if !app.queue.jobs.isEmpty { IconButton(app.queue.hasWork ? "arrow.up.circle.fill" : "arrow.up.circle", "Exports", isOn: app.queue.hasWork) { sheet = .queue }.accessibilityIdentifier("homeQueue") }
            IconButton("square.and.arrow.down", "Open a shared project or preset") { imports = true }.accessibilityIdentifier("importProject")
            IconButton("gearshape", "Settings") { sheet = .settings }.accessibilityIdentifier("settings")
            Button { sheet = .new } label: { Label("New", systemImage: "plus") }.buttonStyle(.primaryPanel).padding(.horizontal, 10).accessibilityIdentifier("newProject")
        }.frame(height: 50)
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 12) {
            Spacer()
            Text("No projects yet").font(.system(size: 17, weight: .semibold)).foregroundStyle(Color.ink)
            Text("Everything you make stays on this device and works without a connection.").font(.ui).foregroundStyle(Color.dim)
            HStack { Button("New Project") { sheet = .new }.buttonStyle(.primaryPanel).accessibilityIdentifier("firstProject"); if !app.trash.isEmpty { Button("Recently Deleted") { sheet = .trash }.buttonStyle(.panel) } }
            Spacer(); Spacer()
        }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var search: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(Color.dim)
                TextField("Search projects", text: $query).font(.ui).autocorrectionDisabled().accessibilityIdentifier("searchProjects")
                if !query.isEmpty { Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Color.faint) }.buttonStyle(.plain).accessibilityLabel("Clear search") }
            }.padding(.horizontal, 8).frame(height: 32).background(Color.track).border(Color.line)
            ChoiceMenu(options: Order.allCases.map { ($0.rawValue, $0.title) }, value: order, name: "Sort by") { order = $0 }
        }.padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 260), spacing: 12)], spacing: 16) { ForEach(shown) { ProjectTile(app: app, project: $0) } }.padding(12)
            if shown.isEmpty { Text("No project is called “\(query)”.").font(.ui).foregroundStyle(Color.dim).padding(24) }
            if !app.trash.isEmpty { Button("Recently Deleted (\(app.trash.count))") { sheet = .trash }.buttonStyle(.panel).padding(.bottom, 24).accessibilityIdentifier("trash") }
        }.accessibilityIdentifier("projects")
    }
}

private struct Thumbnail: View {
    let url: URL?
    let revision: Int
    @State private var image: UIImage?
    var body: some View {
        ZStack {
            Color.track
            if let image { Image(uiImage: image).resizable().aspectRatio(contentMode: .fit) } else { Image(systemName: "film").font(.system(size: 22)).foregroundStyle(Color.faint) }
        }.task(id: "\(url?.path ?? "")\(revision)") {
            guard let url else { image = nil; return }
            // Read from data, because the picture at this path changes over time.
            image = await Task.detached { (try? Data(contentsOf: url)).flatMap(UIImage.init(data:)) }.value
        }
    }
}

private struct ProjectTile: View {
    let app: AppModel
    let project: ProjectSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button { app.open(project.id) } label: {
                Thumbnail(url: project.thumbnail, revision: app.thumbnailRevision).frame(height: 128).frame(maxWidth: .infinity).border(Color.line)
                    .overlay(alignment: .topLeading) { if project.hasRecovery { Text("Unsaved edits").font(.tiny).foregroundStyle(Color.onSignal).padding(.horizontal, 5).padding(.vertical, 2).background(Color.signal).padding(5) } }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("Open \(project.name)").accessibilityIdentifier("project.\(project.name)")
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(project.name).font(.uiBold).foregroundStyle(Color.ink).lineLimit(1)
                    Text("\(project.width)×\(project.height)  \(Say.length(project.duration))  \(Say.ago(project.modified))").font(.smallNumber).foregroundStyle(Color.dim).lineLimit(1).minimumScaleFactor(0.8)
                }
                Spacer(minLength: 0)
                Menu { commands } label: { Image(systemName: "ellipsis").font(.system(size: 14, weight: .medium)).foregroundStyle(Color.ink).frame(width: 34, height: 34).contentShape(Rectangle()) }.accessibilityLabel("\(project.name) commands").accessibilityIdentifier("projectMenu.\(project.name)")
            }
        }.contextMenu { commands }
    }

    @ViewBuilder private var commands: some View {
        Button("Rename", systemImage: "pencil") { Ask.text(title: "Project Name", value: project.name) { app.rename(project.id, to: $0) } }
        Button("Duplicate", systemImage: "plus.square.on.square") { app.duplicate(project.id) }
        Button("Share Project", systemImage: "square.and.arrow.up") { app.share(project.id) { share([$0]) } }
        Button("Delete", systemImage: "trash", role: .destructive) { app.delete(project.id) }
    }
}

private struct TrashList: View {
    let app: AppModel
    var body: some View {
        if app.trash.isEmpty { Hint("Nothing here.") } else {
            ScrollView {
                Text("Projects are removed for good after 30 days. Your photo library is never touched.").font(.small).foregroundStyle(Color.dim).padding(12)
                LazyVStack(spacing: 0) {
                    ForEach(app.trash) { p in
                        HStack(spacing: 10) {
                            Thumbnail(url: p.thumbnail, revision: 0).frame(width: 54, height: 54).border(Color.line)
                            VStack(alignment: .leading, spacing: 2) { Text(p.name).font(.uiBold).foregroundStyle(Color.ink).lineLimit(1); Text(Say.ago(p.modified)).font(.small).foregroundStyle(Color.dim) }
                            Spacer(minLength: 0)
                            Button("Restore") { app.restore(p.id) }.buttonStyle(.panel).accessibilityIdentifier("restore.\(p.name)")
                            IconButton("trash", "Delete for good", size: 13, width: 34) { app.message = Message(title: "Delete “\(p.name)” for good?", text: "The project and its copies of your media are removed. This cannot be undone.", actionTitle: "Delete") { app.deleteForever(p.id) } }
                        }.padding(.horizontal, 12).padding(.vertical, 8)
                        Divide()
                    }
                }
            }
        }
    }
}

// MARK: - New project

private struct NewProjectSheet: View {
    let app: AppModel
    @State private var name = ""
    @State private var width = 1080
    @State private var height = 1920
    @State private var fps = 30.0
    @State private var duration = 10.0
    @State private var background = [0.0, 0, 0, 1]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    Row("Name") { TextField("Untitled", text: $name).font(.ui).multilineTextAlignment(.trailing).foregroundStyle(Color.ink).submitLabel(.done).accessibilityIdentifier("projectName") }
                    Divide()
                    FrameFields(width: $width, height: $height, fps: $fps)
                    Row("Length", help: "The first clips you add set the length again, so this only matters for projects without clips.") { Scrub(name: "Length", value: duration, range: 0.1...36000, step: 0.1, unit: "s") { v, _ in duration = v }.frame(width: 110) }
                    Row("Background") { ColorField(name: "Background", value: background) { v, _ in background = [v[0], v[1], v[2], 1] } }
                }.padding(.vertical, 8)
            }
            .background(Color.panel).navigationTitle("New Project").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Create") { create() }.accessibilityIdentifier("createProject") }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear {
            let d = UserDefaults.standard
            if let p = CompositionPreset.all.first(where: { $0.name == d.string(forKey: Pref.defaultPreset) }) { width = p.width; height = p.height }
            if let f = d.object(forKey: Pref.defaultFPS) as? Double { fps = f }
        }
    }

    private func create() {
        let app = app, values = (name, width, height, fps, duration, background)
        dismiss()
        // The editor replaces this screen, so the sheet has to be on its way out first.
        DispatchQueue.main.async { app.create(name: values.0, width: values.1, height: values.2, fps: values.3, duration: values.4, background: values.5) }
    }
}

// MARK: - Settings

struct SettingsSheet: View {
    let app: AppModel
    @AppStorage(Pref.appearance) private var appearance = 0
    @AppStorage(Pref.defaultPreset) private var preset = CompositionPreset.all[0].name
    @AppStorage(Pref.defaultFPS) private var fps = 30.0
    @AppStorage(Pref.proxies) private var proxies = true
    @AppStorage(Pref.snaps) private var snaps = true
    @AppStorage(Pref.loops) private var loops = true
    @AppStorage(Pref.quality) private var quality = 0
    @State private var sizes: (projects: Int64, exports: Int64)?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    Section2("Appearance", id: "set.look") { Row("Theme") { ChoiceMenu(options: Appearance.allCases.map { ($0.rawValue, $0.title) }, value: appearance, name: "Theme") { appearance = $0 }.accessibilityIdentifier("theme") } }
                    Section2("New Projects", id: "set.new") {
                        Row("Size") { ChoiceMenu(options: CompositionPreset.all.map { ($0.name, $0.name) }, value: preset, name: "Size") { preset = $0 } }
                        Row("Frame rate") { ChoiceMenu(options: CompositionPreset.frameRates.map { ($0, Say.rate($0)) }, value: fps, name: "Frame rate") { fps = $0 } }
                    }
                    Section2("Editing", id: "set.edit") {
                        Row("Preview quality", help: "Auto lowers the preview resolution when a scene is too heavy to play. Exports always use full quality.") { ChoiceMenu(options: PreviewQuality.allCases.map { ($0.rawValue, $0.title) }, value: quality, name: "Preview quality") { quality = $0 } }
                        Row("Preview copies for 4K clips", help: "Makes a small copy of large clips for smooth scrubbing. Exports always use the original.") { Check(isOn: proxies, name: "Preview copies for 4K clips") { proxies = $0 } }
                        Row("Snapping") { Check(isOn: snaps, name: "Snapping") { snaps = $0 } }
                        Row("Loop playback") { Check(isOn: loops, name: "Loop playback") { loops = $0 } }
                    }
                    Section2("Storage", id: "set.store") {
                        Row("Projects and media") { Text(sizes.map { Say.bytes($0.projects) } ?? "…").font(.number).foregroundStyle(Color.ink) }
                        Row("Exported files") {
                            Text(sizes.map { Say.bytes($0.exports) } ?? "…").font(.number).foregroundStyle(Color.ink)
                            Button("Delete All") { deleteExports() }.buttonStyle(.panel).disabled((sizes?.exports ?? 0) == 0 || app.queue.hasWork)
                        }
                    }
                    Section2("Gestures", id: "set.help", open: false) { gestures }
                    Section2("About", id: "set.about", open: false) {
                        Row("Version") { Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "").font(.number).foregroundStyle(Color.ink) }
                        Row("Effects") { Text("\(EffectCatalog.all.count)").font(.number).foregroundStyle(Color.ink) }
                        Text("Projects stay on this device. Fluxora has no account, collects nothing and adds no watermark.").font(.small).foregroundStyle(Color.dim).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 6)
                    }
                }.padding(.bottom, 24)
            }
            .background(Color.panel).navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.accessibilityIdentifier("settingsDone") } }
        }
        .task { await measure() }
    }

    private func measure() async {
        let root = app.store.root, out = RenderQueue.folder
        sizes = await Task.detached(priority: .utility) { (Self.size(root), Self.size(out)) }.value
    }

    private nonisolated static func size(_ folder: URL) -> Int64 {
        var n: Int64 = 0
        let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey])
        while let u = walker?.nextObject() as? URL { n += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return n
    }

    private func deleteExports() {
        app.message = Message(title: "Delete all exported files?", text: "Videos that you saved to Photos or shared are not affected. This cannot be undone.", actionTitle: "Delete") {
            for j in app.queue.jobs { app.queue.remove(j, deletingFile: true) }
            for u in (try? FileManager.default.contentsOfDirectory(at: RenderQueue.folder, includingPropertiesForKeys: nil)) ?? [] { try? FileManager.default.removeItem(at: u) }
            Task { await measure() }
        }
    }

    private static let help: [(String, [(String, String)])] = [
        ("Timeline", [("Drag the ruler", "Move through time"), ("Pinch sideways", "Zoom in time"), ("Pinch up and down", "Make layers taller or flatter"), ("Drag a selected clip", "Move it. Its ends trim it"), ("Hold a layer name, then drag", "Change the layer order"), ("Hold a clip, keyframe or the ruler", "More commands"), ("Tap a clip twice", "Edit its text, open a composition or rename it")]),
        ("Preview", [("Drag a layer", "Move it. Its corners scale it"), ("Two fingers, with a layer selected", "Scale and rotate it"), ("Two fingers, with nothing selected", "Zoom and move the view"), ("Tap twice", "Edit text, or fit the view")]),
        ("Graph", [("Drag a keyframe or handle", "Your finger does not need to cover it"), ("Two fingers", "Zoom time and value separately"), ("Hold, then drag", "Select several keyframes"), ("Tap the curve twice", "Add a keyframe. Beside the curve, fit the view")]),
        ("Numbers", [("Drag a number", "Change it. Move away from it for finer steps"), ("Tap a number", "Type a value, or a sum such as *2 or ++20")]),
    ]

    private var gestures: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Self.help, id: \.0) { group in
                Text(group.0).font(.uiBold).foregroundStyle(Color.ink)
                ForEach(group.1, id: \.0) { g in
                    HStack(alignment: .top, spacing: 10) { Text(g.0).foregroundStyle(Color.ink).frame(maxWidth: .infinity, alignment: .leading); Text(g.1).foregroundStyle(Color.dim).frame(maxWidth: .infinity, alignment: .leading) }.font(.small)
                }
            }
        }.padding(.horizontal, 12).padding(.vertical, 6)
    }
}
