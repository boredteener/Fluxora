import AVFoundation
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers
import FluxoraCore

/// Brings files into a project. The project keeps its own copy, so the original can be deleted or edited freely.
public enum MediaImporter {
    /// Endings the file picker offers.
    public static let types: [UTType] = [.movie, .video, .image, .audio, .font] + [UTType(filenameExtension: "cube")].compactMap { $0 }

    public static func kind(of url: URL) -> AssetKind? {
        let ext = url.pathExtension.lowercased()
        if ext == "cube" { return .lut }
        if ["ttf", "otf", "ttc"].contains(ext) { return .font }
        guard let t = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType ?? UTType(filenameExtension: ext) else { return nil }
        if t.conforms(to: .image) { return .image }
        if t.conforms(to: .audio) { return .audio }
        if t.conforms(to: .audiovisualContent) || t.conforms(to: .movie) { return .video }
        if t.conforms(to: .font) { return .font }
        return nil
    }

    /// Copies a file into the project and reads what it contains. Call this away from the main thread.
    public static func importFile(_ url: URL, name: String? = nil, into project: UUID, store: ProjectStore) throws -> Asset {
        guard var kind = kind(of: url) else { throw MediaError.unreadable(url.lastPathComponent) }
        let title = name ?? url.deletingPathExtension().lastPathComponent, file = try store.importMedia(url, into: project), copy = store.media(project).appendingPathComponent(file)
        do {
            var asset = Asset(name: title, kind: kind, fileName: file)
            if kind == .video, let info = try? MediaInfoFile.load(for: copy) {
                asset.width = info.width; asset.height = info.height; asset.duration = info.duration; asset.fps = info.fps; asset.hasAudio = info.hasAudio; asset.isHDR = info.isHDR
                return asset
            } else if kind == .video { kind = .audio; asset.kind = .audio }
            switch kind {
            case .image:
                guard let source = CGImageSourceCreateWithURL(copy as CFURL, nil), let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                      let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { throw MediaError.unreadable(title) }
                let turned = (p[kCGImagePropertyOrientation] as? Int ?? 1) >= 5, k = min(1, 8192 / Double(max(w, h)))
                asset.width = Int((Double(turned ? h : w) * k).rounded()); asset.height = Int((Double(turned ? w : h) * k).rounded())
            case .audio:
                let a = AVURLAsset(url: copy, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                guard try !waitFor({ try await a.loadTracks(withMediaType: .audio) }).isEmpty else { throw MediaError.unreadable(title) }
                asset.duration = try waitFor { try await a.load(.duration) }.seconds; asset.hasAudio = true
            case .lut: _ = try CubeTable(url: copy)
            case .font:
                guard let n = FontLibrary.shared.register(copy) else { throw MediaError.unreadable(title) }
                asset.name = CTFontCopyFullName(FontLibrary.shared.font(n, size: 12)) as String
            case .video: break
            }
            return asset
        } catch {
            try? FileManager.default.removeItem(at: copy)
            throw error
        }
    }

    /// Smaller copy with only key frames, so scrubbing and reverse playback stay quick with heavy footage.
    public static func makeProxy(_ asset: Asset, in folder: URL, gpu: GPU, shortSide: Int = 540, progress: (Double) -> Bool) throws -> String {
        let url = folder.appendingPathComponent(asset.fileName), info = try MediaInfoFile.load(for: url), source = try VideoSource(url: url, info: info)
        defer { source.close() }
        let k = min(1, Double(shortSide) / Double(min(info.width, info.height))), w = max(16, Int(Double(info.width) * k / 2) * 2), h = max(16, Int(Double(info.height) * k / 2) * 2)
        let name = "proxy-\(asset.id.uuidString).mov", target = folder.appendingPathComponent(name), part = folder.appendingPathComponent("part-" + name)
        try? FileManager.default.removeItem(at: part)
        let writer = try AVAssetWriter(outputURL: part, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: info.hasAlpha ? AVVideoCodecType.hevcWithAlpha : AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
                                                                           AVVideoCompressionPropertiesKey: [AVVideoMaxKeyFrameIntervalKey: 1, AVVideoAverageBitRateKey: w * h * 24]])
        input.expectsMediaDataInRealTime = false
        input.mediaTimeScale = 60000
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferMetalCompatibilityKey as String: true, kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? MediaError.decoding(asset.name) }
        writer.startSession(atSourceTime: .zero)
        let pool = TexturePool(device: gpu.device)
        var finished = false
        defer { if !finished { writer.cancelWriting(); try? FileManager.default.removeItem(at: part) } }
        for i in 0..<source.count {
            if i % 10 == 0, !progress(Double(i) / Double(source.count)) { throw ExportError.cancelled }
            try autoreleasepool {
                while !input.isReadyForMoreMediaData { guard writer.status == .writing else { throw writer.error ?? MediaError.decoding(asset.name) }; Thread.sleep(forTimeInterval: 0.002) }
                var b: CVPixelBuffer?
                if let p = adaptor.pixelBufferPool { CVPixelBufferPoolCreatePixelBuffer(nil, p, &b) }
                guard let b else { throw RenderError.outOfMemory }
                let pass = try Pass(gpu, pool: pool), frame = try source.frame(i)
                guard let t = gpu.texture(from: b, plane: 0, format: .bgra8Unorm, keptBy: pass) else { throw RenderError.outOfMemory }
                let full = try pass.convert(frame, rotation: info.isHDR ? .none : info.rotation, width: info.width, height: info.height)
                try pass.writeOutput(try pass.resized(full, w, h), to: t, background: .zero, dither: false, straighten: false)
                try pass.finish()
                for (key, value) in [(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2), (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2), (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2)] {
                    CVBufferSetAttachment(b, key, value, .shouldPropagate)
                }
                guard adaptor.append(b, withPresentationTime: CMTime(seconds: info.times[i], preferredTimescale: 60000)) else { throw writer.error ?? MediaError.decoding(asset.name) }
            }
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else { throw writer.error ?? MediaError.decoding(asset.name) }
        finished = true
        try? FileManager.default.removeItem(at: target)
        try? FileManager.default.removeItem(at: target.appendingPathExtension("info"))
        try FileManager.default.moveItem(at: part, to: target)
        return name
    }
}

/// Still frames of a clip for the timeline and the media browser.
public final class ClipThumbnails: @unchecked Sendable {
    private let generator: AVAssetImageGenerator
    public init(url: URL, height: CGFloat = 96) {
        generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: height * 4, height: height)
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 4)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 4)
    }
    public func image(at time: Double) async -> CGImage? { try? await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image }
}
