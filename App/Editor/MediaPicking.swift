import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import FluxoraCore
import FluxoraRender

/// Where new media comes from, and which asset it replaces, if any.
enum MediaSource: Hashable {
    case photos, files
    case replacePhotos(UUID), replaceFiles(UUID)

    var isPhotos: Bool { switch self { case .photos, .replacePhotos: return true; default: return false } }
    var replaced: UUID? { switch self { case .replacePhotos(let id), .replaceFiles(let id): return id; default: return nil } }
}

/// Opens the system pickers for an editor. Neither needs permission to read the photo library.
struct MediaPicking: ViewModifier {
    let editor: EditorModel
    @Binding var source: MediaSource?
    /// The pickers clear their binding before they report, so what was asked for is kept here.
    @State private var asked = MediaSource.photos

    private func shows(_ photos: Bool) -> Binding<Bool> {
        Binding(get: { source?.isPhotos == photos }, set: { if !$0, source?.isPhotos == photos { source = nil } })
    }

    func body(content: Content) -> some View {
        content
            .background {
                // Two presentations on one view would cancel each other.
                Color.clear.sheet(isPresented: shows(true)) {
                    PhotoPicker(isSingle: asked.replaced != nil) { results in
                        source = nil
                        if !results.isEmpty { editor.importPicked(results.map(\.itemProvider), replacing: asked.replaced) }
                    }.ignoresSafeArea()
                }
            }
            .background {
                Color.clear.fileImporter(isPresented: shows(false), allowedContentTypes: MediaImporter.types, allowsMultipleSelection: asked.replaced == nil) { r in
                    switch r {
                    case .success(let urls):
                        if let id = asked.replaced { if let u = urls.first { editor.replace(id, with: u, name: nil, deletingOriginal: false) } }
                        else { editor.importFiles(urls.map { ($0, nil) }, place: true) }
                    case .failure(let e): editor.app.message = Message(title: "The files could not be opened", text: e.localizedDescription)
                    }
                }
            }
            .onChange(of: source) { _, new in
                guard let new else { return }
                asked = new
                #if targetEnvironment(simulator)
                useTestMedia(new)
                #endif
            }
    }

    #if targetEnvironment(simulator)
    /// Interface tests cannot drive the system pickers, so in the simulator they name the files to use.
    private func useTestMedia(_ s: MediaSource) {
        let all = ProcessInfo.processInfo.environment
        guard let list = all[s.isPhotos ? "FLUXORA_TEST_PHOTOS" : "FLUXORA_TEST_FILES"], !list.isEmpty else { return }
        source = nil
        let urls = list.split(separator: "|").map { URL(fileURLWithPath: String($0)) }
        if let id = s.replaced { editor.replace(id, with: urls[0], name: nil, deletingOriginal: false) } else { editor.importFiles(urls.map { ($0, nil) }, place: true) }
    }
    #endif
}

private struct PhotoPicker: UIViewControllerRepresentable {
    let isSingle: Bool
    let done: ([PHPickerResult]) -> Void

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        var done: (([PHPickerResult]) -> Void)?
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) { done?(results) }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIViewController(context: Context) -> PHPickerViewController {
        var c = PHPickerConfiguration()
        c.filter = .any(of: [.images, .videos])
        c.selectionLimit = isSingle ? 1 : 0
        c.selection = isSingle ? .default : .ordered
        // The original file, not a converted copy that loses quality or frame rate.
        c.preferredAssetRepresentationMode = .current
        context.coordinator.done = done
        let v = PHPickerViewController(configuration: c)
        v.delegate = context.coordinator
        return v
    }
    func updateUIViewController(_ v: PHPickerViewController, context: Context) { context.coordinator.done = done }
}

/// Hands a file from a picker callback to the thread waiting for it.
private final class Delivery: @unchecked Sendable {
    private let lock = NSLock(), ready = DispatchSemaphore(value: 0)
    private var url: URL?
    func give(_ u: URL?) { lock.lock(); url = u; lock.unlock(); ready.signal() }
    /// Waits in short steps so that stopping the import takes effect at once.
    func take(while going: () -> Bool) -> URL? {
        while ready.wait(timeout: .now() + 0.15) == .timedOut { if !going() { return nil } }
        lock.lock(); defer { lock.unlock() }
        return url
    }
}

extension EditorModel {
    /// Copies picked photos and videos out of the library, downloading them from iCloud if needed, and imports the copies.
    func importPicked(_ items: [NSItemProvider], replacing: UUID?) {
        let n = Double(items.count)
        run(items.count == 1 ? "Loading from Photos" : "Loading \(items.count) items from Photos", { task -> (files: [(url: URL, name: String?)], failed: Int) in
            var files: [(url: URL, name: String?)] = [], failed = 0
            for (i, item) in items.enumerated() where !task.isCancelled {
                if let u = Self.copy(item, { task.report((Double(i) + $0) / n) }) { files.append((u, item.suggestedName)) } else { failed += 1 }
            }
            if task.isCancelled { files.forEach { try? FileManager.default.removeItem(at: $0.url) } }
            return (files, failed)
        }, done: { [weak self] r in
            guard let self else { return }
            if r.failed > 0 { self.app.message = Message(title: "Some items could not be loaded", text: "\(r.failed) of \(items.count) could not be read from the photo library. Items stored in iCloud need an internet connection the first time.") }
            if let id = replacing { if let f = r.files.first { self.replace(id, with: f.url, name: f.name, deletingOriginal: true) } }
            else { self.importFiles(r.files, place: true, deletingOriginals: true) }
        })
    }

    /// The picker's file disappears when its callback returns, so it is moved aside right there.
    nonisolated private static func copy(_ item: NSItemProvider, _ report: (Double) -> Bool) -> URL? {
        let ids = item.registeredTypeIdentifiers
        func first(_ t: UTType) -> String? { ids.first { UTType($0)?.conforms(to: t) ?? false } }
        guard let type = first(.movie) ?? first(.image) else { return nil }
        let delivery = Delivery()
        let progress = item.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
            guard let url else { delivery.give(nil); return }
            let to = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + url.pathExtension)
            do { try FileManager.default.moveItem(at: url, to: to) } catch { try? FileManager.default.copyItem(at: url, to: to) }
            delivery.give(FileManager.default.fileExists(atPath: to.path) ? to : nil)
        }
        let result = delivery.take { report(progress.fractionCompleted) }
        if result == nil { progress.cancel() }
        return result
    }
}
