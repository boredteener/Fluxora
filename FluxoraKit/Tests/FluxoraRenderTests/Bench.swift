import AVFoundation
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
import simd
@testable import FluxoraCore
@testable import FluxoraRender

/// Plain 8 bit picture for comparing results.
struct Pixels {
    let width: Int
    let height: Int
    var data: [UInt8]

    init(_ image: CGImage) {
        width = image.width; height = image.height
        var d = [UInt8](repeating: 0, count: image.width * image.height * 4)
        d.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setBlendMode(.copy)
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        data = d
    }

    subscript(_ x: Int, _ y: Int) -> SIMD4<Int> { let i = (min(max(y, 0), height - 1) * width + min(max(x, 0), width - 1)) * 4; return SIMD4(Int(data[i]), Int(data[i + 1]), Int(data[i + 2]), Int(data[i + 3])) }

    /// Average difference per channel in code values.
    func difference(_ o: Pixels) -> Double {
        guard o.data.count == data.count else { return 255 }
        var sum = 0
        for i in data.indices { sum += abs(Int(data[i]) - Int(o.data[i])) }
        return Double(sum) / Double(data.count)
    }

    func maxDifference(_ o: Pixels) -> Int { zip(data, o.data).reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) } }

    /// Peak signal to noise ratio inside a margin.
    func psnr(_ o: Pixels, margin: Int = 0) -> Double {
        var sum = 0.0, n = 0.0
        for y in margin..<(height - margin) { for x in margin..<(width - margin) { let d = self[x, y] &- o[x, y]; sum += Double(d.x * d.x + d.y * d.y + d.z * d.z); n += 3 } }
        return sum == 0 ? 99 : 10 * log10(255 * 255 / (sum / n))
    }

    var mean: Double { Double(data.reduce(0) { $0 + Int($1) }) / Double(data.count) }
}

enum Out {
    static let folder: URL = {
        let u = URL(fileURLWithPath: ProcessInfo.processInfo.environment["FLUX_OUT"] ?? NSTemporaryDirectory() + "flux-out")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()

    static func save(_ image: CGImage, _ name: String, quality: Double = 0.86) {
        let url = folder.appendingPathComponent(name), type = name.hasSuffix("png") ? UTType.png : UTType.jpeg
        guard let d = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(d, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        CGImageDestinationFinalize(d)
    }

    /// Labelled grid of pictures.
    static func sheet(_ items: [(String, CGImage)], columns: Int, name: String, cell width: Int = 300) {
        guard let first = items.first?.1 else { return }
        let height = width * first.height / first.width, label = 20, rows = (items.count + columns - 1) / columns, w = columns * (width + 6) + 6, h = rows * (height + label + 6) + 6
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(gray: 0.13, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.interpolationQuality = .high
        for (i, item) in items.enumerated() {
            let x = 6 + (i % columns) * (width + 6), top = 6 + (i / columns) * (height + label + 6), y = h - top - height
            checker(ctx, CGRect(x: x, y: y, width: width, height: height))
            ctx.draw(item.1, in: CGRect(x: x, y: y, width: width, height: height))
            text(ctx, item.0, x: Double(x) + 3, y: Double(y - 15), size: 13)
        }
        save(ctx.makeImage()!, name)
    }

    private static func checker(_ ctx: CGContext, _ r: CGRect) {
        ctx.saveGState(); ctx.clip(to: r)
        for j in 0...Int(r.height / 12) { for i in 0...Int(r.width / 12) { ctx.setFillColor(gray: (i + j) % 2 == 0 ? 0.32 : 0.42, alpha: 1); ctx.fill(CGRect(x: r.minX + Double(i) * 12, y: r.minY + Double(j) * 12, width: 12, height: 12)) } }
        ctx.restoreGState()
    }

    static func text(_ ctx: CGContext, _ s: String, x: Double, y: Double, size: Double, color: CGColor = CGColor(gray: 0.95, alpha: 1)) {
        let a = NSAttributedString(string: s, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, size, nil), NSAttributedString.Key(kCTForegroundColorAttributeName as String): color])
        ctx.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(CTLineCreateWithAttributedString(a), ctx)
    }
}

func metric(_ name: String, _ value: Any) { print("METRIC \(name) = \(value)") }

/// Test material that is drawn by code, so every run uses the same pictures.
final class Bench {
    static let shared: Bench = { do { return try Bench() } catch { fatalError("No test bench: \(error)") } }()
    let folder: URL
    let gpu: GPU
    let photo: Asset
    let map: Asset
    let lut: Asset
    let green: Asset
    /// A figure, text and soft shapes on nothing, for effects that work on outlines.
    let cutout: Asset
    /// A figure with a rim of background color, as a poor key leaves it.
    let fringe: Asset

    init() throws {
        let place = FileManager.default.temporaryDirectory.appendingPathComponent("bench-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        folder = place
        guard let g = GPU.shared else { throw RenderError.noDevice }
        gpu = g
        func picture(_ name: String, _ w: Int, _ h: Int, _ draw: (CGContext) -> Void) throws -> Asset {
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            draw(ctx)
            let d = CGImageDestinationCreateWithURL(place.appendingPathComponent(name) as CFURL, UTType.png.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(d, ctx.makeImage()!, nil); CGImageDestinationFinalize(d)
            var a = Asset(name: name, kind: .image, fileName: name)
            a.width = w; a.height = h
            return a
        }
        photo = try picture("photo.png", 1280, 720) { Self.scene($0, 1280, 720) }
        map = try picture("map.png", 640, 360) { ctx in
            for i in 0..<640 { ctx.setFillColor(gray: 0.5 + 0.5 * sin(Double(i) / 40), alpha: 1); ctx.fill(CGRect(x: i, y: 0, width: 1, height: 360)) }
            // Colored, so that effects which read one channel of this picture can be told apart.
            for i in 0..<8 { ctx.setFillColor(Self.color(i % 2 == 0 ? 1 : 0, i % 3 == 0 ? 1 : 0.1, i % 4 < 2 ? 0.9 : 0, 0.7)); ctx.fillEllipse(in: CGRect(x: 40 + i * 72, y: 110, width: 60, height: 140)) }
        }
        green = try picture("green.png", 1280, 720) { ctx in
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            ctx.setFillColor(CGColor(colorSpace: space, components: [0.13, 0.7, 0.24, 1])!); ctx.fill(CGRect(x: 0, y: 0, width: 1280, height: 720))
            Self.figure(ctx, 640, 0, 1.6)
        }
        cutout = try picture("cutout.png", 1280, 720) { ctx in
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            Self.figure(ctx, 330, 60, 1.5)
            Out.text(ctx, "Flux", x: 640, y: 400, size: 190, color: CGColor(colorSpace: space, components: [0.98, 0.8, 0.25, 1])!)
            ctx.setFillColor(CGColor(colorSpace: space, components: [0.2, 0.6, 0.95, 1])!); ctx.fillEllipse(in: CGRect(x: 690, y: 90, width: 210, height: 210))
            ctx.setFillColor(CGColor(colorSpace: space, components: [0.9, 0.2, 0.4, 0.5])!); ctx.fill(CGRect(x: 980, y: 110, width: 180, height: 170))
            let fade = CGGradient(colorsSpace: space, colors: [CGColor(colorSpace: space, components: [1, 1, 1, 1])!, CGColor(colorSpace: space, components: [1, 1, 1, 0])!] as CFArray, locations: [0, 1])!
            ctx.drawRadialGradient(fade, startCenter: CGPoint(x: 1120, y: 590), startRadius: 0, endCenter: CGPoint(x: 1120, y: 590), endRadius: 90, options: [])
        }
        fringe = try picture("fringe.png", 1280, 720) { ctx in
            for i in 0..<16 { let a = Double(i) * .pi / 8; ctx.saveGState(); ctx.setShadow(offset: CGSize(width: cos(a) * 4, height: sin(a) * 4), blur: 2, color: CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [0.1, 0.9, 0.2, 0.6])!); ctx.beginTransparencyLayer(auxiliaryInfo: nil); Self.figure(ctx, 640, 0, 1.6); ctx.endTransparencyLayer(); ctx.restoreGState() }
        }
        var cube = "TITLE \"test\"\nLUT_3D_SIZE 9\n"
        for b in 0..<9 { for g in 0..<9 { for r in 0..<9 { cube += "\(1 - Double(r) / 8) \(Double(g) / 8 * 0.8) \(Double(b) / 8)\n" } } }
        try cube.write(to: place.appendingPathComponent("look.cube"), atomically: true, encoding: .utf8)
        lut = Asset(name: "look", kind: .lut, fileName: "look.cube")
    }

    private static func color(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor { CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [r, g, b, a])! }

    static func figure(_ c: CGContext, _ x: Double, _ y: Double, _ s: Double) {
        c.saveGState(); c.translateBy(x: x, y: y); c.scaleBy(x: s, y: s)
        c.setFillColor(color(0.16, 0.22, 0.5)); c.addPath(CGPath(roundedRect: CGRect(x: -85, y: -40, width: 170, height: 230), cornerWidth: 60, cornerHeight: 60, transform: nil)); c.fillPath()
        c.setFillColor(color(0.85, 0.62, 0.5)); c.fill(CGRect(x: -22, y: 170, width: 44, height: 50)); c.fillEllipse(in: CGRect(x: -52, y: 200, width: 104, height: 130))
        c.setFillColor(color(0.2, 0.11, 0.07)); c.fillEllipse(in: CGRect(x: -58, y: 262, width: 116, height: 84))
        c.setFillColor(color(1, 1, 1)); c.fillEllipse(in: CGRect(x: -30, y: 258, width: 20, height: 13)); c.fillEllipse(in: CGRect(x: 10, y: 258, width: 20, height: 13))
        c.setFillColor(color(0.1, 0.1, 0.12)); c.fillEllipse(in: CGRect(x: -23, y: 260, width: 9, height: 9)); c.fillEllipse(in: CGRect(x: 16, y: 260, width: 9, height: 9))
        c.setFillColor(color(0.7, 0.25, 0.25)); c.fillEllipse(in: CGRect(x: -16, y: 222, width: 32, height: 9))
        c.restoreGState()
    }

    /// Sky, sun, hills, a figure, fine texture, hard edges and saturated colors: something for every effect to work on.
    static func scene(_ c: CGContext, _ w: Double, _ h: Double) {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let sky = CGGradient(colorsSpace: space, colors: [color(0.98, 0.72, 0.45), color(0.42, 0.55, 0.82), color(0.1, 0.17, 0.4)] as CFArray, locations: [0, 0.45, 1])!
        c.drawLinearGradient(sky, start: CGPoint(x: 0, y: h * 0.35), end: CGPoint(x: 0, y: h), options: [.drawsBeforeStartLocation])
        c.setFillColor(color(1, 0.98, 0.88)); c.fillEllipse(in: CGRect(x: w * 0.68, y: h * 0.62, width: 110, height: 110))
        for (i, k) in [(0.36, color(0.32, 0.36, 0.52)), (0.29, color(0.2, 0.3, 0.32)), (0.2, color(0.1, 0.18, 0.13))].enumerated() {
            c.beginPath(); c.move(to: .zero)
            for x in stride(from: 0.0, through: w, by: 8) { c.addLine(to: CGPoint(x: x, y: h * k.0 + sin(x / (90 + Double(i) * 47) + Double(i) * 2) * 46 + sin(x / 23 + Double(i)) * 7)) }
            c.addLine(to: CGPoint(x: w, y: 0)); c.closePath(); c.setFillColor(k.1); c.fillPath()
        }
        var seed: UInt32 = 7
        func r() -> Double { seed = seed &* 1664525 &+ 1013904223; return Double(seed >> 8) / Double(1 << 24) }
        for _ in 0..<900 { c.setFillColor(color(0.14 + r() * 0.2, 0.28 + r() * 0.3, 0.1 + r() * 0.1)); c.fill(CGRect(x: r() * w, y: r() * h * 0.16, width: 2, height: 8 + r() * 14)) }
        for i in 0..<6 { c.setFillColor(color(0.24, 0.2, 0.22)); let x = w * 0.74 + Double(i) * 44; c.fill(CGRect(x: x, y: h * 0.16, width: 38, height: 90 + Double((i * 53) % 90))); c.setFillColor(color(1, 0.86, 0.5)); for q in 0..<8 { c.fill(CGRect(x: x + 6 + Double(q % 2) * 15, y: h * 0.16 + 12 + Double(q / 2) * 20, width: 9, height: 11)) } }
        figure(c, w * 0.33, 0, 1.35)
        for (i, k) in [color(0.9, 0.12, 0.14), color(0.98, 0.8, 0.1), color(0.1, 0.68, 0.3), color(0.1, 0.4, 0.92), color(0.72, 0.2, 0.8)].enumerated() { c.setFillColor(k); c.fillEllipse(in: CGRect(x: 40 + Double(i) * 52, y: h - 86, width: 44, height: 44)) }
        for i in 0..<14 { c.setFillColor(gray: i % 2 == 0 ? 0.95 : 0.05, alpha: 1); c.fill(CGRect(x: 40 + Double(i) * 8, y: 34, width: 8, height: 60)) }
        Out.text(c, "FLUXORA 24", x: w * 0.5, y: h - 84, size: 50, color: color(1, 1, 1))
    }

    // MARK: Projects

    /// What an effect is tried on.
    enum Scene: CaseIterable { case full, cutout, moving, noisy, green, fringe }

    /// Composition whose main layer is the scene with things moving in it, plus a map layer for effects that need one.
    func effectProject(width: Int = 640, height: Int = 360, still: Bool = false, _ scene: Scene = .full) -> (Project, layer: UUID) {
        var inner = Composition(name: "Scene", width: width, height: height, fps: 30, duration: 4)
        let c = inner.size / 2, picture = scene == .green ? green : scene == .cutout ? cutout : scene == .fringe ? fringe : photo
        var back = Layer(name: "Photo", content: .image(picture.id), duration: 4, transform: Transform(anchor: [Double(picture.width) / 2, Double(picture.height) / 2, 0], position: [c.x, c.y, 0]))
        let k = Double(width) / Double(picture.width) * 100
        back.transform.scale = Property([k, k, 100])
        if scene == .moving {
            // The whole view pans, as it would with a camera in the hand.
            back.transform.scale = Property([k * 1.4, k * 1.4, 100])
            back.transform.position = Property([c.x, c.y, 0], keyframes: [Keyframe(time: 0, value: [c.x - 110, c.y - 20, 0]), Keyframe(time: 1, value: [c.x + 110, c.y + 20, 0]), Keyframe(time: 2, value: [c.x - 110, c.y, 0]), Keyframe(time: 4, value: [c.x + 110, c.y, 0])])
        }
        if scene == .noisy, let grain = EffectCatalog.spec("detail.noise") { back.effects = [grain.makeInstance()] }
        inner.layers = [back]
        if !still {
            var ball = Layer(name: "Ball", content: .solid(SolidContent(width: 70, height: 70, color: [1, 0.35, 0.05, 1])), duration: 4, transform: Transform(anchor: [35, 35, 0], position: [100, 250, 0]))
            ball.transform.position = Property([100, 250, 0], keyframes: [Keyframe(time: 0, value: [40, 250, 0]), Keyframe(time: 4, value: [1400, 210, 0])])
            ball.masks = [Mask(name: "Round", path: .ellipse(center: [35, 35], radius: [34, 34]))]
            inner.layers.insert(ball, at: 0)
        }
        var comp = Composition(name: "Main", width: width, height: height, fps: 30, duration: 4)
        comp.background = [0, 0, 0, 0]
        let main = Layer(name: "Main", content: .composition(inner.id), duration: 4, transform: Transform(anchor: [c.x, c.y, 0], position: [c.x, c.y, 0]))
        var other = Layer(name: "Map", content: .image(map.id), duration: 4, transform: Transform(anchor: [320, 180, 0], position: [c.x, c.y, 0]))
        other.isVisible = false
        comp.layers = [main, other]
        var p = Project(name: "Effects", composition: comp)
        p.compositions.append(inner)
        p.assets = [photo, map, lut, green, cutout, fringe]
        return (p, main.id)
    }

    func instance(_ spec: EffectSpec, map layer: UUID) -> EffectInstance {
        var e = spec.makeInstance()
        for p in spec.params {
            if p.kind == .layer { e.layerRefs[p.id] = layer }
            if p.kind == .lut { e.assetRefs[p.id] = lut.id }
        }
        // Transitions run past 45 % at the moment that is looked at, so their motion blur shows too.
        if e.params["completion"] != nil { e.params["completion"] = Property([45], keyframes: [Keyframe(time: 0.6, value: [0]), Keyframe(time: 1.7111, value: [100])]) }
        for (id, value) in Self.demo[spec.id] ?? [:] { e.params[id] = Property(value) }
        return e
    }

    /// Settings for effects that change nothing until they are adjusted, which is how such tools have to start.
    static let demo: [String: [String: [Double]]] = [
        "matte.set": ["channel": [1]], "utility.transform": ["scaleX": [70], "scaleY": [70], "rotation": [12]], "utility.crop": ["left": [12], "right": [18], "top": [10]], "utility.offset": ["x": [35], "y": [12]],
        "utility.channels": ["r": [2], "b": [0]], "utility.alphalevels": ["black": [30], "gamma": [0.6]], "color.curves": ["master": [0, 0, 0.3, 0.16, 0.7, 0.86, 1, 1]], "color.legal": ["high": [80], "saturation": [35]],
        "distort.mesh": ["p4": [0.62, 0.38], "p1": [0.5, 0.12]], "distort.corner": ["tl": [0.12, 0.1], "br": [0.9, 0.82]], "stylize.tile": ["width": [45], "height": [45]],
    ]
    /// The scene that shows best what an effect is for.
    static func scene(for id: String) -> Scene {
        switch id {
        case "matte.chroma", "matte.spill": return .green
        case "matte.defringe": return .fringe
        case "detail.temporal", "detail.denoise", "detail.dust": return .noisy
        case "blur.optical", "glitch.interlace", "glitch.datamosh": return .moving
        case "glow.rim", "glow.outer", "glow.inner", "glow.aura", "matte.choke", "matte.feather", "matte.solid", "matte.invert", "stylize.stroke", "stylize.shadow", "stylize.inner", "stylize.longshadow", "stylize.bevel", "stylize.extrude", "utility.alphalevels": return .cutout
        default: return id.hasPrefix("time.") ? .moving : .full
        }
    }
}

/// Reacts like a steady beat, for effects that listen to sound.
final class FakeMeter: AudioMeter {
    func amplitude(at time: Double, comp: UUID, layer: UUID?) -> Double { 0.5 + 0.5 * sin(time * 12) }
    func spectrum(at time: Double, bands: Int, comp: UUID, layer: UUID?) -> [Float] { (0..<bands).map { Float(0.55 + 0.45 * sin(time * 9 + Double($0) * 0.8)) } }
    func waveform(at time: Double, count: Int, comp: UUID, layer: UUID?) -> [Float] { (0..<count).map { Float(0.7 * sin(time * 30 + Double($0) * 0.21)) } }
}
