import CoreGraphics
import CoreVideo
import Foundation
import Metal
import simd
import FluxoraCore

public struct RenderSettings: Equatable, Sendable {
    /// Output pixels per composition pixel.
    public var scale = 1.0
    /// Exports use more samples, original media and no guide layers.
    public var isFinal = false
    public var usesProxies = true
    public var motionBlur = true
    /// Multiplies the number of motion blur samples.
    public var blurQuality = 1.0
    /// Replaces the quality chosen on each clip.
    public var flowQuality: Int?
    public var linearLight: Bool?
    public init() {}

    public static func preview(scale: Double) -> RenderSettings { var s = RenderSettings(); s.scale = scale; return s }
    public static func final(scale: Double = 1) -> RenderSettings { var s = RenderSettings(); s.scale = scale; s.isFinal = true; s.usesProxies = false; return s }
}

/// Sound measurements for effects and expressions that react to audio.
public protocol AudioMeter: AnyObject {
    /// Loudness 0...1 of one layer, or of the whole composition.
    func amplitude(at time: Double, comp: UUID, layer: UUID?) -> Double
    func spectrum(at time: Double, bands: Int, comp: UUID, layer: UUID?) -> [Float]
    func waveform(at time: Double, count: Int, comp: UUID, layer: UUID?) -> [Float]
}

/// Mirrors QuadUniforms in Compositing.metal.
private struct QuadUniforms {
    var toClip: simd_float4x4
    var toWorld: simd_float4x4
    var rect: SIMD4<Float>
    var eye: SIMD4<Float>
    var material: SIMD4<Float>
    var weight: SIMD4<Float>
}

struct LightUniform {
    var position: SIMD4<Float>
    var direction: SIMD4<Float>
    var color: SIMD4<Float>
    var cone: SIMD4<Float>

    init(_ l: LightState) {
        position = SIMD4(SIMD3<Float>(l.position), Float(l.kind.rawValue))
        direction = SIMD4(SIMD3<Float>(l.direction), Float(l.falloffRadius))
        color = SIMD4(SIMD3<Float>(l.color), 1)
        let outer = l.coneAngle / 2 * .pi / 180, inner = outer * (1 - min(max(l.coneFeather / 100, 0), 1))
        cone = SIMD4(Float(cos(outer)), Float(cos(inner)), 0, 0)
    }
}

private struct CompositeUniforms { var mode, matte, linear, keepAlpha: Int32; var opacity, seed: Float }

extension simd_float4x4 {
    init(_ m: simd_double4x4) { self.init(columns: (SIMD4<Float>(m.columns.0), SIMD4<Float>(m.columns.1), SIMD4<Float>(m.columns.2), SIMD4<Float>(m.columns.3))) }
}

/// One composition at one moment.
struct Stage {
    let comp: Composition
    let ev: Evaluator
    let time: Double
    let scale: Double
    let width: Int
    let height: Int
    let camera: CameraState
    let lights: [LightState]
    var raster: Vec2 { Vec2(Double(width), Double(height)) }
}

/// Keeps finished pictures up to a memory limit, oldest out first.
final class SurfaceCache {
    private var items: [String: (image: LayerImage, bytes: Int, used: Int)] = [:]
    private var bytes = 0, clock = 0
    var limit: Int
    init(limit: Int) { self.limit = limit }

    subscript(_ key: String) -> LayerImage? {
        get { guard items[key] != nil else { return nil }; clock += 1; items[key]!.used = clock; return items[key]!.image }
        set {
            if let old = items.removeValue(forKey: key) { bytes -= old.bytes }
            guard let image = newValue else { return }
            clock += 1
            let size = image.surface.texture.allocatedSize
            items[key] = (image, size, clock); bytes += size
            while bytes > limit, items.count > 1, let oldest = items.min(by: { $0.value.used < $1.value.used }) { bytes -= oldest.value.bytes; items[oldest.key] = nil }
        }
    }
    func removeAll() { items.removeAll(); bytes = 0 }
}

/// Turns a project into pictures. The preview, the exporter and the thumbnails each own one, and all of them run exactly
/// this code, so what plays in the editor is what lands in the file.
///
/// Use one renderer from one thread at a time.
public final class Renderer {
    public let gpu: GPU
    let pool: TexturePool
    let flow: FlowEngine
    let engine = ExpressionEngine()
    var pass: Pass!
    var library: MediaLibrary
    let rasters = SurfaceCache(limit: 140 << 20)
    let clips = SurfaceCache(limit: 120 << 20)
    var evaluators: [UUID: Evaluator] = [:]
    var movement: [UUID: (hash: Int, varies: Bool)] = [:]
    var tables: [UUID: MTLTexture] = [:]
    var subjects: [(key: String, mask: Surface)] = []
    var depthTargets: (color: MTLTexture, depth: MTLTexture)?
    var meshes = MeshCache()
    /// How many nested "show me another moment" requests are running.
    var timeDepth = 0
    var nesting = 0
    var currentComp: UUID?
    var interpolator: AnyObject?
    var interpolatorFailed = false
    public weak var audio: AudioMeter?
    public var settings = RenderSettings()
    /// Files that could not be used for the last frame.
    public private(set) var missing: Set<UUID> = []
    public private(set) var problems: [String] = []

    public var project: Project {
        didSet {
            evaluators.removeAll()
            if project.assets != oldValue.assets { library.assetsChanged(); tables.removeAll() }
        }
    }

    public init(gpu: GPU, project: Project, mediaFolder: URL) {
        self.gpu = gpu; self.project = project
        pool = TexturePool(device: gpu.device)
        flow = FlowEngine(gpu)
        library = MediaLibrary(folder: mediaFolder)
    }

    /// Gives back memory after a system warning or when the app leaves the screen.
    public func releaseMemory() {
        rasters.removeAll(); clips.removeAll(); subjects.removeAll(); flow.forget(); library.trim(); depthTargets = nil; meshes = MeshCache(); interpolator = nil; pool.drain()
    }

    // MARK: Frames

    /// A finished picture with transparency, before the background is added.
    public func frame(_ compID: UUID, at time: Double) throws -> Surface {
        guard let comp = project.composition(compID) else { throw RenderError.commandFailed("The composition no longer exists.") }
        missing.removeAll(); problems.removeAll()
        timeDepth = 0; nesting = 0
        let p = try Pass(gpu, pool: pool)
        pass = p
        defer { pass = nil }
        let s = try render(comp, at: time, scale: settings.scale)
        try p.flush()
        return s
    }

    /// Renders into a pixel buffer and waits until it is complete.
    public func render(_ compID: UUID, at time: Double, into buffer: CVPixelBuffer, keepsAlpha: Bool = false) throws {
        guard let comp = project.composition(compID) else { throw RenderError.commandFailed("The composition no longer exists.") }
        let picture = try frame(compID, at: time), p = try Pass(gpu, pool: pool), half = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_64RGBAHalf
        guard let t = gpu.texture(from: buffer, plane: 0, format: half ? .rgba16Float : .bgra8Unorm, keptBy: p) else { throw RenderError.outOfMemory }
        // Video with alpha is stored premultiplied.
        try p.writeOutput(picture, to: t, background: keepsAlpha ? .zero : SIMD4(comp.background), dither: !half, straighten: false)
        try p.finish()
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        if keepsAlpha { CVBufferSetAttachment(buffer, kCVImageBufferAlphaChannelModeKey, kCVImageBufferAlphaChannelMode_PremultipliedAlpha, .shouldPropagate) }
    }

    /// Still picture for thumbnails, frame export and tests.
    public func image(_ compID: UUID, at time: Double, keepsAlpha: Bool = false) throws -> CGImage {
        guard let comp = project.composition(compID) else { throw RenderError.commandFailed("The composition no longer exists.") }
        return try cgImage(try frame(compID, at: time), background: keepsAlpha ? .zero : SIMD4(comp.background))
    }

    func cgImage(_ s: Surface, background: SIMD4<Double>) throws -> CGImage {
        let p = try Pass(gpu, pool: pool), out = try p.surface(s.width, s.height, .rgba8Unorm), row = (s.width * 4 + 255) & ~255
        try p.writeOutput(s, to: out.texture, background: background, dither: false, straighten: false)
        guard let b = gpu.device.makeBuffer(length: row * s.height, options: .storageModeShared) else { throw RenderError.outOfMemory }
        p.blit { $0.copy(from: out.texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: s.width, height: s.height, depth: 1), to: b, destinationOffset: 0, destinationBytesPerRow: row, destinationBytesPerImage: row * s.height) }
        try p.finish()
        guard let data = CGDataProvider(data: Data(bytes: b.contents(), count: row * s.height) as CFData),
              let image = CGImage(width: s.width, height: s.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: row, space: sRGB,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: data, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { throw RenderError.outOfMemory }
        return image
    }

    func note(missing id: UUID, _ message: String? = nil) { missing.insert(id); if let message { note(problem: message) } }
    func note(problem: String) { if !problems.contains(problem) { problems.append(problem) } }

    // MARK: Compositions

    func evaluator(_ comp: Composition) -> Evaluator {
        if let e = evaluators[comp.id] { return e }
        let e = Evaluator(project: project, comp: comp, engine: engine)
        e.audioAmplitude = { [weak self] id, t in self?.audio?.amplitude(at: t, comp: comp.id, layer: id) ?? 0 }
        evaluators[comp.id] = e
        return e
    }

    func stage(_ comp: Composition, at time: Double, scale: Double) -> Stage {
        let ev = evaluator(comp)
        return Stage(comp: comp, ev: ev, time: time, scale: scale, width: max(1, Int((Double(comp.width) * scale).rounded())), height: max(1, Int((Double(comp.height) * scale).rounded())),
                     camera: ev.camera(at: time), lights: Array(ev.lights(at: time).prefix(8)))
    }

    func render(_ comp: Composition, at time: Double, scale: Double) throws -> Surface {
        let outer = currentComp
        currentComp = comp.id
        defer { currentComp = outer }
        let s = stage(comp, at: time, scale: scale), empty = try pass.surface(s.width, s.height)
        pass.clear(empty)
        return try draw(visibleLayers(s), s, onto: empty)
    }

    /// Indices from bottom to top, with neighbouring 3D layers ordered by distance from the camera.
    func visibleLayers(_ s: Stage, below limit: Int? = nil) -> [Int] {
        let layers = s.comp.layers, solo = layers.contains { $0.isSolo }
        let shown = layers.indices.reversed().filter { i in
            let l = layers[i]
            return l.isVisible && l.isActive(at: s.time) && (!solo || l.isSolo) && !(l.isGuide && settings.isFinal) && i > (limit ?? -1)
        }
        var out: [Int] = [], run: [(index: Int, depth: Double)] = []
        func close() { out += run.enumerated().sorted { ($0.element.depth, -$0.offset) > ($1.element.depth, -$1.offset) }.map(\.element.index); run.removeAll() }
        for i in shown {
            let l = layers[i]
            guard l.is3D, l.content.isVisual else {
                if l.content.isVisual || l.content == .adjustment { close(); out.append(i) }
                continue
            }
            let c = project.size(of: l, in: s.comp) / 2, p = s.ev.screenMatrix(l, at: s.time, camera: s.camera) * SIMD4(c.x, c.y, 0, 1)
            run.append((i, p.w))
        }
        close()
        return out
    }

    func draw(_ order: [Int], _ s: Stage, onto start: Surface) throws -> Surface {
        var picture = start
        for i in order {
            picture = try drawLayer(i, s, onto: picture)
            try pass.flushIfNeeded()
        }
        return picture
    }

    private func drawLayer(_ i: Int, _ s: Stage, onto below: Surface) throws -> Surface {
        let layer = s.comp.layers[i], opacity = min(max(s.ev.scalar(layer.transform.opacity, layer, at: s.time) / 100, 0), 1)
        guard opacity > 0 else { return below }
        if case .adjustment = layer.content { return try adjust(i, s, below, opacity: opacity) }
        let linear = settings.linearLight ?? s.comp.blendsInLinearLight
        let samples = blurSamples(layer, s), late = layer.effectsEnabled && layer.effectsAfterTransform.contains { $0.isEnabled }
        // Most layers can be drawn straight onto the picture by the GPU's own blending.
        if layer.blendMode == .normal, layer.matte == nil, !layer.preservesTransparency, !linear, samples.count == 1, !late, !layer.isSpatial, defocus(layer, s) < 0.4 {
            guard let image = try layerImage(layer, s) else { return below }
            try drawQuads(image, layer, s, times: samples, weight: opacity, onto: below, clear: false)
            return below
        }
        guard let placed = try placedLayer(layer, s, samples: samples) else {
            // A stencil without any pixels still hides everything below it.
            guard layer.blendMode == .stencilAlpha || layer.blendMode == .stencilLuma else { return below }
            let empty = try pass.surface(like: below)
            pass.clear(empty)
            return empty
        }
        return try composite(below, placed, layer, s, opacity: opacity, linear: linear)
    }

    private func composite(_ below: Surface, _ placed: Surface, _ layer: Layer, _ s: Stage, opacity: Double, linear: Bool) throws -> Surface {
        let matte = try matteImage(layer, s), out = try pass.surface(like: below)
        let u = CompositeUniforms(mode: Int32(layer.blendMode.rawValue), matte: matte == nil ? -1 : Int32(layer.matte!.mode.rawValue), linear: linear ? 1 : 0,
                                  keepAlpha: layer.preservesTransparency ? 1 : 0, opacity: Float(opacity), seed: Float((s.time * s.comp.fps).rounded()))
        try pass.dispatch("compositeLayer", [below.texture, placed.texture, (matte ?? placed).texture], to: out.texture, value: u)
        return out
    }

    /// The matte layer drawn in place. A matte that is missing or not on screen right now hides the layer, like an empty picture would.
    private func matteImage(_ layer: Layer, _ s: Stage) throws -> Surface? {
        guard let link = layer.matte, let source = s.ev.layer(link.layerID), source.id != layer.id else { return nil }
        let empty = { () throws -> Surface in let e = try self.pass.surface(s.width, s.height); self.pass.clear(e); return e }
        guard source.isActive(at: s.time), source.content.isVisual, let placed = try placedLayer(source, s, samples: blurSamples(source, s)) else { return try empty() }
        let opacity = min(max(s.ev.scalar(source.transform.opacity, source, at: s.time) / 100, 0), 1)
        return opacity >= 1 ? placed : try pass.fx("fxScaleColor", placed, [Float(opacity)])
    }

    /// A layer in the composition's frame, with its transform, motion blur and late effects.
    func placedLayer(_ layer: Layer, _ s: Stage, samples: [Double]) throws -> Surface? {
        if layer.isSpatial { return try spatialImage(layer, s, effects: layer.effects.count)?.surface }
        guard let image = try layerImage(layer, s) else { return nil }
        var out = try pass.surface(s.width, s.height)
        try drawQuads(image, layer, s, times: samples, weight: 1, onto: out, clear: true)
        let radius = defocus(layer, s)
        if radius >= 0.4 { out = try pass.fx("fxLensBlur", out, [Float(radius), 7, 15, 25, 80, 60]) }
        let late = layer.effectsAfterTransform
        if layer.effectsEnabled, late.contains(where: \.isEnabled) {
            let start = late.startIndex
            out = try applyEffects(late, to: LayerImage(surface: out, origin: .zero, scale: s.scale), layer, s, frame: s.comp.size, visible: nil) { k, moment, target in
                let earlier = self.stage(s.comp, at: moment, scale: s.scale)
                var cut = layer
                cut.effects = Array(layer.effects.prefix(start + k)); cut.transformStage = start
                return try self.placedLayer(cut, earlier, samples: self.blurSamples(layer, earlier))
            }.surface
        }
        return out
    }

    // MARK: Drawing

    /// Moments inside the shutter to average. One entry means no blur.
    func blurSamples(_ layer: Layer, _ s: Stage) -> [Double] {
        let b = s.comp.motionBlur
        guard layer.motionBlur, b.isEnabled, settings.motionBlur, b.shutterAngle > 0 else { return [s.time] }
        let open = b.shutterAngle / 360 / s.comp.fps, start = s.time + b.shutterPhase / 360 / s.comp.fps
        var travel = s.ev.travel(of: layer, size: project.size(of: layer, in: s.comp), from: start, to: start + open) * s.scale
        if layer.isSpatial { travel = max(travel, 24) }
        guard travel > 0.5 else { return [s.time] }
        let most = Double(b.samples) * settings.blurQuality * (settings.isFinal ? 2 : 0.5), n = max(2, Int(min(travel / (settings.isFinal ? 1.2 : 3), most).rounded(.up)))
        return (0..<n).map { start + open * (Double($0) + 0.5) / Double(n) }
    }

    /// Radius in output pixels of an out of focus point at the layer's centre.
    private func defocus(_ layer: Layer, _ s: Stage) -> Double {
        let c = s.camera
        guard c.depthOfField, layer.is3D, c.aperture > 0 else { return 0 }
        let m = project.size(of: layer, in: s.comp) / 2, depth = (s.ev.screenMatrix(layer, at: s.time, camera: c) * SIMD4(m.x, m.y, 0, 1)).w, focus = max(c.focusDistance, 1)
        guard depth > 1 else { return 0 }
        return min(c.aperture * abs(depth - focus) / depth * c.zoom / focus * c.blurLevel / 100 / 2, 150) * s.scale
    }

    private func drawQuads(_ image: LayerImage, _ layer: Layer, _ s: Stage, times: [Double], weight: Double, onto target: Surface, clear: Bool) throws {
        let pipeline = try gpu.renderPipeline(vertex: "quadVertex", fragment: "quadFragment", blend: times.count > 1 ? .add : .over)
        let clip = SpatialPlacement.clip(s.comp.size), size = image.extent
        let lit = layer.is3D && layer.material.acceptsLights && !s.lights.isEmpty
        let lights = s.lights.map(LightUniform.init), k = LayerValues(evaluator: s.ev, layer: layer, compTime: s.time), m = layer.material
        let material = lit ? SIMD4<Float>(Float(k.s(m.ambient) / 100), Float(k.s(m.diffuse) / 100), Float(k.s(m.specular) / 100), Float(max(k.s(m.shininess), 0.1) * 4)) : .zero
        let metal: Float = lit ? Float(k.s(m.metal) / 100) : 0
        pass.render(to: target.texture, clear: clear ? .zero : nil) { e in
            e.setRenderPipelineState(pipeline)
            e.setFragmentTexture(image.surface.texture, index: 0)
            if lights.isEmpty { var none = SIMD4<Float>.zero; e.setFragmentBytes(&none, length: 16, index: 1) }
            else { lights.withUnsafeBytes { e.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) } }
            for t in times {
                let camera = layer.is3D && times.count > 1 ? s.ev.camera(at: t) : s.camera
                let screen = s.ev.screenMatrix(layer, at: t, camera: camera)
                // One output pixel of extra border gives the soft edge room outside the layer.
                let grow = 1.5 / max(Self.stretch(screen, size, origin: image.origin) * s.scale, 1e-4)
                var u = QuadUniforms(toClip: simd_float4x4(clip * screen), toWorld: simd_float4x4(s.ev.worldMatrix(layer, at: t)),
                                     rect: SIMD4(Float(image.origin.x), Float(image.origin.y), Float(size.x), Float(size.y)),
                                     eye: SIMD4(SIMD3<Float>(camera.position), lit ? 1 : 0), material: material,
                                     weight: SIMD4(Float(weight / Double(times.count)), metal, Float(lights.count), Float(min(grow, max(size.x, size.y)))))
                e.setVertexBytes(&u, length: MemoryLayout<QuadUniforms>.stride, index: 0)
                e.setFragmentBytes(&u, length: MemoryLayout<QuadUniforms>.stride, index: 0)
                e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
        }
    }

    /// Largest enlargement of the layer anywhere on screen, in composition pixels per layer pixel.
    static func stretch(_ m: simd_double4x4, _ size: Vec2, origin: Vec2 = .zero) -> Double {
        var best = 0.0
        for c in [Vec2(0, 0), Vec2(1, 0), Vec2(0, 1), Vec2(1, 1), Vec2(0.5, 0.5)] {
            let p = origin + c * size, h = m * SIMD4(p.x, p.y, 0, 1)
            guard h.w > 1e-3 else { best = max(best, 1); continue }
            for d in [m.columns.0, m.columns.1] {
                let x = (d.x * h.w - h.x * d.w) / (h.w * h.w), y = (d.y * h.w - h.y * d.w) / (h.w * h.w)
                best = max(best, (x * x + y * y).squareRoot())
            }
        }
        return best
    }

    // MARK: Adjustment layers

    private func adjust(_ i: Int, _ s: Stage, _ below: Surface, opacity: Double) throws -> Surface {
        let layer = s.comp.layers[i]
        guard layer.effectsEnabled, layer.effects.contains(where: \.isEnabled) else { return below }
        let changed = try applyEffects(layer.effects[...], to: LayerImage(surface: below, origin: .zero, scale: s.scale), layer, s, frame: s.comp.size, visible: nil) { k, moment, _ in
            // Earlier moments need everything under this layer drawn again.
            let earlier = self.stage(s.comp, at: min(max(moment, 0), s.comp.duration), scale: s.scale)
            var picture = try self.render(under: i, earlier)
            if k > 0 { picture = try self.applyEffects(layer.effects.prefix(k), to: LayerImage(surface: picture, origin: .zero, scale: s.scale), layer, earlier, frame: s.comp.size, visible: nil) { _, _, _ in nil }.surface }
            return picture
        }.surface
        let m = s.ev.screenMatrix(layer, at: s.time, camera: s.camera), corners = [Vec2(0, 0), Vec2(s.comp.size.x, 0), s.comp.size, Vec2(0, s.comp.size.y)]
        let moved = corners.contains { simd_distance(m.project($0), $0) > 0.01 }
        let masked = layer.masks.contains { $0.mode != .none }
        if !moved, !masked, layer.matte == nil, layer.blendMode == .normal { return opacity >= 1 ? changed : try pass.fx("fxMix", below, aux: changed, [Float(opacity)]) }

        // The layer's own frame, cut by its masks, decides where the result shows.
        var frame = LayerImage(surface: try pass.surface(s.width, s.height), origin: .zero, scale: s.scale)
        pass.clear(frame.surface, [1, 1, 1, 1])
        frame = try applyMasks(layer, to: frame, s)
        var coverage = frame.surface
        if moved { coverage = try pass.surface(s.width, s.height); try drawQuads(frame, layer, s, times: [s.time], weight: 1, onto: coverage, clear: true) }
        if layer.blendMode == .normal, layer.matte == nil {
            let out = try pass.surface(like: below)
            try pass.dispatch("mixByCoverage", [below.texture, changed.texture, coverage.texture], to: out.texture, value: Float(opacity))
            return out
        }
        let cut = try pass.surface(like: below)
        let mask = try pass.fx("fxAlphaToGray", coverage, [0])
        try pass.dispatch("multiplyAlpha", [changed.texture, mask.texture], to: cut.texture)
        return try composite(below, cut, layer, s, opacity: opacity, linear: settings.linearLight ?? s.comp.blendsInLinearLight)
    }

    private func render(under i: Int, _ s: Stage) throws -> Surface {
        let empty = try pass.surface(s.width, s.height)
        pass.clear(empty)
        return try draw(visibleLayers(s, below: i), s, onto: empty)
    }
}

extension Layer {
    /// Particles and 3D text are drawn into the composition's frame directly.
    var isSpatial: Bool {
        switch content {
        case .particles, .text3D: return true
        default: return false
        }
    }
}

extension SIMD4 where Scalar == Double {
    init(_ a: [Double]) { self.init(a[0], a[1], a[2], a.count > 3 ? a[3] : 1) }
}
