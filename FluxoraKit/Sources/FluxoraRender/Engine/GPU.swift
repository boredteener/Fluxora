import CoreVideo
import Foundation
import Metal
import simd

public enum RenderError: LocalizedError {
    case noDevice
    case missingFunction(String)
    case outOfMemory
    case commandFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noDevice: return "This device has no compatible graphics processor."
        case .missingFunction(let n): return "A built-in shader is missing (\(n)). Reinstall Fluxora."
        case .outOfMemory: return "Not enough memory for this frame. Lower the preview quality or close other apps."
        case .commandFailed(let m): return "The graphics processor stopped: \(m)"
        }
    }
}

/// Shared Metal objects: device, queue, compiled pipelines and the texture pool.
public final class GPU: @unchecked Sendable {
    public let device: MTLDevice
    public let queue: MTLCommandQueue
    let library: MTLLibrary
    private let lock = NSLock()
    private var compute: [String: MTLComputePipelineState] = [:]
    private var render: [String: MTLRenderPipelineState] = [:]
    let samplers: Samplers
    /// Older feature sets, including the iPhone simulator, only accept whole threadgroups.
    let hasFlexibleGrids: Bool
    let textureCache: CVMetalTextureCache?
    let depthState: MTLDepthStencilState
    /// One empty pixel, for shader inputs that are not in use.
    let blank: MTLTexture

    public static let shared: GPU? = try? GPU()

    public init(device requested: MTLDevice? = nil) throws {
        guard let device = requested ?? MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw RenderError.noDevice }
        self.device = device
        self.queue = queue
        library = try device.makeDefaultLibrary(bundle: .module)
        samplers = Samplers(device: device)
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        textureCache = cache
        let depth = MTLDepthStencilDescriptor()
        depth.depthCompareFunction = .less; depth.isDepthWriteEnabled = true
        depthState = device.makeDepthStencilState(descriptor: depth)!
        blank = device.makeTexture(descriptor: .texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false))!
        hasFlexibleGrids = device.supportsFamily(.apple4) || device.supportsFamily(.mac2)
    }

    func computePipeline(_ name: String) throws -> MTLComputePipelineState {
        lock.lock(); defer { lock.unlock() }
        if let p = compute[name] { return p }
        guard let f = library.makeFunction(name: name) else { throw RenderError.missingFunction(name) }
        let p = try device.makeComputePipelineState(function: f)
        compute[name] = p
        return p
    }

    enum Blend: String { case replace, over, add, accumulate }

    func renderPipeline(vertex: String, fragment: String, format: MTLPixelFormat = .rgba16Float, blend: Blend = .over, depth: Bool = false,
                        samples: Int = 1) throws -> MTLRenderPipelineState {
        let key = "\(vertex)|\(fragment)|\(format.rawValue)|\(blend.rawValue)|\(depth)|\(samples)"
        lock.lock(); defer { lock.unlock() }
        if let p = render[key] { return p }
        guard let v = library.makeFunction(name: vertex) else { throw RenderError.missingFunction(vertex) }
        guard let f = library.makeFunction(name: fragment) else { throw RenderError.missingFunction(fragment) }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = v
        d.fragmentFunction = f
        d.rasterSampleCount = samples
        if depth { d.depthAttachmentPixelFormat = .depth32Float }
        let c = d.colorAttachments[0]!
        c.pixelFormat = format
        // Colors are premultiplied everywhere, so "over" is one, one minus source alpha.
        switch blend {
        case .replace: c.isBlendingEnabled = false
        case .over:
            c.isBlendingEnabled = true
            c.sourceRGBBlendFactor = .one; c.sourceAlphaBlendFactor = .one
            c.destinationRGBBlendFactor = .oneMinusSourceAlpha; c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        case .add, .accumulate:
            c.isBlendingEnabled = true
            c.sourceRGBBlendFactor = .one; c.sourceAlphaBlendFactor = .one
            c.destinationRGBBlendFactor = .one; c.destinationAlphaBlendFactor = .one
        }
        let p = try device.makeRenderPipelineState(descriptor: d)
        render[key] = p
        return p
    }
}

struct Samplers {
    let clamp, border, mirror, wrap, nearest: MTLSamplerState

    init(device: MTLDevice) {
        func make(_ address: MTLSamplerAddressMode, _ filter: MTLSamplerMinMagFilter = .linear) -> MTLSamplerState {
            let d = MTLSamplerDescriptor()
            d.minFilter = filter; d.magFilter = filter
            d.mipFilter = filter == .linear ? .linear : .notMipmapped
            d.sAddressMode = address; d.tAddressMode = address
            d.maxAnisotropy = filter == .linear ? 4 : 1
            return device.makeSamplerState(descriptor: d)!
        }
        clamp = make(.clampToEdge); border = make(.clampToZero); mirror = make(.mirrorRepeat); wrap = make(.repeat)
        nearest = make(.clampToEdge, .nearest)
    }
}

/// Reuses render textures. A texture returns to the pool as soon as its last reference is dropped, even while
/// earlier commands still use it: later commands are encoded behind them on the same queue, and Metal orders
/// access to each texture. That only holds when one thread encodes and submits in order, so every renderer
/// owns its own pool.
final class TexturePool: @unchecked Sendable {
    private struct Key: Hashable { var w, h: Int; var format: UInt; var mips: Bool }
    private let device: MTLDevice
    private let lock = NSLock()
    private var free: [Key: [MTLTexture]] = [:]
    private var order: [(Key, ObjectIdentifier)] = []
    private var freeBytes = 0
    /// Idle textures kept for reuse.
    var idleLimit = 160 << 20

    init(device: MTLDevice) { self.device = device }

    func make(width: Int, height: Int, format: MTLPixelFormat = .rgba16Float, mips: Bool = false) throws -> Surface {
        let w = max(1, min(width, 8192)), h = max(1, min(height, 8192))
        let key = Key(w: w, h: h, format: format.rawValue, mips: mips)
        lock.lock()
        if let t = free[key]?.popLast() {
            freeBytes -= t.allocatedSize
            let id = ObjectIdentifier(t)
            if let i = order.lastIndex(where: { $0.1 == id }) { order.remove(at: i) }
            lock.unlock()
            return Surface(texture: t, pool: self)
        }
        lock.unlock()
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: mips)
        d.usage = [.shaderRead, .shaderWrite, .renderTarget]
        d.storageMode = .private
        guard let t = device.makeTexture(descriptor: d) else {
            drain()
            guard let retry = device.makeTexture(descriptor: d) else { throw RenderError.outOfMemory }
            return Surface(texture: retry, pool: self)
        }
        return Surface(texture: t, pool: self)
    }

    fileprivate func recycle(_ t: MTLTexture) {
        let key = Key(w: t.width, h: t.height, format: t.pixelFormat.rawValue, mips: t.mipmapLevelCount > 1)
        lock.lock(); defer { lock.unlock() }
        free[key, default: []].append(t)
        order.append((key, ObjectIdentifier(t)))
        freeBytes += t.allocatedSize
        while freeBytes > idleLimit, !order.isEmpty {
            let (k, id) = order.removeFirst()
            if let i = free[k]?.firstIndex(where: { ObjectIdentifier($0) == id }), let old = free[k]?.remove(at: i) { freeBytes -= old.allocatedSize }
        }
    }

    func drain() {
        lock.lock(); defer { lock.unlock() }
        free.removeAll(); order.removeAll(); freeBytes = 0
    }
}

/// A texture with automatic return to the pool.
public final class Surface: @unchecked Sendable {
    public let texture: MTLTexture
    private weak var pool: TexturePool?
    public var width: Int { texture.width }
    public var height: Int { texture.height }
    public var size: SIMD2<Float> { SIMD2(Float(width), Float(height)) }

    init(texture: MTLTexture, pool: TexturePool?) { self.texture = texture; self.pool = pool }
    deinit { pool?.recycle(texture) }
}

/// Records GPU work for one frame.
public final class Pass {
    let gpu: GPU
    let pool: TexturePool
    private(set) var buffer: MTLCommandBuffer
    private var keptObjects: [AnyObject] = []
    private var encoder: MTLComputeCommandEncoder?
    private var recorded = 0

    init(_ gpu: GPU, pool: TexturePool) throws {
        self.gpu = gpu
        self.pool = pool
        guard let b = gpu.queue.makeCommandBuffer() else { throw RenderError.outOfMemory }
        buffer = b
    }

    func surface(_ w: Int, _ h: Int, _ format: MTLPixelFormat = .rgba16Float, mips: Bool = false) throws -> Surface {
        try pool.make(width: w, height: h, format: format, mips: mips)
    }

    func surface(like s: Surface, _ format: MTLPixelFormat = .rgba16Float) throws -> Surface { try surface(s.width, s.height, format) }
    /// Keeps something alive until the GPU is done, such as the pixel buffer behind a texture.
    func keep(object: AnyObject) { keptObjects.append(object) }

    // MARK: Compute

    func dispatch(_ name: String, _ textures: [MTLTexture?], to output: MTLTexture?, uniforms: [(UnsafeRawPointer, Int)] = [],
                  buffers: [MTLBuffer?] = [], samplers: [MTLSamplerState] = [], grid: (Int, Int)? = nil) throws {
        let p = try gpu.computePipeline(name)
        let e = computeEncoder()
        e.setComputePipelineState(p)
        for (i, t) in textures.enumerated() { e.setTexture(t, index: i) }
        if let output { e.setTexture(output, index: textures.count) }
        for (i, u) in uniforms.enumerated() { e.setBytes(u.0, length: u.1, index: i) }
        for (i, b) in buffers.enumerated() where b != nil { e.setBuffer(b, offset: 0, index: uniforms.count + i) }
        for (i, s) in samplers.enumerated() { e.setSamplerState(s, index: i) }
        let w = p.threadExecutionWidth, h = max(1, p.maxTotalThreadsPerThreadgroup / w)
        let gw = grid?.0 ?? output?.width ?? 1, gh = grid?.1 ?? output?.height ?? 1, group = MTLSize(width: w, height: h, depth: 1)
        if gpu.hasFlexibleGrids { e.dispatchThreads(MTLSize(width: gw, height: gh, depth: 1), threadsPerThreadgroup: group) }
        else { e.dispatchThreadgroups(MTLSize(width: (gw + w - 1) / w, height: (gh + h - 1) / h, depth: 1), threadsPerThreadgroup: group) }
        recorded += 1
    }

    /// Same, with one struct as the uniforms.
    func dispatch<T>(_ name: String, _ textures: [MTLTexture?], to output: MTLTexture?, value: T, buffers: [MTLBuffer?] = [], grid: (Int, Int)? = nil) throws {
        try withUnsafeBytes(of: value) { try dispatch(name, textures, to: output, uniforms: [($0.baseAddress!, $0.count)], buffers: buffers, grid: grid) }
    }
    func computeEncoder() -> MTLComputeCommandEncoder {
        if let e = encoder { return e }
        let e = buffer.makeComputeCommandEncoder()!
        encoder = e
        return e
    }

    func endCompute() { encoder?.endEncoding(); encoder = nil }

    // MARK: Render

    func render(to target: MTLTexture, clear: SIMD4<Double>? = [0, 0, 0, 0], depth: MTLTexture? = nil, resolve: MTLTexture? = nil,
                _ body: (MTLRenderCommandEncoder) throws -> Void) rethrows {
        endCompute()
        let d = MTLRenderPassDescriptor()
        let c = d.colorAttachments[0]!
        c.texture = target
        c.loadAction = clear == nil ? .load : .clear
        if let k = clear { c.clearColor = MTLClearColor(red: k.x, green: k.y, blue: k.z, alpha: k.w) }
        c.storeAction = resolve == nil ? .store : .multisampleResolve
        c.resolveTexture = resolve
        if let depth {
            d.depthAttachment.texture = depth
            d.depthAttachment.loadAction = .clear
            d.depthAttachment.clearDepth = 1
            d.depthAttachment.storeAction = .dontCare
        }
        let e = buffer.makeRenderCommandEncoder(descriptor: d)!
        defer { e.endEncoding() }
        try body(e)
        recorded += 1
    }

    func blit(_ body: (MTLBlitCommandEncoder) -> Void) {
        endCompute()
        let e = buffer.makeBlitCommandEncoder()!
        body(e)
        e.endEncoding()
    }

    func clear(_ s: Surface, _ color: SIMD4<Double> = .zero) { render(to: s.texture, clear: color) { _ in } }

    // MARK: Submission

    /// Sends the work so far and continues in a new buffer. Keeps single buffers short enough that heavy
    /// frames cannot trip the system's GPU watchdog, and frees surfaces sooner.
    func flushIfNeeded(limit: Int = 60) throws { if recorded >= limit { try flush() } }

    func flush() throws {
        endCompute()
        guard recorded > 0 else { return }
        commitCurrent()
        guard let b = gpu.queue.makeCommandBuffer() else { throw RenderError.outOfMemory }
        buffer = b
        recorded = 0
    }

    private var failures = FailureBox()
    private final class FailureBox: @unchecked Sendable { let lock = NSLock(); var message: String? }

    /// Submits the work so far, waits for it, and continues. For the few steps that need results on the CPU.
    func sync() throws {
        endCompute()
        let current = buffer
        commitCurrent()
        current.waitUntilCompleted()
        guard let b = gpu.queue.makeCommandBuffer() else { throw RenderError.outOfMemory }
        buffer = b
        recorded = 0
        try throwIfFailed()
    }

    private func throwIfFailed() throws {
        failures.lock.lock(); defer { failures.lock.unlock() }
        if let m = failures.message { throw RenderError.commandFailed(m) }
    }

    private func commitCurrent() {
        let objects = keptObjects, box = failures
        buffer.addCompletedHandler { b in
            withExtendedLifetime(objects) {}
            if let e = b.error { box.lock.lock(); box.message = e.localizedDescription; box.lock.unlock() }
        }
        buffer.commit()
    }

    /// Submits everything and waits.
    func finish() throws {
        endCompute()
        commitCurrent()
        buffer.waitUntilCompleted()
        keptObjects.removeAll()
        try throwIfFailed()
    }
}
