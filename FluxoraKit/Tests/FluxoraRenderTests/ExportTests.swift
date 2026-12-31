import AVFoundation
import XCTest
import simd
@testable import FluxoraCore
@testable import FluxoraRender

/// Exports real files, reads them back with the system's decoder and compares them with the preview.
final class ExportTests: XCTestCase {
    private let bench = Bench.shared
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    /// The scene with a moving square, plus clicks that sound exactly when the square changes color.
    private func project(width: Int = 640, height: Int = 360, fps: Double = 30, duration: Double = 2, transparent: Bool = false) throws -> Project {
        var c = Composition(name: "Main", width: width, height: height, fps: fps, duration: duration)
        let middle = c.size / 2
        var photo = Layer(name: "Photo", content: .image(bench.photo.id), duration: duration, transform: Transform(anchor: [640, 360, 0], position: [middle.x, middle.y, 0]))
        photo.transform.scale = Property([Double(width) / 12.8, Double(width) / 12.8, 100])
        var box = Layer(name: "Box", content: .solid(SolidContent(width: 120, height: 120, color: [1, 0.2, 0.1, 1])), duration: duration, transform: Transform(anchor: [60, 60, 0], position: [100, 180, 0]))
        box.transform.position = Property([100, 180, 0], keyframes: [Keyframe(time: 0, value: [100, 180, 0]), Keyframe(time: duration, value: [Double(width) - 100, 180, 0])])
        box.transform.opacity = Property(transparent ? 50 : 100)
        c.layers = transparent ? [box] : [box, photo]
        let url = bench.folder.appendingPathComponent("clicks.wav")
        if !FileManager.default.fileExists(atPath: url.path) {
            let f = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!, b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: 96000)!
            b.frameLength = 96000
            for i in 0..<96000 { let v: Float = (i >= 24000 && i < 24200) || (i >= 72000 && i < 72200) ? Float(sin(Double(i) * 0.4)) * 0.8 : 0; b.floatChannelData![0][i] = v; b.floatChannelData![1][i] = v }
            try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false]).write(from: b)
        }
        var sound = Asset(name: "clicks", kind: .audio, fileName: "clicks.wav")
        sound.duration = 2; sound.hasAudio = true
        c.layers.append(Layer(name: "Sound", content: .audio(sound.id), duration: duration))
        var p = Project(name: "Export", composition: c)
        p.assets = [bench.photo, sound]
        return p
    }

    private func frames(_ url: URL) throws -> [(time: Double, image: Pixels)] {
        let asset = AVURLAsset(url: url), track = try XCTUnwrap(try waitFor { try await asset.loadTracks(withMediaType: .video) }.first), reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(out); reader.startReading()
        var all: [(Double, Pixels)] = []
        while let s = out.copyNextSampleBuffer() {
            guard let b = CMSampleBufferGetImageBuffer(s) else { continue }
            CVPixelBufferLockBaseAddress(b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
            let ctx = CGContext(data: CVPixelBufferGetBaseAddress(b), width: CVPixelBufferGetWidth(b), height: CVPixelBufferGetHeight(b), bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(b), space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            all.append((CMSampleBufferGetPresentationTimeStamp(s).seconds, Pixels(ctx.makeImage()!)))
        }
        return all
    }

    private func preview(_ p: Project, at t: Double, scale: Double = 1, alpha: Bool = false) throws -> Pixels {
        let r = Renderer(gpu: bench.gpu, project: p, mediaFolder: bench.folder)
        r.settings = .final(scale: scale)
        return Pixels(try r.image(p.mainCompositionID, at: t, keepsAlpha: alpha))
    }

    private func export(_ p: Project, _ change: (inout ExportSettings) -> Void, name: String = "out", during: ((Exporter, Exporter.Progress) -> Void)? = nil) throws -> URL {
        var s = ExportSettings()
        change(&s)
        if !s.codec.containers.isEmpty, !s.codec.containers.contains(s.container) { s.container = s.codec.containers[0] }
        let url = folder.appendingPathComponent(s.codec == .png ? name : "\(name).\(s.container.rawValue)"), e = Exporter(gpu: bench.gpu, project: p, compID: p.mainCompositionID, mediaFolder: bench.folder, settings: s, output: url)
        var last = 0
        e.onProgress = { q in XCTAssertGreaterThanOrEqual(q.frame, last); last = q.frame; during?(e, q) }
        try e.run()
        XCTAssertEqual(last, s.frameCount(for: p.mainComposition))
        return url
    }

    func testEveryCodecMatchesThePreview() throws {
        let p = try project()
        metric("encoders", ExportSettings.supportedCodecs.map(\.title).joined(separator: ", "))
        for codec in ExportSettings.supportedCodecs where codec != .png {
            let start = Date(), url = try export(p, { $0.codec = codec; $0.quality = .maximum }, name: codec.rawValue), all = try frames(url), size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
            XCTAssertEqual(all.count, 60, codec.title)
            for (i, f) in all.enumerated() { XCTAssertEqual(f.time, Double(i) / 30, accuracy: 0.0005) }
            var worst = 99.0
            for i in [0, 17, 45, 59] { worst = min(worst, all[i].image.psnr(try preview(p, at: Double(i) / 30))) }
            metric("export \(codec.title)", String(format: "%.1f dB at worst, %.1f MB, %.1f s", worst, Double(size) / 1e6, Date().timeIntervalSince(start)))
            XCTAssertGreaterThan(worst, 34, codec.title)
        }
    }

    func testTransparencySurvives() throws {
        let p = try project(transparent: true), truth = try preview(p, at: 0.5, alpha: true)
        for codec in [ExportCodec.hevcAlpha, .proRes4444] where ExportSettings.supportedCodecs.contains(codec) {
            let f = try frames(try export(p, { $0.codec = codec; $0.quality = .maximum }, name: codec.rawValue))[15].image
            metric("alpha \(codec.title)", String(format: "%.1f dB, inside %@, outside %@", f.psnr(truth), "\(f[230, 180])", "\(f[600, 20])"))
            XCTAssertEqual(f[600, 20].w, 0, accuracy: 3)
            XCTAssertEqual(f[230, 180].w, 128, accuracy: 5)
            XCTAssertEqual(f[230, 180].x, 128, accuracy: 6)
        }
        let pictures = try export(p, { $0.codec = .png; $0.fps = 24 }), names = try FileManager.default.contentsOfDirectory(atPath: pictures.path).sorted()
        XCTAssertEqual(names.count, 48); XCTAssertEqual(names[0], "0001.png")
        let source = CGImageSourceCreateWithURL(pictures.appendingPathComponent(names[12]) as CFURL, nil)!, image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
        XCTAssertLessThanOrEqual(Pixels(image).maxDifference(truth), 3)
    }

    func testSizesRatesAndSound() throws {
        let p = try project()
        for (short, fps, frames, time) in [(720, 60.0, 120, 1.0 / 60), (180, 23.976, 48, 1001.0 / 24000), (360, 120, 240, 1.0 / 120)] {
            let url = try export(p, { $0.shortSide = short; $0.fps = fps }, name: "s\(short)"), info = try VideoInfo.read(url)
            XCTAssertEqual(min(info.width, info.height), short); XCTAssertEqual(info.times.count, frames, "\(fps)")
            XCTAssertEqual(info.times[1], time, accuracy: 1e-5); XCTAssertTrue(info.hasAudio)
        }
        let url = try export(p, { _ in }, name: "sound"), clip = try AudioStore(folder: folder.appendingPathComponent("pcm")).clip(url)
        var l = [Float](repeating: 0, count: 96000), r = l
        clip.read(0, 96000, &l, &r)
        let first = l.firstIndex { abs($0) > 0.2 } ?? 0, second = l[60000...].firstIndex { abs($0) > 0.2 } ?? 0
        metric("sound placement after export", String(format: "%.4f and %.4f s, expected 0.5000 and 1.5000", Double(first) / 48000, Double(second) / 48000))
        XCTAssertEqual(first, 24000, accuracy: 100); XCTAssertEqual(second, 72000, accuracy: 100)
        XCTAssertFalse(try VideoInfo.read(try export(p, { $0.includesAudio = false }, name: "mute")).hasAudio)
    }

    /// Leaving the app in the middle must give the same file as an undisturbed export.
    func testInterruptedExportIsSeamless() throws {
        let p = try project(), whole = try frames(try export(p, { $0.quality = .maximum }, name: "whole"))
        var paused = Set<Int>()
        let url = try export(p, { $0.quality = .maximum }, name: "pieces") { e, q in
            guard [13, 40].contains(q.frame), paused.insert(q.frame).inserted else { return }
            DispatchQueue.global().async { e.suspend(); Thread.sleep(forTimeInterval: 0.2); e.resume() }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let pieces = try frames(url)
        XCTAssertEqual(paused.count, 2)
        XCTAssertEqual(pieces.count, whole.count)
        for i in stride(from: 0, to: min(pieces.count, whole.count), by: 5) { XCTAssertEqual(pieces[i].time, whole[i].time, accuracy: 1e-4); XCTAssertGreaterThan(pieces[i].image.psnr(whole[i].image), 34, "frame \(i)") }
        XCTAssertTrue(try VideoInfo.read(url).hasAudio)
    }

    func testCancelAndMissingFiles() throws {
        var p = try project()
        XCTAssertThrowsError(try export(p, { _ in }, name: "cancelled") { e, q in if q.frame == 10 { e.cancel() } }) { XCTAssertEqual($0.localizedDescription, ExportError.cancelled.localizedDescription) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix("pcm") }, [])
        p.assets[0].fileName = "gone.png"
        XCTAssertThrowsError(try export(p, { _ in })) { XCTAssertTrue($0.localizedDescription.contains("photo"), $0.localizedDescription) }
    }

    /// A proxy has the same frames at the same times, so switching to the original never shifts anything.
    func testProxyKeepsEveryFrame() throws {
        let url = bench.folder.appendingPathComponent("long.mov")
        try ClipMaker.write(url, width: 1280, height: 720, times: (0..<40).map { Double($0) / 29.97 }) { c, t in Bench.scene(c, 1280, 720); c.setFillColor(gray: 1, alpha: 1); c.fill(CGRect(x: 100 + t * 500, y: 300, width: 80, height: 80)) }
        var a = Asset(name: "long", kind: .video, fileName: "long.mov"); a.width = 1280; a.height = 720
        let start = Date(), name = try MediaImporter.makeProxy(a, in: bench.folder, gpu: bench.gpu, shortSide: 360) { _ in true }, x = try VideoInfo.read(url), y = try VideoInfo.read(bench.folder.appendingPathComponent(name))
        metric("proxy", String(format: "%dx%d, %.2f s for 40 frames", y.width, y.height, Date().timeIntervalSince(start)))
        XCTAssertEqual(y.height, 360); XCTAssertEqual(x.times.count, y.times.count)
        for (p, q) in zip(x.times, y.times) { XCTAssertEqual(p, q, accuracy: 1e-4) }
    }
}
