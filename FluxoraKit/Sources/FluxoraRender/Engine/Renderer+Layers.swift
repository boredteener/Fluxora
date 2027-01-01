import CoreGraphics
import CoreVideo
import Foundation
import Metal
import simd
import FluxoraCore

private struct MaskUniforms { var mode, inverted: Int32; var opacity: Float; var first: Int32 }

extension Renderer {
    /// Raster sizes that layers are prepared at. A small set means zooming does not redraw everything on every frame.
    private static let steps: [Double] = [1.0 / 16, 1.0 / 12, 1.0 / 8, 1.0 / 6, 0.25, 0.375, 0.5, 0.75, 1, 1.5, 2, 3, 4, 6, 8]

    func rasterScale(_ layer: Layer, _ s: Stage) -> Double {
        let size = project.size(of: layer, in: s.comp), need = Self.stretch(s.ev.screenMatrix(layer, at: s.time, camera: s.camera), size) * s.scale
        var top = 1.0
        switch layer.content {
        case .text, .shape: top = 8
        default: break
        }
        return min(Self.steps.first { $0 >= need - 0.004 } ?? top, top)
    }

    // MARK: Layer pictures

    /// The layer's own picture after masks and the first `count` effects, before its transform.
    func layerImage(_ layer: Layer, _ s: Stage, effects count: Int? = nil, scale forced: Double? = nil) throws -> LayerImage? {
        if layer.isSpatial { return try spatialImage(layer, s, effects: count ?? layer.effects.count) }
        let scale = forced ?? rasterScale(layer, s), early = layer.effectsBeforeTransform
        let chosen = layer.effectsEnabled ? early.prefix(count ?? early.count) : []
        guard var image = try source(layer, s, scale: scale) ?? blank(layer, chosen, s, scale) else { return nil }
        image = try applyMasks(layer, to: image, s)
        guard chosen.contains(where: \.isEnabled) else { return image }
        return try applyEffects(chosen, to: image, layer, s, frame: project.size(of: layer, in: s.comp), visible: visibleRect(layer, s)) { k, moment, target in
            guard layer.isActive(at: moment) else { return nil }
            let earlier = self.stage(s.comp, at: moment, scale: s.scale)
            guard let picture = try self.layerImage(layer, earlier, effects: k, scale: target.scale) else { return nil }
            return try self.align(picture, to: target)
        }
    }

    /// Generators can draw on a layer that has no pixels of its own, such as an empty text layer.
    private func blank(_ layer: Layer, _ effects: ArraySlice<EffectInstance>, _ s: Stage, _ scale: Double) throws -> LayerImage? {
        guard effects.contains(where: { $0.isEnabled && EffectCatalog.byID[$0.typeID]?.fillsFrame == true }) else { return nil }
        let size = project.size(of: layer, in: s.comp), p = try pass.surface(Int((size.x * scale).rounded(.up)), Int((size.y * scale).rounded(.up)))
        pass.clear(p)
        return LayerImage(surface: p, origin: .zero, scale: scale)
    }

    private func source(_ layer: Layer, _ s: Stage, scale: Double) throws -> LayerImage? {
        let size = project.size(of: layer, in: s.comp), w = max(1, Int((size.x * scale - 1e-6).rounded(.up))), h = max(1, Int((size.y * scale - 1e-6).rounded(.up)))
        let k = LayerValues(evaluator: s.ev, layer: layer, compTime: s.time)
        switch layer.content {
        case .solid(let c):
            let v = k(c.color), a = v.count > 3 ? v[3] : 1, p = try pass.surface(w, h)
            pass.clear(p, SIMD4(v[0] * a, v[1] * a, v[2] * a, a))
            return LayerImage(surface: p, origin: .zero, scale: scale)
        case .image(let id):
            guard let asset = project.asset(id) else { note(missing: id); return nil }
            let key = "image|\(asset.fileName)|\(scale)"
            if let hit = rasters[key] { return hit }
            do {
                let full = try ImageFile.texture(try library.image(asset), gpu: gpu, pass: pass), out = LayerImage(surface: try pass.resized(full, w, h), origin: .zero, scale: scale)
                rasters[key] = out
                return out
            } catch { note(missing: id, error.localizedDescription); return nil }
        case .video(let id):
            guard let asset = project.asset(id) else { note(missing: id); return nil }
            do { return LayerImage(surface: try videoPicture(layer, asset, s, w, h), origin: .zero, scale: scale) }
            catch let e as MediaError { note(missing: id, e.localizedDescription); return nil }
        case .composition(let id):
            guard let nested = project.composition(id), nesting < 12 else { return nil }
            nesting += 1; defer { nesting -= 1 }
            let t = s.ev.retimeMap(layer).sourceTime(layer.localTime(s.time))
            // The last moment of a composition is just before its end.
            return LayerImage(surface: try render(nested, at: min(t, nested.duration - nested.frameDuration / 2), scale: scale), origin: .zero, scale: scale)
        case .text(let c):
            let font = fontName(c.fontName, c.fontAssetID)
            return try vector(layer, s, scale, extra: font, fixed: c.timedStrings.isEmpty) { VectorDrawing.text(c, k, center: size / 2, fontName: font) }
        case .shape(let c):
            return try vector(layer, s, scale, extra: "", fixed: true) { VectorDrawing.shapes(c, k, center: size / 2) }
        default: return nil
        }
    }

    func fontName(_ name: String, _ id: UUID?) -> String {
        guard let a = project.asset(id) else { return name }
        if let n = FontLibrary.shared.register(library.url(a)) { return n }
        note(missing: a.id)
        return name
    }

    /// Draws text or shapes, and keeps the result while nothing in it moves.
    private func vector(_ layer: Layer, _ s: Stage, _ wanted: Double, extra: String, fixed: Bool, _ make: () -> VectorDrawing?) throws -> LayerImage? {
        let hash = layer.content.hashValue
        if movement[layer.id]?.hash != hash { movement[layer.id] = (hash, Self.moves(layer.content)) }
        let still = fixed && !movement[layer.id]!.varies
        let key = "vector|\(layer.id)|\(hash)|\(extra)|\(wanted)|\(s.comp.width)x\(s.comp.height)|\(still ? "" : "\(layer.localTime(s.time))")"
        if let hit = rasters[key] { return hit }
        guard let drawing = make() else { return nil }
        let size = Vec2(Double(drawing.bounds.width), Double(drawing.bounds.height)), limit = settings.isFinal ? 8192.0 : 3072.0
        let scale = min(wanted, limit / max(size.x, size.y, 1))
        // Whole raster steps keep still text from shimmering when its bounds change slightly.
        let origin = Vec2((Double(drawing.bounds.minX) * scale).rounded(.down) - 1, (Double(drawing.bounds.minY) * scale).rounded(.down) - 1) / scale
        let end = Vec2(Double(drawing.bounds.maxX), Double(drawing.bounds.maxY)), extent = (end - origin) * scale
        let raster = try pass.raster(drawing, origin: origin, scale: scale, width: Int(extent.x.rounded(.up)) + 1, height: Int(extent.y.rounded(.up)) + 1)
        let image = LayerImage(surface: raster, origin: origin, scale: scale)
        rasters[key] = image
        return image
    }

    /// True if any property inside changes over time.
    static func moves(_ value: Any) -> Bool {
        if let p = value as? Property { return p.varies }
        if value is String || value is Double || value is [Double] || value is BezierPath || value is UUID { return false }
        return Mirror(reflecting: value).children.contains { moves($0.value) }
    }

    // MARK: Video

    /// The clip's picture at this moment, with new frames built in between where the clip asks for them.
    private func videoPicture(_ layer: Layer, _ asset: Asset, _ s: Stage, _ w: Int, _ h: Int) throws -> Surface {
        let clip = try library.video(asset, for: layer.id, proxy: settings.usesProxies && !settings.isFinal), info = clip.info
        let map = s.ev.retimeMap(layer), local = layer.localTime(s.time), time = map.sourceTime(local), r = layer.retime
        let i = info.index(at: time), mode = r.mode == .off ? .nearest : r.interpolation
        func picture(_ k: Int) throws -> Surface {
            let key = "\(layer.id)|\(clip.url.lastPathComponent)|\(k)|\(w)x\(h)"
            if let hit = clips[key] { return hit.surface }
            let buffer = try clip.frame(k), sideways = info.rotation.isSideways && !info.isHDR
            // Reading at half size or more keeps every pixel in play; smaller sizes are halved step by step.
            var cw = w, ch = h
            let stored = sideways ? (CVPixelBufferGetHeight(buffer), CVPixelBufferGetWidth(buffer)) : (CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer))
            while cw * 2 < stored.0, ch * 2 < stored.1 { cw *= 2; ch *= 2 }
            var out = try pass.convert(buffer, rotation: info.isHDR ? .none : info.rotation, width: min(cw, max(stored.0, w)), height: min(ch, max(stored.1, h)))
            out = try pass.resized(out, w, h)
            clips[key] = LayerImage(surface: out, origin: .zero, scale: 1)
            return out
        }

        var a = i, b = i + 1
        let blur = min(max(s.ev.scalar(r.footageBlur, layer, at: s.time), 0), 1080), needsMotion = mode == .flow || mode == .neuralFlow || mode == .systemML || blur > 1
        guard mode != .nearest || blur > 1, clip.count > 1 else { return try picture(i) }
        if r.flow.skipsDuplicateFrames, let here = try clip.signature(i) {
            while a > 0, i - a < 4, let before = try clip.signature(a - 1), here.isRepeat(of: before) { a -= 1 }
            while b < clip.count - 1, b - i < 5, let after = try clip.signature(b), here.isRepeat(of: after) { b += 1 }
        }
        if b >= clip.count {
            // Past the last frame there is nothing to build towards.
            guard blur > 1, a > 0 else { return try picture(i) }
            b = clip.count - 1; a = b - 1
        }
        let span = max(info.times[b] - info.times[a], 1e-6), t = min(max((time - info.times[a]) / span, 0), 1)
        if r.flow.detectsSceneCuts, let x = try clip.signature(a), let y = try clip.signature(b), x.cutScore(y) > r.flow.sceneCutThreshold { return try picture(t < 1 - 1e-6 ? a : b) }
        let first = try picture(a), second = try picture(b)
        if mode == .blend, blur <= 1 { return t < 0.004 ? first : t > 0.996 ? second : try pass.fx("fxMix", first, aux: second, [Float(t)]) }
        guard needsMotion else { return first }

        let quality = settings.flowQuality ?? (settings.isFinal ? r.flow.quality : min(r.flow.quality, 1)), key = "\(layer.id)|\(clip.url.lastPathComponent)|\(a)|\(b)|\(w)x\(h)"
        var out = t < 0.5 ? first : second
        if mode == .nearest { out = try picture(i) } else if mode == .blend { out = try pass.fx("fxMix", first, aux: second, [Float(t)]) }
        if mode == .systemML, blur <= 1, t > 0.02, t < 0.98, let made = try systemInterpolation(key: key, first, second, t: t) { return made }
        let pair = try flow.pair(key: key, first, second, quality: quality, smoothness: r.flow.smoothness, neural: mode == .neuralFlow && settings.flowQuality != 0, pass: pass)
        if mode == .neuralFlow, flow.neuralProblem != nil { note(problem: "FlowMotion Neural is not available on this device, so FlowMotion is used instead.") }
        if mode != .nearest, mode != .blend, t > 0.02, t < 0.98 {
            var masks: (Surface, Surface)?
            if r.flow.prioritizesSubject, let x = try subjectMask(first, kind: 0, quality: settings.isFinal ? 1 : 0, key: key + "|a", pass: pass), let y = try subjectMask(second, kind: 0, quality: settings.isFinal ? 1 : 0, key: key + "|b", pass: pass) { masks = (x, y) }
            out = try flow.interpolate(first, second, pair, t: t, artifactReduction: r.flow.artifactReduction, masks: masks, pass: pass)
        }
        if blur > 1 {
            // How far things move while the shutter is open, at the clip's current speed.
            let k = abs(map.rate(local)) / s.comp.fps / span * blur / 360 * 100
            if k > 0.5 { out = try pass.fx("fxFlowBlur", out, aux: t < 0.5 ? pair.forward : pair.backward, [Float(k), settings.isFinal ? 64 : 24]) }
        }
        return out
    }

    // MARK: Masks

    func applyMasks(_ layer: Layer, to image: LayerImage, _ s: Stage) throws -> LayerImage {
        let masks = layer.masks.filter { $0.mode != .none }
        guard !masks.isEmpty else { return image }
        let k = LayerValues(evaluator: s.ev, layer: layer, compTime: s.time), w = image.surface.width, h = image.surface.height
        var combined: Surface?
        for (n, m) in masks.enumerated() {
            let path = m.path.path(at: k.time).cgPath, grow = k.s(m.expansion), feather = k.v2(m.feather)
            let drawing = VectorDrawing(bounds: .null) { ctx, _ in
                ctx.setFillColor(gray: 1, alpha: 1)
                ctx.addPath(path); ctx.fillPath()
                if abs(grow) > 0.01 {
                    ctx.setStrokeColor(gray: grow > 0 ? 1 : 0, alpha: 1)
                    ctx.setLineWidth(CGFloat(abs(grow) * 2)); ctx.setLineJoin(.round)
                    ctx.addPath(path); ctx.strokePath()
                }
            }
            var shape = try pass.raster(drawing, origin: image.origin, scale: image.scale, width: w, height: h, format: .r8Unorm)
            let sx = Float(max(feather.x, 0) * image.scale) / 2.6, sy = Float(max(feather.y, 0) * image.scale) / 2.6
            if max(sx, sy) > 0.15 { shape = try pass.gaussian(shape, sx, sy) }
            let out = try pass.surface(w, h, .r16Float)
            let u = MaskUniforms(mode: Int32(m.mode.rawValue), inverted: m.isInverted ? 1 : 0, opacity: Float(min(max(k.s(m.opacity) / 100, 0), 1)), first: n == 0 ? 1 : 0)
            try pass.dispatch("combineMask", [(combined ?? shape).texture, shape.texture], to: out.texture, value: u)
            combined = out
        }
        let out = try pass.surface(w, h)
        try pass.dispatch("multiplyAlpha", [image.surface.texture, combined!.texture], to: out.texture)
        return LayerImage(surface: out, origin: image.origin, scale: image.scale)
    }

    // MARK: Raster areas

    /// Part of the layer that can end up on screen, in layer pixels. Nil when that is not a simple rectangle.
    func visibleRect(_ layer: Layer, _ s: Stage) -> (min: Vec2, max: Vec2)? {
        guard !layer.is3D else { return nil }
        let m = s.ev.worldMatrix(layer, at: s.time)
        guard abs(m.determinant) > 1e-9 else { return nil }
        let inverse = m.inverse, size = s.comp.size, c = [Vec2(0, 0), Vec2(size.x, 0), size, Vec2(0, size.y)].map { inverse.project($0) }
        return (c.reduce(c[0]) { simd_min($0, $1) }, c.reduce(c[0]) { simd_max($0, $1) })
    }

    /// The same picture with room around it. Pixels stay exactly where they were.
    func expand(_ image: LayerImage, from low: Vec2, to high: Vec2) throws -> LayerImage {
        let end = image.origin + image.extent, k = image.scale
        let left = max(0, ((image.origin.x - low.x) * k - 1e-6).rounded(.up)), top = max(0, ((image.origin.y - low.y) * k - 1e-6).rounded(.up))
        let right = max(0, ((high.x - end.x) * k - 1e-6).rounded(.up)), bottom = max(0, ((high.y - end.y) * k - 1e-6).rounded(.up))
        guard left + top + right + bottom > 0 else { return image }
        let w = min(Double(image.surface.width) + left + right, 8192), h = min(Double(image.surface.height) + top + bottom, 8192)
        return LayerImage(surface: try pass.region(image.surface, x: -left, y: -top, scale: 1, width: Int(w), height: Int(h)), origin: image.origin - Vec2(left, top) / k, scale: k)
    }

    /// Redraws a picture into the raster of another one.
    func align(_ image: LayerImage, to target: LayerImage) throws -> Surface {
        if image.origin == target.origin, image.scale == target.scale, image.surface.width == target.surface.width, image.surface.height == target.surface.height { return image.surface }
        let start = (target.origin - image.origin) * image.scale
        return try pass.region(image.surface, x: start.x, y: start.y, scale: target.scale / image.scale, width: target.surface.width, height: target.surface.height)
    }
}
