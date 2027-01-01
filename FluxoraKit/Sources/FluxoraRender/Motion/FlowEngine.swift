import CoreVideo
import Foundation
import Metal
import simd
import Vision
import FluxoraCore

/// Motion between two pictures in both directions.
struct FlowPair {
    /// First to second.
    var forward: Surface
    /// Second to first.
    var backward: Surface
}

/// Mirrors FlowUniforms in Flow.metal.
private struct FlowUniforms {
    var size: SIMD2<Float>
    var pad = SIMD2<Float>.zero
    var p: SIMD4<Float>
}

/// Measures motion between pictures and builds the pictures in between.
///
/// The search runs from coarse to fine. The coarsest level tries every offset in a wide window, each finer level
/// starts from the best nearby answer, and a least squares solver settles the exact subpixel motion.
final class FlowEngine {
    struct Quality {
        /// Longest side of the picture that is searched.
        var side: Int
        var solves: Int
        var radius: Float
        static let levels = [Quality(side: 288, solves: 1, radius: 3), Quality(side: 512, solves: 2, radius: 3), Quality(side: 800, solves: 3, radius: 4), Quality(side: 1200, solves: 4, radius: 5)]
        static func at(_ i: Int) -> Quality { levels[min(max(i, 0), levels.count - 1)] }
    }

    private let gpu: GPU
    private var pairs: [(key: String, pair: FlowPair)] = []
    /// Why the neural network could not be used, if it was asked for.
    private(set) var neuralProblem: String?

    init(_ gpu: GPU) { self.gpu = gpu }

    func forget() { pairs.removeAll() }

    // MARK: Measuring

    /// Motion in both directions, remembered for the last few pairs because slow motion needs the same pair many times.
    func pair(key: String, _ a: Surface, _ b: Surface, quality: Int, smoothness: Double, neural: Bool, pass: Pass) throws -> FlowPair {
        let full = "\(key)|\(quality)|\(Int(smoothness))|\(neural)"
        if let i = pairs.firstIndex(where: { $0.key == full }) {
            let hit = pairs.remove(at: i)
            pairs.append(hit)
            return hit.pair
        }
        var result: FlowPair?
        if neural { result = try neuralPair(a, b, quality: quality, smoothness: smoothness, pass: pass) }
        if result == nil {
            let q = Quality.at(quality), pa = try pyramid(a, side: q.side, pass), pb = try pyramid(b, side: q.side, pass)
            result = FlowPair(forward: try solve(pa, pb, q, smoothness, pass), backward: try solve(pb, pa, q, smoothness, pass))
        }
        pairs.append((full, result!))
        if pairs.count > 4 { pairs.removeFirst() }
        return result!
    }

    func flow(from a: Surface, to b: Surface, quality: Int, smoothness: Double, pass: Pass) throws -> Surface {
        let q = Quality.at(quality)
        return try solve(try pyramid(a, side: q.side, pass), try pyramid(b, side: q.side, pass), q, smoothness, pass)
    }

    private func run(_ name: String, _ inputs: [Surface], to out: Surface, _ p: SIMD4<Float> = .zero, size: SIMD2<Float>? = nil, buffers: [MTLBuffer?] = [], pass: Pass) throws {
        try pass.dispatch(name, inputs.map(\.texture), to: out.texture, value: FlowUniforms(size: size ?? out.size, p: p), buffers: buffers)
    }

    /// Picture reduced until its longest side fits, then halved down to a few pixels.
    private func pyramid(_ image: Surface, side: Int, _ pass: Pass) throws -> [Surface] {
        var s = image
        while max(s.width, s.height) / 2 >= side { let h = try pass.surface((s.width + 1) / 2, (s.height + 1) / 2); try pass.dispatch("halveImage", [s.texture], to: h.texture); s = h }
        let k = min(1, Double(side) / Double(max(s.width, s.height)))
        var level = try pass.surface(max(16, Int((Double(s.width) * k).rounded())), max(16, Int((Double(s.height) * k).rounded())), .r16Float)
        try run("flowLuma", [s], to: level, pass: pass)
        var out: [Surface] = []
        while true {
            let g = try pass.surface(level.width, level.height)
            try run("flowGradient", [level], to: g, pass: pass)
            out.append(g)
            guard min(level.width, level.height) >= 36 else { break }
            let next = try pass.surface((level.width + 1) / 2, (level.height + 1) / 2, .r16Float)
            try pass.dispatch("halveImage", [level.texture], to: next.texture)
            level = next
        }
        return out
    }

    private func solve(_ a: [Surface], _ b: [Surface], _ q: Quality, _ smoothness: Double, _ pass: Pass) throws -> Surface {
        let smooth = Float(min(max(smoothness / 100, 0), 1))
        var flow: Surface?
        for level in stride(from: a.count - 1, through: 0, by: -1) {
            let A = a[level], B = b[level]
            func next() throws -> Surface { try pass.surface(A.width, A.height, .rg16Float) }
            var f = try next()
            // Without a coarser answer the search window covers about a third of the picture.
            let reach: Float = flow == nil ? Float(min(12, max(A.width, A.height) / 3)) : (level > a.count - 3 ? 2 : 0)
            try run("flowMatch", [A, B, flow ?? A], to: f, [flow == nil ? 0 : 1, reach, 0.0008, 0], pass: pass)
            for i in 0..<q.solves {
                let r = try next()
                try run("flowRefine", [A, B, f], to: r, [q.radius, 0.00002 + 0.0002 * smooth, 0, 0], pass: pass)
                f = r
                let last = i == q.solves - 1
                // Coarse levels are tiny, so motion can travel right across plain areas there at almost no cost.
                let wide: [Float] = level >= a.count - 2 ? [4, 2, 1, 4, 2, 1] : level >= a.count - 4 ? [4, 2, 1] : [2, 1]
                for step in last ? (smooth < 0.02 ? [Float(1)] : wide) : [Float(1)] {
                    let s = try next()
                    try run("flowSmooth", [A, B, f], to: s, [step, 0.03 + 0.12 * smooth, smooth < 0.02 ? 0.4 : 1, 0], pass: pass)
                    f = s
                }
            }
            if level < 2, smooth >= 0.02 {
                for step in level == 0 ? [Float(3), 1] : [Float(2)] {
                    let m = try next()
                    try run("flowMedian", [A, B, f], to: m, [step, 0.05, 0, 0], pass: pass)
                    f = m
                }
            }
            // The finest level keeps what it was given, which already includes the spread motion of the level before.
            flow = level > 0 ? try spread(f, A, B, pass) : f
            try pass.flushIfNeeded()
        }
        return flow!
    }

    /// Carries motion from places with detail into plain areas around them, across any distance.
    private func spread(_ flow: Surface, _ a: Surface, _ b: Surface, _ pass: Pass) throws -> Surface {
        var steps = [try pass.surface(flow.width, flow.height)]
        try run("flowWeigh", [a, b, flow], to: steps[0], pass: pass)
        while let s = steps.last, max(s.width, s.height) > 2 {
            let n = try pass.surface((s.width + 1) / 2, (s.height + 1) / 2)
            try pass.dispatch("flowPull", [s.texture], to: n.texture)
            steps.append(n)
        }
        var wide = steps.removeLast()
        while let s = steps.popLast() {
            let n = try pass.surface(s.width, s.height)
            try pass.dispatch("flowPush", [s.texture, wide.texture], to: n.texture)
            wide = n
        }
        let out = try pass.surface(flow.width, flow.height, .rg16Float)
        try run("flowSettle", [a, b, flow, wide], to: out, pass: pass)
        return out
    }

    // MARK: Building pictures

    /// Picture `t` of the way from `a` to `b`.
    func interpolate(_ a: Surface, _ b: Surface, _ pair: FlowPair, t: Double, artifactReduction: Double, masks: (Surface, Surface)?, pass: Pass) throws -> Surface {
        let w = pair.forward.width, h = pair.forward.height, size = SIMD2(Float(w), Float(h)), bytes = w * h * 4
        guard let first = gpu.device.makeBuffer(length: bytes, options: .storageModePrivate), let second = gpu.device.makeBuffer(length: bytes, options: .storageModePrivate) else { throw RenderError.outOfMemory }
        pass.blit { $0.fill(buffer: first, range: 0..<bytes, value: 0); $0.fill(buffer: second, range: 0..<bytes, value: 0) }
        func splat(_ flow: Surface, _ back: Surface, _ mask: Surface?, _ t: Double, _ buffer: MTLBuffer) throws {
            let u = FlowUniforms(size: size, p: [Float(t), mask == nil ? 0 : 1, Float(w), Float(h)])
            try pass.dispatch("flowSplat", [flow.texture, back.texture, (mask ?? back).texture], to: nil, value: u, buffers: [buffer], grid: (w, h))
        }
        try splat(pair.forward, pair.backward, masks?.0, t, first)
        try splat(pair.backward, pair.forward, masks?.1, 1 - t, second)
        // The barrier between writing and reading these buffers comes from starting a new encoder.
        pass.endCompute()
        var m = try pass.surface(w, h)
        try run("flowResolve", [pair.forward, pair.backward], to: m, size: size, buffers: [first, second], pass: pass)
        for step in [Float(1), 1, 2, 4, 8, 16, 32, 8, 2, 1] {
            let n = try pass.surface(w, h)
            try run("flowFill", [m], to: n, [step, 0, 0, 0], pass: pass)
            m = n
        }
        for step in [Float(1), 2, 1] {
            let n = try pass.surface(w, h)
            try run("flowTidy", [m], to: n, [step, 0, 0, 0], pass: pass)
            m = n
        }
        let trust = try pass.surface(w, h)
        try run("flowTrust", [m, pair.forward, pair.backward], to: trust, [Float(t), 0, 0, 0], pass: pass)
        let out = try pass.surface(like: a)
        try run("flowSynthesize", [a, b, m, trust], to: out, [Float(t), Float(min(max(artifactReduction / 100, 0), 1)), 0, 0], pass: pass)
        try pass.flushIfNeeded()
        return out
    }

    // MARK: Neural motion

    /// Motion from the Vision network. Nil when the system cannot run it, so the caller falls back to the search above.
    private func neuralPair(_ a: Surface, _ b: Surface, quality: Int, smoothness: Double, pass: Pass) throws -> FlowPair? {
        let side = [512, 640, 896, 1280][min(max(quality, 0), 3)], k = min(1, Double(side) / Double(max(a.width, a.height)))
        let w = max(64, Int(Double(a.width) * k) & ~7), h = max(64, Int(Double(a.height) * k) & ~7)
        guard let pa = try readback(a, w, h, pass), let pb = try readback(b, w, h, pass) else { return nil }
        try pass.sync()
        let level: VNGenerateOpticalFlowRequest.ComputationAccuracy = [.low, .medium, .high, .veryHigh][min(max(quality, 0), 3)]
        func measure(_ from: CVPixelBuffer, _ to: CVPixelBuffer) -> CVPixelBuffer? {
            let request = VNGenerateOpticalFlowRequest(targetedCVPixelBuffer: to, options: [:])
            request.computationAccuracy = level
            request.outputPixelFormat = kCVPixelFormatType_TwoComponent32Float
            do { try VNImageRequestHandler(cvPixelBuffer: from, options: [:]).perform([request]) } catch { neuralProblem = error.localizedDescription; return nil }
            if request.results?.first == nil { neuralProblem = "no result" }
            return request.results?.first?.pixelBuffer
        }
        guard let f = measure(pa, pb), let g = measure(pb, pa), let s = Self.direction(f, pa, pb), let r = Self.direction(g, pb, pa) else { return nil }
        let forward = try upload(f, sign: s, pass), backward = try upload(g, sign: r, pass)
        guard smoothness > 1 else { return FlowPair(forward: forward, backward: backward) }
        // One edge aware pass lines the network's soft motion borders up with the outlines in the picture.
        func align(_ flow: Surface, _ x: Surface, _ y: Surface) throws -> Surface {
            func prepared(_ s: Surface) throws -> Surface {
                let l = try pass.surface(flow.width, flow.height, .r16Float), g = try pass.surface(flow.width, flow.height)
                try run("flowLuma", [s], to: l, pass: pass); try run("flowGradient", [l], to: g, pass: pass)
                return g
            }
            let out = try pass.surface(flow.width, flow.height, .rg16Float)
            try run("flowSmooth", [try prepared(x), try prepared(y), flow], to: out, [2, 0.03 + 0.1 * Float(smoothness / 100), 0.7, 0], pass: pass)
            return out
        }
        return FlowPair(forward: try align(forward, a, b), backward: try align(backward, b, a))
    }

    /// Checks a motion field against the pictures themselves: 1 when it points from the first to the second, -1 when it points back.
    /// Nil when it explains neither, so a bad result is never used.
    private static func direction(_ flow: CVPixelBuffer, _ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Float? {
        for x in [flow, a, b] { CVPixelBufferLockBaseAddress(x, .readOnly) }
        defer { for x in [flow, a, b] { CVPixelBufferUnlockBaseAddress(x, .readOnly) } }
        guard let f = CVPixelBufferGetBaseAddress(flow), let pa = CVPixelBufferGetBaseAddress(a), let pb = CVPixelBufferGetBaseAddress(b) else { return nil }
        let w = CVPixelBufferGetWidth(a), h = CVPixelBufferGetHeight(a), fw = CVPixelBufferGetWidth(flow), fh = CVPixelBufferGetHeight(flow), fr = CVPixelBufferGetBytesPerRow(flow)
        func light(_ base: UnsafeMutableRawPointer, _ row: Int, _ x: Int, _ y: Int) -> Float {
            let p = (base + y * row + x * 4).assumingMemoryBound(to: UInt8.self)
            return Float(p[0]) * 0.114 + Float(p[1]) * 0.587 + Float(p[2]) * 0.299
        }
        let ra = CVPixelBufferGetBytesPerRow(a), rb = CVPixelBufferGetBytesPerRow(b)
        var with: Float = 0, against: Float = 0, still: Float = 0, count = 0
        for j in 0..<90 { for i in 0..<160 {
            let x = (i * 2 + 1) * w / 320, y = (j * 2 + 1) * h / 180, v = (f + (y * fh / h) * fr + (x * fw / w) * 8).assumingMemoryBound(to: Float.self)
            let dx = Int((v[0] * Float(w) / Float(fw)).rounded()), dy = Int((v[1] * Float(h) / Float(fh)).rounded())
            guard x + dx >= 0, x + dx < w, y + dy >= 0, y + dy < h, x - dx >= 0, x - dx < w, y - dy >= 0, y - dy < h else { continue }
            let here = light(pa, ra, x, y)
            with += min(abs(here - light(pb, rb, x + dx, y + dy)), 40); against += min(abs(here - light(pb, rb, x - dx, y - dy)), 40); still += min(abs(here - light(pb, rb, x, y)), 40)
            count += 1
        } }
        guard count > 2000 else { return nil }
        // Almost equal pictures say nothing about the direction, and then it hardly matters either.
        if still / Float(count) < 0.4 { return 1 }
        let best = min(with, against)
        return best <= still * 1.02 ? (with <= against ? 1 : -1) : nil
    }

    /// Copies a picture into a pixel buffer that other frameworks can read. The caller waits for the GPU.
    func readback(_ s: Surface, _ w: Int, _ h: Int, _ pass: Pass) throws -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &buffer)
        guard let buffer else { return nil }
        var source = s
        while source.width / 2 >= w, source.height / 2 >= h { let n = try pass.surface((source.width + 1) / 2, (source.height + 1) / 2); try pass.dispatch("halveImage", [source.texture], to: n.texture); source = n }
        guard let target = gpu.texture(from: buffer, plane: 0, format: .bgra8Unorm, keptBy: pass) else { return nil }
        try pass.writeOutput(source, to: target, background: [0, 0, 0, 1], dither: false, straighten: false)
        return buffer
    }

    private func upload(_ b: CVPixelBuffer, sign: Float, _ pass: Pass) throws -> Surface {
        CVPixelBufferLockBaseAddress(b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b), row = CVPixelBufferGetBytesPerRow(b)
        guard let base = CVPixelBufferGetBaseAddress(b), let copy = gpu.device.makeBuffer(bytes: base, length: row * h, options: .storageModeShared) else { throw RenderError.outOfMemory }
        let raw = try pass.upload(copy, bytesPerRow: row, width: w, height: h, format: .rg32Float), out = try pass.surface(w, h, .rg16Float)
        try run("flowImport", [raw], to: out, [sign / Float(w), sign / Float(h), 0, 0], pass: pass)
        return out
    }
}

/// Finds repeated frames and scene cuts from a small grid of samples, straight from decoded video.
struct FrameSignature {
    private var luma: [Float]
    private var histogram: [Float]
    private var chroma: [Float]

    init?(_ b: CVPixelBuffer) {
        guard CVPixelBufferGetPlaneCount(b) == 2 else { return nil }
        CVPixelBufferLockBaseAddress(b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let y = CVPixelBufferGetBaseAddressOfPlane(b, 0), let c = CVPixelBufferGetBaseAddressOfPlane(b, 1) else { return nil }
        let wide = CVPixelBufferGetPixelFormatType(b) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || CVPixelBufferGetPixelFormatType(b) == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b), ry = CVPixelBufferGetBytesPerRowOfPlane(b, 0), rc = CVPixelBufferGetBytesPerRowOfPlane(b, 1), n = 64
        luma = []; histogram = [Float](repeating: 0, count: 32); chroma = [Float](repeating: 0, count: 64)
        luma.reserveCapacity(n * n)
        for j in 0..<n {
            for i in 0..<n {
                let x = (i * 2 + 1) * w / (n * 2), v = (j * 2 + 1) * h / (n * 2), cx = x / 2, cy = v / 2
                let l: Float, u: Int, q: Int
                if wide {
                    l = Float(y.load(fromByteOffset: v * ry + x * 2, as: UInt16.self)) / 65535
                    u = Int(c.load(fromByteOffset: cy * rc + cx * 4, as: UInt16.self) >> 13); q = Int(c.load(fromByteOffset: cy * rc + cx * 4 + 2, as: UInt16.self) >> 13)
                } else {
                    l = Float(y.load(fromByteOffset: v * ry + x, as: UInt8.self)) / 255
                    u = Int(c.load(fromByteOffset: cy * rc + cx * 2, as: UInt8.self) >> 5); q = Int(c.load(fromByteOffset: cy * rc + cx * 2 + 1, as: UInt8.self) >> 5)
                }
                luma.append(l)
                histogram[min(Int(l * 32), 31)] += 1
                chroma[u * 8 + q] += 1
            }
        }
    }

    /// Average brightness change per sample, 0...1.
    func difference(_ o: FrameSignature) -> Float {
        var sum: Float = 0
        for i in 0..<min(luma.count, o.luma.count) { sum += abs(luma[i] - o.luma[i]) }
        return sum / Float(max(luma.count, 1))
    }

    /// 0 for the same scene, 100 for nothing in common. Uses how much of each tone there is, so fast movement alone does not count as a cut.
    func cutScore(_ o: FrameSignature) -> Double {
        func distance(_ a: [Float], _ b: [Float]) -> Float {
            // Neighbouring tones share weight, so a small exposure change stays a small distance.
            var carry: Float = 0, sum: Float = 0
            for (x, y) in zip(a, b) { carry = carry * 0.5 + (x - y); sum += abs(carry) }
            return min(sum / Float(luma.count), 1)
        }
        let moved: Float = min(difference(o) * 4, 1), tones: Float = distance(histogram, o.histogram), colors: Float = distance(chroma, o.chroma)
        let mix: Float = tones * 0.6 + colors * 0.4, weight: Float = 0.35 + 0.65 * moved
        return Double(mix * weight) * 130
    }

    func isRepeat(of o: FrameSignature) -> Bool { difference(o) < 0.0012 }
}
