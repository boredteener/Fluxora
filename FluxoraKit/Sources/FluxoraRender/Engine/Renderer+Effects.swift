import CoreVideo
import Foundation
import Metal
import simd
import Vision
import FluxoraCore

extension Renderer: EffectHost {
    /// Runs effects in order. `again` draws the input of effect number `k` at another composition time, for effects that look
    /// at earlier or later moments. Those moments include everything above them in the stack, exactly as if you had scrubbed there.
    func applyEffects(_ effects: ArraySlice<EffectInstance>, to start: LayerImage, _ layer: Layer, _ s: Stage, frame: Vec2, visible: (min: Vec2, max: Vec2)?,
                      again: @escaping (_ k: Int, _ moment: Double, _ target: LayerImage) throws -> Surface?) throws -> LayerImage {
        var image = start
        for (k, e) in effects.enumerated() where e.isEnabled {
            guard let program = EffectCatalog.byID[e.typeID] else { continue }
            if case .control = program.render { continue }
            let values = self.values(program, e, layer, s, at: s.time)
            image = try makeRoom(for: program, values, image, frame: frame, visible: visible)
            let input = image
            var moments: [Double: Surface] = [:]
            let context = FXContext(pass: pass, image: input, values: values, instance: e, layerSize: frame, time: layer.localTime(s.time), compTime: s.time, fps: s.comp.fps, isFinal: settings.isFinal,
                                    sinceIn: s.time - layer.inPoint, untilOut: layer.outPoint - s.time, host: self,
                                    valuesAt: { t in self.values(program, e, layer, s, at: t + layer.startTime) },
                                    inputAt: { frames in
                                        if abs(frames) < 1e-6 { return input.surface }
                                        if let hit = moments[frames] { return hit }
                                        guard self.timeDepth < 2 else { return nil }
                                        self.timeDepth += 1; defer { self.timeDepth -= 1 }
                                        let made = try again(k, s.time + frames / s.comp.fps, input)
                                        if moments.count < 6 { moments[frames] = made }
                                        return made
                                    },
                                    layerInput: { id in try self.layerInput(e.layerRefs[id], layer, s, input, frame) })
            let out: Surface
            switch program.render {
            case .kernel(let name): out = try context.run(name)
            case .custom(let draw): out = try draw(context)
            case .motion(let plan): out = try context.motion(plan(context))
            case .control: continue
            }
            image = LayerImage(surface: out, origin: input.origin, scale: input.scale)
        }
        return image
    }

    private func values(_ program: EffectProgram, _ e: EffectInstance, _ layer: Layer, _ s: Stage, at time: Double) -> FXValues {
        FXValues(spec: program.spec, packed: program.spec.packed { p in e.params[p.id].map { s.ev.value($0, layer, at: time) } ?? p.defaults })
    }

    /// Grows the raster where an effect draws past the layer's edge, but never further than what can be seen.
    private func makeRoom(for program: EffectProgram, _ values: FXValues, _ image: LayerImage, frame: Vec2, visible: (min: Vec2, max: Vec2)?) throws -> LayerImage {
        var low = image.origin, high = image.origin + image.extent
        if let m = program.margin?(values), m > 0.5 {
            let reach = min(m, 2000), a = low - Vec2(repeating: reach), b = high + Vec2(repeating: reach)
            if let v = visible { low = simd_min(low, simd_max(a, v.min)); high = simd_max(high, simd_min(b, v.max)) }
            else { low = simd_max(a, -frame * 0.5); high = simd_min(b, frame * 1.5) }
            low = simd_min(low, image.origin); high = simd_max(high, image.origin + image.extent)
        }
        if program.fillsFrame { low = simd_min(low, .zero); high = simd_max(high, frame) }
        return try expand(image, from: low, to: high)
    }

    /// Another layer stretched over this layer's frame, as displacement maps and mattes expect.
    private func layerInput(_ id: UUID?, _ layer: Layer, _ s: Stage, _ image: LayerImage, _ frame: Vec2) throws -> Surface? {
        guard let other = s.ev.layer(id), other.id != layer.id, other.content.isVisual, other.isActive(at: s.time), nesting < 12 else { return nil }
        nesting += 1; defer { nesting -= 1 }
        guard let picture = try layerImage(other, s, scale: other.isSpatial ? nil : min(1, image.scale)) else { return nil }
        let size = project.size(of: other, in: s.comp), ratio = size / frame, start = (image.origin * ratio - picture.origin) * picture.scale, out = try pass.surface(image.surface.width, image.surface.height)
        let step = ratio * picture.scale / image.scale, w = Double(picture.surface.width), h = Double(picture.surface.height)
        try pass.dispatch("copyInto", [picture.surface.texture], to: out.texture, value: SIMD4<Float>(Float(start.x / w), Float(start.y / h), Float(step.x / w), Float(step.y / h)))
        return out
    }

    // MARK: Particles and 3D text

    /// Draws a layer that has real depth into the composition's frame, then masks and effects on top.
    func spatialImage(_ layer: Layer, _ s: Stage, effects count: Int) throws -> LayerImage? {
        let times = blurSamples(layer, s), surface = try pass.surface(s.width, s.height)
        pass.clear(surface)
        for t in times {
            let camera = times.count > 1 ? s.ev.camera(at: t) : s.camera, place = SpatialPlacement(layer, s.ev, at: t, camera: camera), k = LayerValues(evaluator: s.ev, layer: layer, compTime: t)
            switch layer.content {
            case .particles(let c):
                let all = ParticleSystem.instances(c, k, placement: place, compSize: s.comp.size)
                if times.count == 1 || c.isAdditive { try ParticleSystem.draw(all, c, into: surface, compSize: s.comp.size, weight: 1 / Float(times.count), pass: pass, clear: false) }
                else {
                    // Solid particles cover each other inside one moment, and only finished moments are averaged.
                    let one = try pass.surface(s.width, s.height)
                    try ParticleSystem.draw(all, c, into: one, compSize: s.comp.size, weight: 1, pass: pass, clear: true)
                    try add(one, to: surface, weight: 1 / Float(times.count))
                }
            case .text3D(let c):
                guard let one = try drawText3D(c, k, place, s) else { return nil }
                if times.count == 1 { try add(one, to: surface, weight: 1) } else { try add(one, to: surface, weight: 1 / Float(times.count)) }
            default: return nil
            }
            try pass.flushIfNeeded()
        }
        var image = try applyMasks(layer, to: LayerImage(surface: surface, origin: .zero, scale: s.scale), s)
        guard layer.effectsEnabled else { return image }
        image = try applyEffects(layer.effects.prefix(count), to: image, layer, s, frame: s.comp.size, visible: (.zero, s.comp.size)) { k, moment, target in
            guard layer.isActive(at: moment) else { return nil }
            return try self.spatialImage(layer, self.stage(s.comp, at: moment, scale: s.scale), effects: k)?.surface
        }
        return image
    }

    private func add(_ s: Surface, to target: Surface, weight: Float) throws {
        let pipeline = try gpu.renderPipeline(vertex: "copyVertex", fragment: "copyFragment", blend: .add)
        pass.render(to: target.texture, clear: nil) { e in
            var w = weight
            e.setRenderPipelineState(pipeline)
            e.setFragmentTexture(s.texture, index: 0)
            e.setFragmentBytes(&w, length: 4, index: 0)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
    }

    // MARK: Services for effects

    func opticalFlow(from a: Surface, to b: Surface, quality: Int, smoothness: Double, pass: Pass) throws -> Surface {
        try flow.flow(from: a, to: b, quality: settings.isFinal ? quality : min(quality, 1), smoothness: smoothness, pass: pass)
    }

    func lookupTable(_ id: UUID) throws -> MTLTexture? {
        if let t = tables[id] { return t }
        guard let asset = project.asset(id) else { note(missing: id); return nil }
        do {
            let t = try CubeTable(url: library.url(asset)).texture(gpu)
            tables[id] = t
            return t
        } catch { note(missing: id, error.localizedDescription); return nil }
    }

    func spectrum(at time: Double, bands: Int, layer: UUID?) -> [Float] { currentComp.flatMap { audio?.spectrum(at: time, bands: bands, comp: $0, layer: layer) } ?? [Float](repeating: 0, count: bands) }
    func waveform(at time: Double, count: Int, layer: UUID?) -> [Float] { currentComp.flatMap { audio?.waveform(at: time, count: count, comp: $0, layer: layer) } ?? [Float](repeating: 0, count: count) }

    /// Finds people or the main subject with the system's on-device networks.
    func subjectMask(_ image: Surface, kind: Int, quality: Int, key: String, pass: Pass) throws -> Surface? {
        let full = "\(key)|\(kind)|\(quality)|\(image.width)"
        if let hit = subjects.first(where: { $0.key == full }) { return hit.mask }
        let k = min(1, [512.0, 1024, 1536][min(max(quality, 0), 2)] / Double(max(image.width, image.height)))
        guard let buffer = try flow.readback(image, max(32, Int(Double(image.width) * k)), max(32, Int(Double(image.height) * k)), pass) else { return nil }
        try pass.sync()
        let mask: CVPixelBuffer?
        do { mask = try kind == 0 ? Self.people(buffer, quality) : Self.subject(buffer) } catch { note(problem: "Subject detection isn't available: \(error.localizedDescription)"); return nil }
        let out: Surface
        if let mask { out = try upload(mask: mask) } else {
            note(problem: kind == 0 ? "No person was found in this picture. Main Subject finds other things too." : "No clear subject was found in this picture.")
            out = try pass.surface(8, 8, .r16Float); pass.clear(out)
        }
        subjects.append((full, out))
        if subjects.count > 12 { subjects.removeFirst() }
        return out
    }

    private static func people(_ b: CVPixelBuffer, _ quality: Int) throws -> CVPixelBuffer? {
        let r = VNGeneratePersonSegmentationRequest()
        r.qualityLevel = [.fast, .balanced, .accurate][min(max(quality, 0), 2)]
        r.outputPixelFormat = kCVPixelFormatType_OneComponent8
        try VNImageRequestHandler(cvPixelBuffer: b, options: [:]).perform([r])
        return r.results?.first.map(\.pixelBuffer).flatMap { isEmpty($0) ? nil : $0 }
    }

    private static func isEmpty(_ b: CVPixelBuffer) -> Bool {
        CVPixelBufferLockBaseAddress(b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(b)?.assumingMemoryBound(to: UInt8.self) else { return true }
        let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b), row = CVPixelBufferGetBytesPerRow(b)
        for y in stride(from: 0, to: h, by: 2) { for x in stride(from: 0, to: w, by: 2) where base[y * row + x] > 96 { return false } }
        return true
    }

    private static func subject(_ b: CVPixelBuffer) throws -> CVPixelBuffer? {
        let r = VNGenerateForegroundInstanceMaskRequest(), h = VNImageRequestHandler(cvPixelBuffer: b, options: [:])
        try h.perform([r])
        guard let o = r.results?.first else { return nil }
        return try o.generateScaledMaskForImage(forInstances: o.allInstances, from: h)
    }

    private func upload(mask: CVPixelBuffer) throws -> Surface {
        CVPixelBufferLockBaseAddress(mask, .readOnly); defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        let w = CVPixelBufferGetWidth(mask), h = CVPixelBufferGetHeight(mask), row = CVPixelBufferGetBytesPerRow(mask), isFloat = CVPixelBufferGetPixelFormatType(mask) == kCVPixelFormatType_OneComponent32Float
        guard let base = CVPixelBufferGetBaseAddress(mask) else { throw RenderError.outOfMemory }
        // Copying into a tight row of bytes avoids formats that older GPUs cannot filter.
        let tight = (w + 255) & ~255
        guard let b = gpu.device.makeBuffer(length: tight * h, options: .storageModeShared) else { throw RenderError.outOfMemory }
        let to = b.contents().assumingMemoryBound(to: UInt8.self)
        for y in 0..<h {
            if isFloat { let line = base.advanced(by: y * row).assumingMemoryBound(to: Float.self); for x in 0..<w { to[y * tight + x] = UInt8(min(max(line[x], 0), 1) * 255) } }
            else { memcpy(to + y * tight, base.advanced(by: y * row), w) }
        }
        return try pass.upload(b, bytesPerRow: tight, width: w, height: h, format: .r8Unorm)
    }
}

/// Color lookup table in the .cube text format.
public struct CubeTable {
    public let size: Int
    public let values: [SIMD4<Float>]

    public init(url: URL) throws {
        guard let text = (try? String(contentsOf: url, encoding: .utf8)) ?? (try? String(contentsOf: url, encoding: .isoLatin1)) else { throw MediaError.unreadable(url.lastPathComponent) }
        try self.init(text: text, name: url.lastPathComponent)
    }

    public init(text: String, name: String = "LUT") throws {
        var n = 0, oneD = 0, low = SIMD3<Float>(repeating: 0), high = SIMD3<Float>(repeating: 1), rows: [SIMD3<Float>] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let first = words.first, !first.hasPrefix("#") else { continue }
            let numbers = words.compactMap { Float($0) }
            switch first {
            case "LUT_3D_SIZE": n = Int(numbers.first ?? 0)
            case "LUT_1D_SIZE": oneD = Int(numbers.first ?? 0)
            case "DOMAIN_MIN" where numbers.count == 3: low = SIMD3(numbers[0], numbers[1], numbers[2])
            case "DOMAIN_MAX" where numbers.count == 3: high = SIMD3(numbers[0], numbers[1], numbers[2])
            default: if numbers.count == 3, words.count == 3 { rows.append(SIMD3(numbers[0], numbers[1], numbers[2])) }
            }
        }
        if n >= 2, n <= 65, rows.count == n * n * n, low == .zero, high == SIMD3(repeating: 1) {
            size = n; values = rows.map { SIMD4($0, 1) }
            return
        }
        // One dimensional tables and unusual input ranges are resampled into an ordinary cube.
        let is3D = n >= 2 && rows.count == n * n * n
        guard is3D || (oneD >= 2 && rows.count == oneD) else { throw MediaError.unreadable(name) }
        let m = 33
        var out: [SIMD4<Float>] = []
        out.reserveCapacity(m * m * m)
        func at(_ r: Int, _ g: Int, _ b: Int) -> SIMD3<Float> { rows[min(r, n - 1) + n * (min(g, n - 1) + n * min(b, n - 1))] }
        for b in 0..<m { for g in 0..<m { for r in 0..<m {
            let c = SIMD3<Float>(Float(r), Float(g), Float(b)) / Float(m - 1), x = simd_clamp((c - low) / simd_max(high - low, SIMD3(repeating: 1e-6)), .zero, SIMD3(repeating: 1))
            if is3D {
                let q = x * Float(n - 1), i = SIMD3<Int>(Int(q.x), Int(q.y), Int(q.z)), f = q - SIMD3<Float>(Float(i.x), Float(i.y), Float(i.z))
                func edge(_ dg: Int, _ db: Int) -> SIMD3<Float> { at(i.x, i.y + dg, i.z + db) * (1 - f.x) + at(i.x + 1, i.y + dg, i.z + db) * f.x }
                let near = edge(0, 0) * (1 - f.y) + edge(1, 0) * f.y, far = edge(0, 1) * (1 - f.y) + edge(1, 1) * f.y
                out.append(SIMD4(near * (1 - f.z) + far * f.z, 1))
            } else {
                func curve(_ v: Float, _ d: Int) -> Float { let q = v * Float(oneD - 1), i = min(Int(q), oneD - 1), j = min(i + 1, oneD - 1), f = q - Float(i); return rows[i][d] * (1 - f) + rows[j][d] * f }
                out.append(SIMD4(curve(x.x, 0), curve(x.y, 1), curve(x.z, 2), 1))
            }
        } } }
        size = m; values = out
    }

    func texture(_ gpu: GPU) throws -> MTLTexture {
        let d = MTLTextureDescriptor()
        d.textureType = .type3D; d.pixelFormat = .rgba16Float; d.width = size; d.height = size; d.depth = size
        d.usage = .shaderRead; d.storageMode = .shared
        guard let t = gpu.device.makeTexture(descriptor: d) else { throw RenderError.outOfMemory }
        let half = values.map { SIMD4<Float16>($0) }
        half.withUnsafeBytes { t.replace(region: MTLRegionMake3D(0, 0, 0, size, size, size), mipmapLevel: 0, slice: 0, withBytes: $0.baseAddress!, bytesPerRow: size * 8, bytesPerImage: size * size * 8) }
        return t
    }
}
