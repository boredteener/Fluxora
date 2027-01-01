import Observation
import Photos
import SwiftUI
import UIKit
import FluxoraCore
import FluxoraRender

/// Exports waiting, running and finished. One runs at a time, because two would only slow each other down.
@MainActor @Observable final class RenderQueue {
    enum State: Equatable { case waiting, running, paused, finished, failed(String), cancelled }

    @MainActor @Observable final class Job: Identifiable {
        let id = UUID()
        let name: String
        let project: Project
        let compID: UUID
        let settings: ExportSettings
        let output: URL
        var state = State.waiting
        var progress = 0.0
        var frame = 0
        var total = 0
        var isJoining = false
        var picture: UIImage?
        var started: Date?
        var finished: Date?
        var savedToPhotos = false
        @ObservationIgnored fileprivate var exporter: Exporter?

        init(name: String, project: Project, compID: UUID, settings: ExportSettings, output: URL) { self.name = name; self.project = project; self.compID = compID; self.settings = settings; self.output = output }

        var isActive: Bool { state == .running || state == .paused || state == .waiting }
        /// Seconds left, from the speed so far.
        var remaining: Double? {
            guard state == .running, let started, progress > 0.03 else { return nil }
            return Date().timeIntervalSince(started) * (1 - progress) / progress
        }
        var fileSize: Int64 {
            let fm = FileManager.default
            var isFolder: ObjCBool = false
            guard fm.fileExists(atPath: output.path, isDirectory: &isFolder) else { return 0 }
            let files = isFolder.boolValue ? ((try? fm.contentsOfDirectory(at: output, includingPropertiesForKeys: [.fileSizeKey])) ?? []) : [output]
            return files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        }
    }

    private(set) var jobs: [Job] = []
    private let store: ProjectStore
    private var background: UIBackgroundTaskIdentifier = .invalid
    var active: Job? { jobs.first { $0.state == .running || $0.state == .paused } }
    var hasWork: Bool { jobs.contains { $0.isActive } }

    init(store: ProjectStore) { self.store = store }

    /// Finished files stay here, where the Files app can also reach them.
    static var folder: URL {
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Exports")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    func add(_ project: Project, comp: UUID, settings: ExportSettings) {
        let base = AppModel.fileName(project.name), ext = settings.codec == .png ? "" : "." + settings.container.rawValue
        var url = Self.folder.appendingPathComponent(base + ext), n = 2
        let taken = Set(jobs.map(\.output.lastPathComponent))
        while FileManager.default.fileExists(atPath: url.path) || taken.contains(url.lastPathComponent) { url = Self.folder.appendingPathComponent("\(base) \(n)\(ext)"); n += 1 }
        jobs.append(Job(name: url.deletingPathExtension().lastPathComponent, project: project, compID: comp, settings: settings, output: url))
        startNext()
    }

    private func startNext() {
        guard active == nil, let job = jobs.first(where: { $0.state == .waiting }), let gpu = GPU.shared else {
            if active == nil { UIApplication.shared.isIdleTimerDisabled = false }
            return
        }
        let e = Exporter(gpu: gpu, project: job.project, compID: job.compID, mediaFolder: store.media(job.project.id), settings: job.settings, output: job.output)
        job.exporter = e; job.state = .running; job.started = Date()
        // A dark screen would stop the export.
        UIApplication.shared.isIdleTimerDisabled = true
        e.onProgress = { p in Task { @MainActor in job.progress = p.fraction; job.frame = p.frame; job.total = p.total; job.isJoining = p.isJoining } }
        e.onPreview = { i in Task { @MainActor in job.picture = UIImage(cgImage: i) } }
        let thread = Thread {
            let r = Result { try e.run() }
            Task { @MainActor in self.ended(job, r) }
        }
        thread.stackSize = 4 << 20
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private func ended(_ job: Job, _ r: Result<Void, Error>) {
        job.exporter = nil; job.finished = Date()
        switch r {
        case .success: job.state = .finished; job.progress = 1
        case .failure(ExportError.cancelled): job.state = .cancelled
        case .failure(let e): job.state = .failed(e.localizedDescription)
        }
        if background != .invalid { UIApplication.shared.endBackgroundTask(background); background = .invalid }
        startNext()
    }

    func cancel(_ job: Job) {
        if let e = job.exporter { e.cancel() } else if job.state == .waiting { job.state = .cancelled }
    }

    func retry(_ job: Job) {
        jobs.removeAll { $0.id == job.id }
        add(job.project, comp: job.compID, settings: job.settings)
    }

    /// Takes a finished export off the list. The file itself is only deleted when asked.
    func remove(_ job: Job, deletingFile: Bool) {
        guard !job.isActive else { return }
        if deletingFile { try? FileManager.default.removeItem(at: job.output) }
        jobs.removeAll { $0.id == job.id }
    }

    func saveToPhotos(_ job: Job, done: @escaping (String?) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                Task { @MainActor in done("Fluxora is not allowed to add to your photo library. You can change this in the Settings app.") }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: job.output, options: nil)
            }) { ok, error in
                Task { @MainActor in job.savedToPhotos = ok; done(ok ? nil : error?.localizedDescription ?? "The video could not be saved.") }
            }
        }
    }

    // MARK: Leaving the screen

    /// iOS does not let apps use the GPU in the background. The part finished so far is closed safely, and the export
    /// continues from there when the app is back.
    func suspend() {
        guard let job = active, let e = job.exporter, job.state == .running else { return }
        job.state = .paused
        background = UIApplication.shared.beginBackgroundTask(withName: "Finish export part") { [weak self] in
            guard let self, self.background != .invalid else { return }
            UIApplication.shared.endBackgroundTask(self.background); self.background = .invalid
        }
        let task = background
        Task.detached {
            e.suspend()
            await MainActor.run {
                if self.background == task, task != .invalid { UIApplication.shared.endBackgroundTask(task); self.background = .invalid }
            }
        }
    }

    func resume() {
        guard let job = active, job.state == .paused else { return }
        job.state = .running
        job.exporter?.resume()
    }
}
