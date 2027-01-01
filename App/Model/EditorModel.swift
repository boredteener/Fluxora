import Observation
import SwiftUI
import UIKit
import FluxoraCore
@preconcurrency import FluxoraRender

struct KeyRef: Hashable {
    var layer: UUID
    var prop: String
    var key: UUID
}

/// What a finger does on the preview.
enum CanvasTool: Hashable {
    case select, hand, pen
    /// Picking a spot or a surface to follow.
    case trackPoint, trackRegion
}

/// Which shape the pen and the point handles edit.
enum PathTarget: Hashable {
    case mask(UUID), shape(UUID), text
}

enum PanelTab: String, CaseIterable, Identifiable {
    case layer, effects, graph, media, time, audio
    var id: String { rawValue }
    var title: String { ["layer": "Layer", "effects": "Effects", "graph": "Graph", "media": "Media", "time": "FlowMotion", "audio": "Audio"][rawValue]! }
    var icon: String { ["layer": "slider.horizontal.3", "effects": "fx", "graph": "point.topleft.down.to.point.bottomright.curvepath", "media": "photo.on.rectangle", "time": "speedometer", "audio": "waveform"][rawValue]! }
}

/// The time while playing. Kept apart from the editor so that only the clock and the playhead redraw on every frame.
@MainActor @Observable final class PlayClock {
    var now = 0.0
}

/// Something that takes a while and can be stopped.
@MainActor @Observable final class LongTask: Identifiable {
    let id = UUID()
    let title: String
    var progress = 0.0
    @ObservationIgnored private let flag = Flag()
    init(_ title: String) { self.title = title }
    func cancel() { flag.set() }
    nonisolated var isCancelled: Bool { flag.isSet }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock(); private var on = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return on }
        func set() { lock.lock(); on = true; lock.unlock() }
    }
}

struct TextEntry: Identifiable {
    let id = UUID()
    var title: String
    var value: String
    /// Text layers may have several lines, names only one.
    var hasLines = false
    var commit: (String) -> Void
}

/// One open project: its contents, what is selected, and every command that changes it.
@MainActor @Observable final class EditorModel {
    @ObservationIgnored let app: AppModel
    @ObservationIgnored let preview: PreviewEngine
    let clock = PlayClock()

    private(set) var project: Project
    private(set) var history = History()
    /// Counts changes. Views that draw by hand watch this instead of comparing projects.
    private(set) var revision = 0

    /// Compositions opened on the way to the current one.
    private(set) var trail: [UUID]
    var compID: UUID { trail.last! }

    var selection: Set<UUID> = [] { didSet { if selection != oldValue { selectionChanged() } } }
    /// The layer whose controls are shown. Always part of the selection.
    private(set) var primaryID: UUID?
    var keys: Set<KeyRef> = []
    var isMultiSelecting = false
    /// Layers whose animated properties are listed in the timeline.
    var expanded: Set<UUID> = []
    /// Property shown in the graph editor.
    var graphProp: String?

    /// The moment being edited. Stands still while playing.
    private(set) var time = 0.0
    private(set) var isPlaying = false
    private(set) var filling: Double?

    var tab: PanelTab? = .layer
    var tool = CanvasTool.select
    var pathTarget: PathTarget?
    /// Point of the edited path that was tapped last.
    var pickedVertex: Int?
    /// When on, the two handles of a point move on their own.
    var breaksHandles = false
    /// Effect whose positions can be dragged on the preview.
    var activeEffect: UUID?
    var showsHandles = true
    var showsGuides = false
    var showsTransparency = false { didSet { refreshScene() } }
    var showsEffectBrowser = false
    var notice: Notice?
    var problem: String?
    /// Property whose expression is being written.
    var expression: PropRef?
    var text: TextEntry?
    var tasks: [LongTask] = []
    var toast: String?
    @ObservationIgnored private var toastToken = 0

    /// Pixels the preview covers on screen, set by the canvas.
    @ObservationIgnored var canvasPixels: Double = 600 { didSet { if abs(canvasPixels - oldValue) > 8 { refreshScene() } } }
    @ObservationIgnored private var slowSteps = 0
    @ObservationIgnored private var saveWork: DispatchWorkItem?
    @ObservationIgnored private let saveQueue = DispatchQueue(label: "fluxora.autosave", qos: .utility)
    @ObservationIgnored private let engine = ExpressionEngine()
    @ObservationIgnored private var evaluatorCache: (revision: Int, comp: UUID, value: Evaluator)?
    @ObservationIgnored private var gestureCount = 0
    /// Views that draw by hand and need to follow the playhead.
    @ObservationIgnored var timeListeners: [ObjectIdentifier: (Double) -> Void] = [:]
    @ObservationIgnored var frameListeners: [ObjectIdentifier: () -> Void] = [:]
    var trackDraft = TrackDraft()
    /// Beats found so far, by asset.
    var beats: [UUID: BeatAnalysis] = [:]

    init(app: AppModel, gpu: GPU, project: Project) {
        self.app = app
        self.project = project
        trail = [project.mainCompositionID]
        preview = PreviewEngine(gpu: gpu, project: project, comp: project.mainCompositionID, mediaFolder: app.store.media(project.id))
        preview.onTime = { [weak self] t in self?.playingTime(t) }
        preview.onStop = { [weak self] t in self?.stopped(at: t) }
        preview.onProblem = { [weak self] p in self?.problem = p }
        preview.onFrames = { [weak self] in self?.framesChanged() }
        preview.onSlow = { [weak self] factor in self?.tooSlow(factor) }
        preview.player.onInterruption = { [weak self] in self?.pause() }
        let mixer = preview.mixer, comp = project.mainCompositionID
        DispatchQueue.global(qos: .utility).async { mixer.prepare(comp) }
        refreshScene()
        preview.show(0)
    }

    // MARK: Reading

    var mediaFolder: URL { app.store.media(project.id) }
    var comp: Composition { project.composition(compID) ?? project.mainComposition }
    var primary: Layer? { comp.layer(primaryID) }
    var selected: [Layer] { comp.layers.filter { selection.contains($0.id) } }

    /// Reads animated values at any time. Rebuilt only after changes.
    var evaluator: Evaluator {
        if let c = evaluatorCache, c.revision == revision, c.comp == compID { return c.value }
        let e = Evaluator(project: project, comp: comp, engine: engine)
        let mixer = preview.mixer, id = compID
        e.audioAmplitude = { layer, t in mixer.amplitude(at: t, comp: id, layer: layer) }
        evaluatorCache = (revision, compID, e)
        return e
    }

    func expressionError(_ source: String?) -> String? { source.flatMap { engine.errors[$0] } }
    func value(_ ref: PropRef, _ layer: Layer) -> [Double] { ref.get(layer).map { evaluator.value($0, layer, at: time) } ?? [] }

    // MARK: Changing

    /// A name for one drag, so everything it does becomes a single undo step.
    func newGesture(_ name: String = "drag") -> String { gestureCount += 1; return "\(name)-\(gestureCount)" }

    func edit(_ name: String, gesture: String? = nil, _ change: (inout Project) -> Void) {
        var p = project
        change(&p)
        guard p != project else { return }
        history.record(project, name: name, gesture: gesture)
        p.modified = Date()
        project = p
        changed()
    }
    func editComp(_ name: String, gesture: String? = nil, _ change: (inout Composition) -> Void) {
        let id = compID
        edit(name, gesture: gesture) { $0.update(id, change) }
    }
    func editLayer(_ id: UUID?, _ name: String, gesture: String? = nil, _ change: (inout Layer) -> Void) {
        guard let id else { return }
        let comp = compID
        edit(name, gesture: gesture) { $0.updateLayer(id, in: comp, change) }
    }
    /// Changes every selected layer.
    func editSelected(_ name: String, gesture: String? = nil, _ change: (inout Layer) -> Void) {
        let ids = selection
        editComp(name, gesture: gesture) { c in for i in c.layers.indices where ids.contains(c.layers[i].id) { change(&c.layers[i]) } }
    }
    func endGesture() { history.endGesture() }

    func undo() { if let p = history.undo(project) { project = p; restored() } }
    func redo() { if let p = history.redo(project) { project = p; restored() } }
    private func restored() {
        trail = trail.filter { project.composition($0) != nil }
        if trail.isEmpty { trail = [project.mainCompositionID] }
        changed()
    }

    private func changed() {
        revision += 1
        let ids = Set(comp.layers.map(\.id))
        if !selection.isSubset(of: ids) { selection = selection.intersection(ids) }
        if let p = primaryID, !ids.contains(p) { primaryID = selection.first }
        if !keys.isEmpty { keys = keys.filter { k in comp.layer(k.layer).flatMap { PropIndex.find(k.prop, in: $0)?.get($0) }?.keyframes.contains { $0.id == k.key } ?? false } }
        checkPathTarget()
        if time > comp.duration { time = max(0, comp.time(ofFrame: comp.frameCount - 1)) }
        preview.update(project: project)
        if !isPlaying { preview.show(time) }
        scheduleSave()
    }

    private func checkPathTarget() {
        guard let target = pathTarget else { return }
        if primary.flatMap({ pathRef(target)?.path?.get($0) }) == nil { pathTarget = nil; if tool == .pen { tool = .select } }
    }

    private func selectionChanged() {
        if let p = primaryID, selection.contains(p) { return }
        primaryID = comp.layers.first { selection.contains($0.id) }?.id
        pathTarget = nil
        activeEffect = nil
        keys = keys.filter { selection.contains($0.layer) }
        if tool == .pen || tool == .trackPoint || tool == .trackRegion { tool = .select }
        if let p = primary, let g = graphProp, PropIndex.find(g, in: p) == nil { graphProp = nil }
    }

    func select(_ id: UUID?, adding: Bool = false) {
        guard let id else { selection = []; primaryID = nil; keys = []; return }
        if adding {
            if selection.contains(id), selection.count > 1 { selection.remove(id) } else { selection.insert(id); primaryID = id }
        } else { selection = [id]; primaryID = id }
    }

    // MARK: Saving

    private func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let p = self.project, store = self.app.store
            self.saveQueue.async { try? store.autosave(p) }
        }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    /// Writes the project for good. The autosave it replaces is removed.
    func save() {
        saveWork?.cancel(); saveWork = nil
        let p = project, store = app.store
        let error = saveQueue.sync { () -> Error? in do { try store.save(p); return nil } catch { return error } }
        if let error { app.message = Message(title: "The project could not be saved", text: error.localizedDescription) }
    }

    /// Throws away recovered edits and goes back to the last real save.
    func discardRecovered() {
        let file = app.store.directory(project.id).appendingPathComponent("autosave.json"), id = project.id
        try? FileManager.default.removeItem(at: file)
        guard let old = try? app.store.load(id).project else { return }
        edit("Discard Recovered Edits") { $0 = old }
        notice = nil
    }

    /// Deletes media that nothing uses any more. Undo steps could still need it, so they are forgotten too.
    func removeUnusedMedia() {
        var p = project
        let before = p.assets.count, freed = app.store.removeUnusedMedia(&p)
        history = History()
        project = p
        changed()
        save()
        say(before == p.assets.count && freed == 0 ? "Everything in this project is in use" : "\(before - p.assets.count) files removed, \(Say.bytes(freed)) freed")
    }

    func finish() {
        pause()
        tasks.forEach { $0.cancel() }
        save()
        saveThumbnail()
        preview.onTime = nil; preview.onStop = nil
    }

    private func saveThumbnail() {
        let c = project.mainComposition, url = app.store.thumbnail(project.id), app = app
        let at = min(max(c.id == compID ? time : 0, 0), c.duration * 0.98)
        preview.snapshot(c.id, at: at, scale: min(1, 480 / Double(max(c.width, c.height))), isFinal: false) { r in
            if case .success(let image) = r, let data = UIImage(cgImage: image).jpegData(compressionQuality: 0.8) { try? data.write(to: url, options: .atomic); app.thumbnailRevision += 1; app.reload() }
        }
    }

    func suspend() { pause(); save(); preview.pause() }
    func resume() { preview.resume(); preview.show(time) }

    // MARK: Preview

    var quality: PreviewQuality { PreviewQuality(rawValue: UserDefaults.standard.integer(forKey: Pref.quality)) ?? .auto }

    /// Works out how large preview frames need to be. Steps are coarse so small layout changes keep finished frames.
    func refreshScene() {
        let c = comp, longest = Double(max(c.width, c.height))
        var s = min(canvasPixels / longest, 1) * quality.factor
        if quality == .auto { s *= pow(0.72, Double(slowSteps)) }
        switch ProcessInfo.processInfo.thermalState {
        case .serious: s = min(s, 540 / Double(min(c.width, c.height)))
        case .critical: s = min(s, 360 / Double(min(c.width, c.height)))
        default: break
        }
        s = max((s * 24).rounded(.up) / 24, 1.0 / 24)
        preview.update(scene: .init(comp: c.id, scale: min(s, 1), transparent: showsTransparency, fast: quality == .auto && slowSteps > 1))
        if !isPlaying { preview.show(time) }
    }
    func qualityChanged() { slowSteps = 0; refreshScene() }

    private func tooSlow(_ factor: Double) {
        guard quality == .auto, slowSteps < 4 else { return }
        slowSteps += factor > 2 ? 2 : 1
        refreshScene()
    }

    private func framesChanged() {
        if filling != nil {
            let s = preview.fillState
            filling = Double(s.done) / Double(max(s.total, 1))
            if s.done == s.total || s.isFull { filling = nil; startPlaying() }
        }
        frameListeners.values.forEach { $0() }
    }

    // MARK: Time

    func seek(_ t: Double, snap: Bool = true) {
        if isPlaying { pause() }
        let c = comp, last = c.time(ofFrame: c.frameCount - 1)
        time = min(max(snap ? c.snapped(t) : t, 0), last)
        clock.now = time
        preview.show(time)
        timeListeners.values.forEach { $0(time) }
    }
    func step(_ frames: Int) { let c = comp; seek(c.time(ofFrame: c.frame(at: time) + frames)) }

    var loops: Bool { UserDefaults.standard.object(forKey: Pref.loops) as? Bool ?? true }

    func togglePlay() {
        if isPlaying { pause(); return }
        if filling != nil { filling = nil; preview.stopFilling(); return }
        if UserDefaults.standard.bool(forKey: Pref.everyFrame) {
            let s = preview.fillState
            filling = 0
            preview.fill(comp.playRange, from: time)
            if s.total > 0, s.done == s.total { framesChanged() }
            return
        }
        startPlaying()
    }

    private func startPlaying() {
        let part = comp.playRange
        var from = time
        if from >= part.upperBound - comp.frameDuration * 1.5 || from < part.lowerBound { from = part.lowerBound }
        slowSteps = max(0, slowSteps - 1)
        refreshScene()
        isPlaying = true
        preview.play(from: from, in: part, loops: loops)
    }

    func pause() { if isPlaying { preview.stop() } }

    private func playingTime(_ t: Double) {
        clock.now = t
        timeListeners.values.forEach { $0(t) }
    }
    private func stopped(at t: Double) {
        guard isPlaying else { return }
        isPlaying = false
        let c = comp
        time = min(max(c.time(ofFrame: c.frame(at: t)), 0), c.time(ofFrame: c.frameCount - 1))
        clock.now = time
        preview.show(time)
        timeListeners.values.forEach { $0(time) }
    }

    /// Goes to the next or previous keyframe, marker or edit point.
    func jump(_ forward: Bool) {
        let c = comp
        var points = Set<Double>([0, c.time(ofFrame: c.frameCount - 1)])
        c.markers.forEach { points.insert($0.time) }
        for l in selection.isEmpty ? c.layers : selected {
            points.insert(l.inPoint); points.insert(l.outPoint)
            for g in PropIndex.animated(l) { for r in g.refs { r.get(l)?.keyframes.forEach { points.insert($0.time + l.startTime) } } }
        }
        let sorted = points.sorted(), e = c.frameDuration / 2
        if let t = forward ? sorted.first(where: { $0 > time + e }) : sorted.last(where: { $0 < time - e }) { seek(t) }
    }

    // MARK: Compositions

    func openComp(_ id: UUID) {
        guard project.composition(id) != nil, id != compID else { return }
        pause()
        if let i = trail.firstIndex(of: id) { trail = Array(trail[...i]) } else { trail.append(id) }
        selection = []; primaryID = nil; keys = []; expanded = []; graphProp = nil; pathTarget = nil
        time = min(time, comp.duration)
        revision += 1
        let mixer = preview.mixer
        DispatchQueue.global(qos: .utility).async { mixer.prepare(id) }
        refreshScene()
        seek(time)
    }

    // MARK: Messages

    func say(_ s: String) {
        toastToken += 1
        let mine = toastToken
        toast = s
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in if self?.toastToken == mine { self?.toast = nil } }
    }

    /// Runs work away from the main thread with a visible, stoppable progress entry.
    func run<T>(_ title: String, _ work: @escaping (LongTask) throws -> T, done: @escaping (T) -> Void) {
        let task = LongTask(title)
        tasks.append(task)
        let thread = Thread {
            let r = Result { try work(task) }
            Task { @MainActor in
                self.tasks.removeAll { $0.id == task.id }
                switch r {
                case .success(let v): if !task.isCancelled { done(v) }
                case .failure(ExportError.cancelled): break
                case .failure(let e): if !task.isCancelled { self.app.message = Message(title: title + " failed", text: e.localizedDescription) }
                }
            }
        }
        thread.stackSize = 4 << 20
        thread.qualityOfService = .userInitiated
        thread.start()
    }
}

extension LongTask {
    /// Callable from any thread. False once the user has stopped it.
    nonisolated func report(_ p: Double) -> Bool {
        Task { @MainActor in self.progress = p }
        return !isCancelled
    }
}

/// A tracking area being placed on the preview, in layer pixels.
struct TrackDraft: Equatable {
    /// Layer that receives the movement. Nil makes a new null.
    var target: UUID?
    var point = Vec2(0, 0)
    var pattern = 40.0
    var search = 90.0
    var corners: [Vec2] = []
}
