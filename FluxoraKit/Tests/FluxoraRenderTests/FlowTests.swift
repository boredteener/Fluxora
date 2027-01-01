import AVFoundation
import XCTest
import simd
@testable import FluxoraCore
@testable import FluxoraRender

/// Writes small clips whose content is known exactly, so results can be compared with the truth.
enum ClipMaker {
    /// `draw` gets the time in seconds.
    static func write(_ url: URL, width: Int, height: Int, times: [Double], codec: AVVideoCodecType = .h264, draw: (CGContext, Double) -> Void) throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: codec, AVVideoWidthKey: width, AVVideoHeightKey: height, AVVideoCompressionPropertiesKey: codec == .h264 ? [AVVideoAverageBitRateKey: width * height * 24] : [:]])
        input.expectsMediaDataInRealTime = false
        input.mediaTimeScale = 60000
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? MediaError.unreadable("writer") }
        writer.startSession(atSourceTime: .zero)
        for t in times {
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
            var b: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &b)
            CVPixelBufferLockBaseAddress(b!, [])
            let ctx = CGContext(data: CVPixelBufferGetBaseAddress(b!), width: width, height: height, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(b!), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            draw(ctx, t)
            CVPixelBufferUnlockBaseAddress(b!, [])
            adaptor.append(b!, withPresentationTime: CMTime(seconds: t, preferredTimescale: 60000))
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        if writer.status != .completed { throw writer.error ?? MediaError.unreadable("writer") }
    }
}

final class FlowTests: XCTestCase {
    private let bench = Bench.shared

    /// The scene seen through a moving window, with a figure crossing in front of it at another speed.
    private func moving(_ c: CGContext, _ w: Double, _ h: Double, _ t: Double, background: Double = 120, front: Double = 420) {
        c.saveGState()
        c.translateBy(x: -200 - background * t, y: -120); Bench.scene(c, 1280, 720)
        c.restoreGState()
        Bench.figure(c, 60 + front * t, 0, 0.75)
    }

    private func image(_ w: Int, _ h: Int, _ draw: (CGContext) -> Void) -> CGImage {
        let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        draw(c)
        return c.makeImage()!
    }

    private func vectors(_ s: Surface, _ pass: Pass) throws -> [SIMD2<Float>] {
        let row = (s.width * 4 + 255) & ~255, b = bench.gpu.device.makeBuffer(length: row * s.height, options: .storageModeShared)!
        pass.blit { $0.copy(from: s.texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: s.width, height: s.height, depth: 1), to: b, destinationOffset: 0, destinationBytesPerRow: row, destinationBytesPerImage: row * s.height) }
        try pass.sync()
        return (0..<s.height).flatMap { y in (0..<s.width).map { x in let p = b.contents().advanced(by: y * row + x * 4).assumingMemoryBound(to: Float16.self); return SIMD2(Float(p[0]) * Float(s.width), Float(p[1]) * Float(s.height)) } }
    }

    /// Known shifts, from less than a pixel to a third of the frame, must be measured correctly.
    func testMeasuredMotionIsAccurate() throws {
        let pool = TexturePool(device: bench.gpu.device), engine = FlowEngine(bench.gpu)
        for (dx, dy) in [(0.4, 0.0), (6.0, -3.0), (31.0, 12.0), (150.0, -20.0)] {
            let a = image(640, 360) { $0.translateBy(x: -300, y: -150); Bench.scene($0, 1280, 720) }, b = image(640, 360) { $0.translateBy(x: -300 + dx, y: -150 - dy); Bench.scene($0, 1280, 720) }
            for neural in [false, true] {
                let pass = try Pass(bench.gpu, pool: pool), x = try ImageFile.texture(a, gpu: bench.gpu, pass: pass), y = try ImageFile.texture(b, gpu: bench.gpu, pass: pass), start = Date()
                let pair = try engine.pair(key: "\(dx)", x, y, quality: 2, smoothness: 50, neural: neural, pass: pass)
                let v = try vectors(pair.forward, pass), w = pair.forward.width, h = pair.forward.height, k = Float(w) / 640
                // Pixels that leave the frame cannot be found again, so a border as wide as the shift is left out.
                let mx = Int(Float(abs(dx)) * k) + 12, my = Int(Float(abs(dy)) * k) + 12
                // On a plain surface movement cannot be seen, so places with detail are also counted on their own.
                let shown = Pixels(a)
                func plain(_ x: Int, _ y: Int) -> Bool { let c = shown[x, y]; return [(3, 0), (-3, 0), (0, 3), (0, -3)].allSatisfy { let d = shown[x + $0.0, y + $0.1] &- c; return abs(d.x) + abs(d.y) + abs(d.z) < 24 } }
                var errors: [Float] = [], detailed: [Float] = []
                for j in my..<(h - my) { for i in mx..<(w - mx) {
                    let e = simd_distance(v[j * w + i] / k, SIMD2(Float(dx), Float(dy)))
                    errors.append(e)
                    if !plain(Int(Float(i) / k), Int(Float(j) / k)) { detailed.append(e) }
                } }
                errors.sort(); detailed.sort()
                metric("flow \(neural ? "neural" : "search") shift \(dx),\(dy)", String(format: "on detail %.2f px (90%% below %.2f), everywhere %.2f px (90%% below %.2f), %.0f ms %@", detailed[detailed.count / 2], detailed[detailed.count * 9 / 10], errors[errors.count / 2], errors[errors.count * 9 / 10], Date().timeIntervalSince(start) * 1000, neural ? (engine.neuralProblem ?? "network used") : ""))
                if !neural { XCTAssertLessThan(detailed[detailed.count / 2], dx > 100 ? 0.8 : 0.25, "shift \(dx)"); XCTAssertLessThan(errors[errors.count / 2], dx > 100 ? 3 : 0.5, "shift \(dx), everywhere") }
            }
        }
    }

    /// A frame built between two others is compared with the frame that really belongs there.
    func testInterpolatedFramesMatchTheTruth() throws {
        let w = 640, h = 360, url = bench.folder.appendingPathComponent("moving.mov"), times = (0..<20).map { Double($0) / 20 }
        try ClipMaker.write(url, width: w, height: h, times: times) { moving($0, Double(w), Double(h), $1) }
        var asset = Asset(name: "moving", kind: .video, fileName: "moving.mov"); asset.width = w; asset.height = h; asset.duration = 1; asset.fps = 20
        var tiles: [(String, CGImage)] = []
        let t = 0.525, truth = image(w, h) { moving($0, Double(w), Double(h), t) }, exact = Pixels(truth)
        tiles.append(("Truth", truth))
        var scores: [FrameInterpolation: Double] = [:]
        for mode in FrameInterpolation.allCases {
            var layer = Layer(name: "Clip", content: .video(asset.id), duration: 1, transform: Transform(anchor: [320, 180, 0], position: [320, 180, 0]))
            layer.retime.mode = .speed; layer.retime.interpolation = mode; layer.retime.flow.quality = 2
            var c = Composition(name: "Main", width: w, height: h, fps: 60, duration: 1); c.layers = [layer]
            var p = Project(name: "Flow", composition: c); p.assets = [asset]
            let r = Renderer(gpu: bench.gpu, project: p, mediaFolder: bench.folder); r.settings = .final()
            let start = Date(), out = try r.image(c.id, at: t), score = Pixels(out).psnr(exact, margin: 24)
            scores[mode] = score
            metric("interpolation \(mode.title)", String(format: "%.1f dB, %.0f ms %@", score, Date().timeIntervalSince(start) * 1000, r.problems.joined(separator: "; ")))
            tiles.append((String(format: "%@  %.1f dB", mode.title, score), out))
        }
        Out.sheet(tiles, columns: 3, name: "flowmotion-interpolation.png", cell: 640)
        XCTAssertGreaterThan(scores[.flow]!, scores[.blend]! + 3)
        XCTAssertGreaterThan(scores[.flow]!, 24)
    }

    /// Each frame carries its number as brightness, which shows whether forward, backward and random access return the right one.
    func testDecoderReturnsTheRightFrame() throws {
        let url = bench.folder.appendingPathComponent("numbers.mov")
        // Uneven spacing, like phone footage with variable frame rate.
        var t = 0.0, times: [Double] = []
        for i in 0..<60 { times.append(t); t += i % 7 == 3 ? 1.0 / 15 : 1.0 / 30 }
        try ClipMaker.write(url, width: 320, height: 240, times: times) { c, t in
            let i = times.firstIndex { abs($0 - t) < 1e-9 }!
            c.setFillColor(gray: 0.1 + Double(i) * 0.013, alpha: 1); c.fill(CGRect(x: 0, y: 0, width: 320, height: 240))
        }
        let info = try VideoInfo.read(url)
        XCTAssertEqual(info.times.count, 60)
        for (a, b) in zip(info.times, times) { XCTAssertEqual(a, b, accuracy: 0.0005) }
        let source = try VideoSource(url: url, info: info)
        func luma(_ i: Int) throws -> Double {
            let b = try source.frame(i)
            CVPixelBufferLockBaseAddress(b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
            return Double(CVPixelBufferGetBaseAddressOfPlane(b, 0)!.load(fromByteOffset: 100 * CVPixelBufferGetBytesPerRowOfPlane(b, 0) + 100, as: UInt8.self))
        }
        let known = try (0..<60).map { try luma($0) }
        for i in 1..<60 { XCTAssertGreaterThan(known[i], known[i - 1], "forward \(i)") }
        for i in (0..<60).reversed() { XCTAssertEqual(try luma(i), known[i], accuracy: 1.01, "backward \(i)") }
        for i in [40, 3, 59, 17, 18, 16, 0, 33] { XCTAssertEqual(try luma(i), known[i], accuracy: 1.01, "jump \(i)") }
    }

    /// Two different scenes back to back must never be blended.
    func testSceneCutsAreNotBlended() throws {
        let w = 320, h = 180, url = bench.folder.appendingPathComponent("cut.mov"), times = (0..<12).map { Double($0) / 12 }
        try ClipMaker.write(url, width: w, height: h, times: times) { c, t in
            if t < 0.499 { c.setFillColor(red: 0.9, green: 0.4, blue: 0.2, alpha: 1); c.fill(CGRect(x: 0, y: 0, width: w, height: h)); Bench.figure(c, 160 + t * 40, 0, 0.4) }
            else { c.setFillColor(red: 0.05, green: 0.1, blue: 0.4, alpha: 1); c.fill(CGRect(x: 0, y: 0, width: w, height: h)); c.setFillColor(gray: 0.9, alpha: 1); c.fill(CGRect(x: 30 + t * 60, y: 40, width: 60, height: 60)) }
        }
        var asset = Asset(name: "cut", kind: .video, fileName: "cut.mov"); asset.width = w; asset.height = h; asset.duration = 1; asset.fps = 12
        var layer = Layer(name: "Clip", content: .video(asset.id), duration: 1, transform: Transform(anchor: [160, 90, 0], position: [160, 90, 0]))
        layer.retime.mode = .speed; layer.retime.interpolation = .flow
        var c = Composition(name: "Main", width: w, height: h, fps: 60, duration: 1); c.layers = [layer]
        var p = Project(name: "Cut", composition: c); p.assets = [asset]
        let r = Renderer(gpu: bench.gpu, project: p, mediaFolder: bench.folder); r.settings = .final()
        for t in [0.43, 0.46, 0.49] { let q = Pixels(try r.image(c.id, at: t))[8, 8]; XCTAssertGreaterThan(q.x, 200, "\(t)"); XCTAssertLessThan(q.z, 90, "\(t)") }
        XCTAssertGreaterThan(Pixels(try r.image(c.id, at: 0.51))[8, 8].z, 80)
    }
}
