import AVFoundation
import Observation
import SwiftUI
import FluxoraCore
import FluxoraRender

/// Names of saved preferences.
enum Pref {
    static let appearance = "appearance", quality = "previewQuality", loops = "loopPlayback", snaps = "snapping", everyFrame = "playEveryFrame"
    static let proxies = "makeProxies", favourites = "favouriteEffects", recents = "recentEffects", hints = "showHints", defaultFPS = "defaultFPS", defaultPreset = "defaultPreset"
    static let headerWidth = "headerWidth", rowHeight = "rowHeight", panelShare = "panelShare"
}

struct Message: Identifiable {
    let id = UUID()
    var title: String
    var text: String
    var actionTitle: String?
    var action: (() -> Void)?
}

/// The project library and everything that outlives a single project.
@MainActor @Observable final class AppModel {
    let store: ProjectStore
    let presets: PresetStore
    let queue: RenderQueue
    let gpu: GPU?
    var projects: [ProjectSummary] = []
    var trash: [ProjectSummary] = []
    var presetList: [Preset] = []
    var editor: EditorModel?
    var message: Message?
    var busy: String?
    /// Bumped when a thumbnail file changes, so pictures reload.
    var thumbnailRevision = 0

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var root = base.appendingPathComponent("Fluxora")
        // Interface tests start from an empty library without touching the real one.
        if ProcessInfo.processInfo.arguments.contains("-uitest-clean") {
            root = base.appendingPathComponent("FluxoraTest")
            try? FileManager.default.removeItem(at: root)
        } else if ProcessInfo.processInfo.arguments.contains("-uitest") { root = base.appendingPathComponent("FluxoraTest") }
        do {
            store = try ProjectStore(root: root)
            presets = try PresetStore(folder: store.presets)
        } catch { fatalError("Storage is not available: \(error)") }
        gpu = GPU.shared
        queue = RenderQueue(store: store)
        store.purgeTrash()
        reload()
        presetList = presets.list()
        if gpu == nil { message = Message(title: "This device cannot run Fluxora", text: "Fluxora needs a GPU that supports Metal.") }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
    }

    func reload() { projects = store.list(); trash = store.listTrash() }
    func reloadPresets() { presetList = presets.list() }

    func attempt(_ title: String, _ body: () throws -> Void) {
        do { try body() } catch { message = Message(title: title, text: error.localizedDescription) }
    }

    // MARK: Projects

    func create(name: String, width: Int, height: Int, fps: Double, duration: Double, background: [Double]) {
        var c = Composition(name: "Main", width: width, height: height, fps: fps, duration: duration)
        c.background = background
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let p = Project(name: store.uniqueName(clean.isEmpty ? "Untitled" : clean), composition: c)
        attempt("The project could not be created") {
            try store.create(p)
            reload()
            open(p.id)
        }
    }

    func open(_ id: UUID) {
        guard let gpu else { return }
        attempt("The project could not be opened") {
            let loaded = try store.load(id)
            let e = EditorModel(app: self, gpu: gpu, project: loaded.project)
            if loaded.wasRecovered { e.notice = Notice(text: "Unsaved edits from your last session were restored.", canDiscard: true) }
            else if loaded.usedBackup { e.notice = Notice(text: "The last save was damaged, so the save before it was opened.", canDiscard: false) }
            editor = e
        }
    }

    func close() {
        editor?.finish()
        editor = nil
        reload()
    }

    func rename(_ id: UUID, to name: String) { attempt("The project could not be renamed") { try store.rename(id, to: name); reload() } }
    func duplicate(_ id: UUID) { attempt("The project could not be duplicated") { try store.duplicate(id); reload() } }
    func delete(_ id: UUID) { attempt("The project could not be deleted") { try store.delete(id); reload() } }
    func restore(_ id: UUID) { attempt("The project could not be restored") { try store.restore(id); reload() } }
    func deleteForever(_ id: UUID) { attempt("The project could not be deleted") { try store.deletePermanently(id); reload() } }

    /// Packs a project with its media into one file for sharing.
    func share(_ id: UUID, done: @escaping (URL) -> Void) {
        guard let s = projects.first(where: { $0.id == id }) else { return }
        busy = "Packing \(s.name)"
        let store = store, file = FileManager.default.temporaryDirectory.appendingPathComponent(Self.fileName(s.name) + ".fluxora")
        Task.detached {
            let r = Result { try? FileManager.default.removeItem(at: file); try store.export(id, to: file) }
            await MainActor.run {
                self.busy = nil
                switch r {
                case .success: done(file)
                case .failure(let e): self.message = Message(title: "The project could not be shared", text: e.localizedDescription)
                }
            }
        }
    }

    static func fileName(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let t = s.components(separatedBy: bad).joined(separator: "-").trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? "Fluxora" : String(t.prefix(80))
    }

    // MARK: Opening files

    /// Projects and presets that arrive from other apps.
    func open(file url: URL) {
        let secured = url.startAccessingSecurityScopedResource()
        if url.pathExtension.lowercased() == PresetStore.fileExtension {
            defer { if secured { url.stopAccessingSecurityScopedResource() } }
            attempt("The preset could not be imported") {
                let p = try presets.importPreset(url)
                reloadPresets()
                message = Message(title: "Preset added", text: "\(p.name) is now in your presets.")
            }
            return
        }
        busy = "Opening \(url.lastPathComponent)"
        let store = store
        Task.detached {
            let r = Result { try store.importProject(url) }
            if secured { url.stopAccessingSecurityScopedResource() }
            await MainActor.run {
                self.busy = nil
                self.reload()
                switch r {
                case .success(let p): if self.editor == nil { self.open(p.id) } else { self.message = Message(title: "Project added", text: "\(p.name) is in your library.") }
                case .failure(let e): self.message = Message(title: "The file could not be opened", text: e.localizedDescription)
                }
            }
        }
    }

    // MARK: Presets

    func save(_ preset: Preset) {
        attempt("The preset could not be saved") { try presets.save(preset); reloadPresets() }
    }
    func deletePreset(_ id: UUID) { attempt("The preset could not be deleted") { try presets.delete(id); reloadPresets() } }

    // MARK: App state

    func enteredBackground() { editor?.suspend(); queue.suspend() }
    func becameActive() { editor?.resume(); queue.resume() }
    func memoryWarning() { editor?.preview.releaseMemory() }
}

struct Notice: Equatable {
    var text: String
    var canDiscard = false
}
