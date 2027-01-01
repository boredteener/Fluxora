import SwiftUI
import UIKit
import FluxoraCore
import FluxoraRender

/// Chooses a format and adds the composition to the render queue.
struct ExportSheet: View {
    let editor: EditorModel
    private enum Page: Hashable { case settings, queue }
    @State private var page = Page.settings
    @State private var s = ExportSheet.stored
    @State private var compID: UUID
    @Environment(\.dismiss) private var dismiss

    init(editor: EditorModel) { self.editor = editor; _compID = State(initialValue: editor.compID) }

    private static let key = "exportSettings"
    private static var stored: ExportSettings {
        guard let d = UserDefaults.standard.data(forKey: key), var s = try? JSONDecoder().decode(ExportSettings.self, from: d) else { return ExportSettings() }
        if !ExportSettings.supportedCodecs.contains(s.codec) { s.codec = .h264; s.container = .mp4 }
        s.workAreaOnly = false
        return s
    }

    private var comp: Composition { editor.project.composition(compID) ?? editor.comp }
    private var queue: RenderQueue { editor.app.queue }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TabStrip(options: [(Page.settings, "Settings"), (.queue, queue.jobs.isEmpty ? "Queue" : "Queue (\(queue.jobs.count))")], value: $page)
                Divide()
                if page == .settings { settings; footer } else { QueueList(app: editor.app) }
            }
            .background(Color.panel).navigationTitle("Export").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.accessibilityIdentifier("exportDone") } }
        }.onAppear { if queue.hasWork { page = .queue } }
    }

    // MARK: Settings

    private var settings: some View {
        ScrollView {
            VStack(spacing: 0) {
                if editor.project.compositions.count > 1 { Row("Composition") { ChoiceMenu(options: editor.project.compositions.map { ($0.id, $0.name) }, value: compID, name: "Composition") { compID = $0 } }; Divide() }
                format
                Divide()
                picture
                if s.codec != .png { Divide(); sound }
                Divide()
                quality
            }.padding(.vertical, 6)
        }
    }

    @ViewBuilder private var format: some View {
        Row("Format") { ChoiceMenu(options: ExportSettings.supportedCodecs.map { ($0, $0.title) }, value: s.codec, name: "Format") { c in s.codec = c; if let f = c.containers.first, !c.containers.contains(s.container) { s.container = f } } }
        Text(s.codec.explanation).font(.small).foregroundStyle(Color.dim).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.bottom, 4)
        if s.codec.containers.count > 1 { Row("File type") { ChoiceMenu(options: s.codec.containers.map { ($0, $0.rawValue.uppercased()) }, value: s.container, name: "File type") { s.container = $0 } } }
        if !ExportSettings.supportedCodecs.contains(where: \.isProRes) { Text("This device has no ProRes encoder, so ProRes is not offered.").font(.small).foregroundStyle(Color.faint).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.bottom, 4) }
    }

    @ViewBuilder private var picture: some View {
        let c = comp, size = s.size(for: c)
        Row("Resolution") {
            Text("\(size.width)×\(size.height)").font(.smallNumber).foregroundStyle(Color.dim)
            ChoiceMenu(options: [(0, "Composition")] + ExportSettings.sizes.map { ($0.shortSide, $0.title) }, value: s.shortSide ?? 0, name: "Resolution") { s.shortSide = $0 == 0 ? nil : $0 }
        }
        Row("Frame rate") { ChoiceMenu(options: [(0.0, "Composition (\(Say.rate(c.fps)))")] + ExportSettings.frameRates.map { ($0, Say.rate($0)) }, value: s.fps ?? 0, name: "Frame rate") { s.fps = $0 == 0 ? nil : $0 } }
        if let f = s.fps, f > c.fps + 0.01 { Text("Layers, keyframes and effects are drawn at the new rate. Clips get new frames only if FlowMotion is on for them.").font(.small).foregroundStyle(Color.dim).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.bottom, 4) }
        if s.codec.usesBitrate {
            Row("Quality") { ChoiceMenu(options: ExportSettings.Quality.allCases.map { (Optional($0), $0.title) } + [(nil, "Custom bitrate")], value: s.megabits == nil ? Optional(s.quality) : nil, name: "Quality") { q in if let q { s.quality = q; s.megabits = nil } else { s.megabits = (Double(s.bitrate(for: c)) / 1_000_000).rounded() } } }
            if let m = s.megabits { Row("Bitrate") { Scrub(name: "Bitrate", value: m, range: 1...200, isBar: true, step: 0.5, unit: "Mbit/s") { v, _ in s.megabits = v }.frame(width: 190) } }
            else { Row("Bitrate") { Text(String(format: "%.1f Mbit/s", Double(s.bitrate(for: c)) / 1_000_000)).font(.smallNumber).foregroundStyle(Color.dim) } }
        }
        if c.workArea != nil { Row("Only the work area") { Check(isOn: s.workAreaOnly, name: "Only the work area") { s.workAreaOnly = $0 } } }
    }

    @ViewBuilder private var sound: some View {
        Row("Sound") { Check(isOn: s.includesAudio, name: "Sound") { s.includesAudio = $0 } }
        if s.includesAudio {
            if s.container == .mov { Row("Uncompressed sound") { Check(isOn: s.losslessAudio, name: "Uncompressed sound") { s.losslessAudio = $0 } } }
            if !(s.losslessAudio && s.container == .mov) { Row("Sound quality") { ChoiceMenu(options: [128, 192, 256, 320].map { ($0, "\($0) kbit/s") }, value: s.audioKilobits, name: "Sound quality") { s.audioKilobits = $0 } } }
        }
    }

    @ViewBuilder private var quality: some View {
        Row("FlowMotion quality", help: "Higher settings search for movement more carefully and take longer. Clips without FlowMotion are not affected.") { ChoiceMenu(options: [(-1, "As set on each clip"), (1, "Standard"), (2, "High"), (3, "Best")], value: s.flowQuality ?? -1, name: "FlowMotion quality") { s.flowQuality = $0 < 0 ? nil : $0 } }
        Row("Motion blur quality", help: "More steps make fast movement smoother and take longer.") { ChoiceMenu(options: [(0.5, "Draft"), (1, "Standard"), (2, "High"), (4, "Best")], value: s.blurQuality, name: "Motion blur quality") { s.blurQuality = $0 } }
    }

    private static var freeSpace: Int64 {
        let v = try? RenderQueue.folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return v?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    private var footer: some View {
        let c = comp, size = s.estimatedBytes(for: c), free = Self.freeSpace, frames = s.frameCount(for: c), fits = free == 0 || free > size + 200_000_000
        return VStack(spacing: 8) {
            Divide()
            HStack {
                Text("\(frames) frames, about \(Say.bytes(size))").foregroundStyle(Color.ink)
                Spacer()
                Text(fits ? "\(Say.bytes(free)) free" : "Not enough space").foregroundStyle(fits ? Color.dim : Color.warn)
            }.font(.smallNumber).padding(.horizontal, 12)
            Button { start() } label: { Text(queue.hasWork ? "Add to Queue" : "Export").frame(maxWidth: .infinity) }.buttonStyle(.primaryPanel).disabled(!fits).padding(.horizontal, 12).padding(.bottom, 10).accessibilityIdentifier("startExport")
        }
    }

    private func start() {
        if let d = try? JSONEncoder().encode(s) { UserDefaults.standard.set(d, forKey: Self.key) }
        // The preview lets go of its memory, which large exports need more.
        editor.preview.releaseMemory()
        queue.add(editor.project, comp: compID, settings: s)
        page = .queue
    }
}

/// Waiting, running and finished exports.
struct QueueList: View {
    let app: AppModel
    var body: some View {
        if app.queue.jobs.isEmpty { Hint("Exports appear here. Several can wait in line, and you can keep editing meanwhile.") } else {
            ScrollView {
                LazyVStack(spacing: 0) { ForEach(app.queue.jobs.reversed()) { j in JobRow(app: app, job: j); Divide() } }
                Text("iOS pauses exports while Fluxora is not on screen. They continue when you come back. Finished files are also in the Files app, in Fluxora › Exports.").font(.small).foregroundStyle(Color.dim).padding(12)
            }.accessibilityIdentifier("queue")
        }
    }
}

private struct JobRow: View {
    let app: AppModel
    let job: RenderQueue.Job

    private var status: String {
        switch job.state {
        case .waiting: return "Waiting"
        case .running:
            if job.isJoining { return "Finishing the file" }
            let left = job.remaining.map { ", \(Say.length($0)) left" } ?? ""
            return "Frame \(job.frame) of \(job.total)\(left)"
        case .paused: return "Paused while the app was in the background"
        case .finished:
            let took = job.started.flatMap { a in job.finished.map { Say.length($0.timeIntervalSince(a)) } } ?? ""
            return "\(Say.bytes(job.fileSize)), took \(took)"
        case .failed(let m): return m
        case .cancelled: return "Stopped"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Color.track
                if let i = job.picture { Image(uiImage: i).resizable().aspectRatio(contentMode: .fit) } else { Image(systemName: "film").foregroundStyle(Color.faint) }
            }.frame(width: 64, height: 64).border(Color.line)
            VStack(alignment: .leading, spacing: 5) {
                Text(job.name).font(.uiBold).foregroundStyle(Color.ink).lineLimit(1)
                Text(job.settings.codec.title).font(.small).foregroundStyle(Color.dim)
                if job.state == .running || job.state == .paused { ProgressView(value: min(max(job.progress, 0), 1)).progressViewStyle(.linear).accessibilityIdentifier("exportProgress") }
                Text(status).font(.smallNumber).foregroundStyle(isProblem ? Color.warn : Color.dim).lineLimit(3).accessibilityIdentifier("jobStatus")
                actions
            }
            Spacer(minLength: 0)
        }.padding(12)
    }

    private var isProblem: Bool { if case .failed = job.state { return true }; return false }

    @ViewBuilder private var actions: some View {
        HStack(spacing: 6) {
            switch job.state {
            case .waiting, .running, .paused: Button("Stop") { app.queue.cancel(job) }.buttonStyle(.panel).accessibilityIdentifier("stopExport")
            case .finished:
                if job.settings.codec != .png { Button(job.savedToPhotos ? "Saved" : "Save to Photos") { app.queue.saveToPhotos(job) { e in if let e { app.message = Message(title: "Not saved to Photos", text: e) } } }.buttonStyle(.primaryPanel).disabled(job.savedToPhotos).accessibilityIdentifier("saveToPhotos") }
                Button("Share") { share([job.output]) }.buttonStyle(.panel).accessibilityIdentifier("shareExport")
                Menu {
                    Button("Show in Files", systemImage: "folder") { if let u = URL(string: "shareddocuments://" + (job.output.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "")) { UIApplication.shared.open(u) } }
                    Button("Export Again", systemImage: "arrow.clockwise") { app.queue.retry(job) }
                    Button("Remove from List", systemImage: "minus.circle") { app.queue.remove(job, deletingFile: false) }
                    Button("Delete File", systemImage: "trash", role: .destructive) { app.queue.remove(job, deletingFile: true) }
                } label: { Image(systemName: "ellipsis").font(.system(size: 14, weight: .medium)).foregroundStyle(Color.ink).frame(width: 34, height: 32).contentShape(Rectangle()) }.accessibilityLabel("More")
            case .failed, .cancelled:
                Button("Try Again") { app.queue.retry(job) }.buttonStyle(.panel)
                Button("Remove") { app.queue.remove(job, deletingFile: true) }.buttonStyle(.panel)
            }
        }.padding(.top, 2)
    }
}
