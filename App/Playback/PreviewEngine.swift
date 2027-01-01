import Foundation
import QuartzCore
import UIKit
import FluxoraCore
import FluxoraRender

/// How sharp the preview is while editing. Exports are never affected.
enum PreviewQuality: Int, CaseIterable, Identifiable {
    case auto, full, half, third, quarter
    var id: Int { rawValue }
    var title: String { ["Auto", "Full", "Half", "Third", "Quarter"][rawValue] }
    var factor: Double { [1, 1, 0.5, 1.0 / 3, 0.25][rawValue] }
}

/// Renders preview frames on its own thread, keeps finished ones in memory and shows them in time with the sound.
///
/// Everything the render thread shares with the main thread is guarded by `lock`.
final class PreviewEngine: @unchecked Sendable {
    /// What is being rendered. A new value makes every finished frame out of date.
    struct Scene: Equatable {
        var comp: UUID
        var scale: Double
        var transparent: Bool
        var fast: Bool
    }

    private let gpu: GPU
    private let renderer: Renderer
    private let presenter: FramePresenter
    private let queue = DispatchQueue(label: "fluxora.preview", qos: .userInteractive)
    private let lock = NSLock()
    let mixer: AudioMixer
    let player = AudioPlayer()

    // Shared state.
    private var project: Project
    private var scene: Scene
    private var generation = 0
    private var frames: [Int: PreviewFrame] = [:]
    private var bytes = 0
    private var limit: Int
    private var still: Double?
    private var isWorking = false
    private var isPaused = false
    private var playhead = 0
    private var isPlaying = false
    private var range: ClosedRange<Int> = 0...0
    private var isFilling = false
    private var recent: [Double] = []
    private var lastProblem: String?

    // Main thread only.
    private var link: CADisplayLink?
    private var shown = -1
    private var fallbackStart: (time: Double, at: CFTimeInterval)?
    private var part: ClosedRange<Double> = 0...1
    private var loops = true
    private var isMovingToEnd = false
    weak var layer: CAMetalLayer? { didSet { if let layer { presenter.prepare(layer); shown = -1; showStill() } } }
    /// Called with the time on every display refresh while playing.
    var onTime: ((Double) -> Void)?
    var onStop: ((Double) -> Void)?
    var onProblem: ((String?) -> Void)?
    /// Finished frames changed. The timeline draws them as a line under the ruler.
    var onFrames: (() -> Void)?
    /// Rendering cannot keep up. Asked for at most once a second.
    var onSlow: ((Double) -> Void)?
    private var lastSlow: CFTimeInterval = 0

    init(gpu: GPU, project: Project, comp: UUID, mediaFolder: URL) {
        self.gpu = gpu; self.project = project
        renderer = Renderer(gpu: gpu, project: project, mediaFolder: mediaFolder)
        presenter = FramePresenter(gpu: gpu)
        mixer = AudioMixer(project: project, mediaFolder: mediaFolder)
        scene = Scene(comp: comp, scale: 0.5, transparent: false, fast: false)
        let memory = Double(ProcessInfo.processInfo.physicalMemory)
        limit = Int(min(max(memory * 0.09, 160_000_000), 900_000_000))
        renderer.audio = mixer
    }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    // MARK: Changes

    /// Replaces the project. Finished frames are dropped because any of them could look different now.
    func update(project: Project) {
        mixer.project = project
        locked { self.project = project; generation += 1; clear() }
        wake()
    }

    func update(scene new: Scene) {
        let changed = locked { () -> Bool in guard new != scene else { return false }; scene = new; generation += 1; clear(); return true }
        if changed { wake() }
    }

    private func clear() { frames.removeAll(); bytes = 0; recent.removeAll() }

    var cachedFrames: Set<Int> { locked { Set(frames.keys) } }
    var averageCost: Double? { locked { recent.count < 4 ? nil : recent.reduce(0, +) / Double(recent.count) } }

    private func fps() -> Double { project.composition(scene.comp)?.fps ?? 30 }

    // MARK: Single frames

    /// Shows the frame at a time. Quick successive calls skip straight to the last one.
    func show(_ time: Double) {
        let ready = locked { () -> PreviewFrame? in
            still = time
            return frames[Int((time * fps() + 1e-4).rounded(.down))]
        }
        if let ready { present(ready) }
        wake()
    }

    private func showStill() { if let t = locked({ still }) { show(t) } }

    private func present(_ f: PreviewFrame) { if let layer, layer.bounds.width > 0 { presenter.present(f, on: layer) } }

    // MARK: Playing

    func play(from time: Double, in part: ClosedRange<Double>, loops: Bool) {
        self.part = part; self.loops = loops
        locked {
            let f = fps()
            range = Int((part.lowerBound * f).rounded())...max(Int((part.lowerBound * f).rounded()), Int((part.upperBound * f).rounded()) - 1)
            playhead = min(max(Int((time * f + 1e-4).rounded(.down)), range.lowerBound), range.upperBound)
            isPlaying = true; isFilling = false; still = nil; recent.removeAll()
        }
        shown = -1
        do { try player.play(mixer, comp: locked { scene.comp }, from: time, in: part, loops: loops); fallbackStart = nil }
        catch { fallbackStart = (time, CACurrentMediaTime()) }
        if link == nil {
            let l = CADisplayLink(target: self, selector: #selector(tick))
            l.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 60)
            l.add(to: .main, forMode: .common)
            link = l
        }
        wake()
    }

    func stop() {
        guard link != nil else { return }
        let t = clock()?.time
        link?.invalidate(); link = nil
        player.stop()
        player.rest()
        locked { isPlaying = false }
        if let t { onStop?(t) }
    }

    private func clock() -> (time: Double, ended: Bool)? {
        if let s = fallbackStart {
            let t = s.time + CACurrentMediaTime() - s.at, length = part.upperBound - part.lowerBound
            if loops { return (part.lowerBound + (t - part.lowerBound).truncatingRemainder(dividingBy: length), false) }
            return (min(t, part.upperBound), t >= part.upperBound)
        }
        return player.position
    }

    @objc private func tick() {
        guard let now = clock() else { stop(); return }
        if now.ended { stop(); return }
        let (frame, best) = locked { () -> (Int, PreviewFrame?) in
            let n = min(max(Int((now.time * fps() + 1e-4).rounded(.down)), range.lowerBound), range.upperBound)
            playhead = n
            // A slightly older frame is better than a frozen picture.
            for back in 0..<max(4, Int(fps() / 3)) { if let f = frames[n - back] { return (n - back, f) } }
            return (n, nil)
        }
        if let best, frame != shown { shown = frame; present(best) }
        onTime?(now.time)
        wake()
        if let cost = averageCost, CACurrentMediaTime() - lastSlow > 1 {
            let budget = 1 / locked { fps() }
            if cost > budget * 1.02 { lastSlow = CACurrentMediaTime(); onSlow?(cost / budget) }
        }
    }

    // MARK: Filling ahead

    /// Renders the whole range before playing, so every frame shows. Reports progress on the main queue.
    func fill(_ part: ClosedRange<Double>, from time: Double) {
        locked {
            let f = fps()
            range = Int((part.lowerBound * f).rounded())...max(Int((part.lowerBound * f).rounded()), Int((part.upperBound * f).rounded()) - 1)
            playhead = min(max(Int((time * f + 1e-4).rounded(.down)), range.lowerBound), range.upperBound)
            isFilling = true
        }
        wake()
    }
    func stopFilling() { locked { isFilling = false } }

    /// Share of the current range that is ready, and whether more frames would fit in memory.
    var fillState: (done: Int, total: Int, isFull: Bool) {
        locked { (range.reduce(0) { $0 + (frames[$1] == nil ? 0 : 1) }, range.count, !frames.isEmpty && bytes + bytes / max(frames.count, 1) > limit) }
    }

    // MARK: Render thread

    private func wake() {
        let start = locked { () -> Bool in guard !isWorking, !isPaused else { return false }; isWorking = true; return true }
        if start { queue.async { [weak self] in self?.work() } }
    }

    /// The next frame worth rendering: a requested still first, then whatever plays soonest.
    private func next() -> (time: Double, index: Int, isStill: Bool)? {
        let f = fps()
        if let t = still {
            let i = Int((t * f + 1e-4).rounded(.down))
            if frames[i] == nil { return (t, i, true) }
            still = nil
        }
        if isPlaying {
            let cost = recent.isEmpty ? 0 : recent.reduce(0, +) / Double(recent.count)
            let lead = Int((cost * f).rounded(.up)), depth = min(range.count, max(8, Int(f / 2)))
            for k in lead..<(lead + depth) {
                let i = range.lowerBound + (playhead - range.lowerBound + k) % range.count
                if frames[i] == nil { return (Double(i) / f, i, false) }
            }
            return nil
        }
        if isFilling {
            for k in 0..<range.count {
                let i = range.lowerBound + (playhead - range.lowerBound + k) % range.count
                if frames[i] == nil {
                    if !frames.isEmpty, bytes + bytes / frames.count > limit { isFilling = false; return nil }
                    return (Double(i) / f, i, false)
                }
            }
            isFilling = false
        }
        return nil
    }

    private func work() {
        while true {
            lock.lock()
            guard !isPaused, let job = next() else { isWorking = false; lock.unlock(); DispatchQueue.main.async { self.onFrames?() }; return }
            let mine = generation, s = scene, p = project, playing = isPlaying
            lock.unlock()

            let begin = CACurrentMediaTime()
            var made: PreviewFrame?, problem: String?
            autoreleasepool {
                if renderer.project != p { renderer.project = p }
                var settings = RenderSettings.preview(scale: s.scale)
                if s.fast { settings.flowQuality = 0; settings.blurQuality = 0.5 }
                renderer.settings = settings
                do {
                    made = try renderer.previewFrame(s.comp, at: job.time, transparent: s.transparent)
                    problem = renderer.problems.first
                } catch { problem = error.localizedDescription }
            }
            let cost = CACurrentMediaTime() - begin

            lock.lock()
            let valid = mine == generation
            if valid {
                if let made {
                    if let old = frames[job.index] { bytes -= old.bytes }
                    frames[job.index] = made; bytes += made.bytes
                    makeRoom(near: job.index)
                    if playing { recent.append(cost); if recent.count > 12 { recent.removeFirst() } }
                }
                if job.isStill, still == job.time { still = nil }
            }
            // A frame that cannot be made must not be tried again and again.
            let failed = made == nil
            if failed { still = nil; isFilling = false }
            let changed = problem != lastProblem
            lastProblem = problem
            lock.unlock()

            let picture = made
            DispatchQueue.main.async {
                if job.isStill, valid, let picture, self.link == nil { self.present(picture) }
                if changed { self.onProblem?(problem) }
                if job.index % 6 == 0 { self.onFrames?() }
            }
            if failed, playing { Thread.sleep(forTimeInterval: 0.05) }
        }
    }

    /// Drops the frames that will be needed last.
    private func makeRoom(near index: Int) {
        guard bytes > limit else { return }
        let start = isPlaying || isFilling ? playhead : index, n = max(range.count, 1)
        func wait(_ i: Int) -> Int { range.contains(i) ? ((i - start) % n + n) % n : Int.max - abs(i - start) }
        for i in frames.keys.sorted(by: { wait($0) > wait($1) }) where bytes > limit && i != index {
            if let f = frames.removeValue(forKey: i) { bytes -= f.bytes }
        }
    }

    // MARK: Memory and background

    func releaseMemory() {
        locked { clear(); limit = max(limit / 2, 60_000_000) }
        queue.async { [renderer] in renderer.releaseMemory() }
    }

    /// The system ends apps that use the GPU while they are not on screen.
    func pause() { stop(); locked { isPaused = true }; queue.sync {} }
    func resume() { locked { isPaused = false }; shown = -1; wake() }

    /// Runs a job that needs its own renderer on the render thread, so two never compete for the GPU.
    func snapshot(_ comp: UUID, at time: Double, scale: Double, isFinal: Bool, keepsAlpha: Bool = false, done: @escaping (Result<CGImage, Error>) -> Void) {
        let p = locked { project }
        queue.async { [renderer] in
            renderer.project = p
            renderer.settings = isFinal ? .final(scale: scale) : .preview(scale: scale)
            let r = Result { try renderer.image(comp, at: time, keepsAlpha: keepsAlpha) }
            DispatchQueue.main.async { done(r) }
        }
    }
}
