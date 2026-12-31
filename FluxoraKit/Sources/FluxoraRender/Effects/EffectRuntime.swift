import Foundation
import Metal
import simd
import FluxoraCore

/// Pixels of a layer plus where they sit in the layer's own coordinates.
struct LayerImage {
    var surface: Surface
    /// Layer coordinates of the top left corner.
    var origin: Vec2
    /// Raster pixels per layer pixel.
    var scale: Double
    var extent: Vec2 { Vec2(Double(surface.width), Double(surface.height)) / scale }
}

/// Mirrors FXUniforms in Common.h.
struct FXUniforms {
    var size: SIMD2<Float>
    var origin: SIMD2<Float>
    var layerSize: SIMD2<Float>
    var scale: Float
    var time: Float
    var frame: Float
    var fps: Float
    var aux0: Float = 0
    var aux1: Float = 0
}

/// One placement of the image during the shutter. Movement effects return several, and the average is the
/// motion blur.
struct WarpSample {
    /// Offset as a fraction of the layer frame.
    var offset = SIMD2<Double>(0, 0)
    var scale = SIMD2<Double>(1, 1)
    /// Degrees, clockwise.
    var rotation = 0.0
    /// Degrees of tilt around the horizontal and vertical axis.
    var tilt = SIMD2<Double>(0, 0)
    var opacity = 1.0
}

enum EdgeFill: Int { case transparent, mirror, repeatPixels, wrap }

struct MotionPlan {
    /// Placement at a layer time in seconds.
    var sample: (Double) -> WarpSample
    /// Shutter length as a fraction of a frame. 0 turns motion blur off.
    var shutter: Double
    var edges: EdgeFill
    var pivot = SIMD2<Double>(0.5, 0.5)
}

enum EffectRender {
    /// One compute pass with the standard signature.
    case kernel(String)
    /// Any number of passes.
    case custom((FXContext) throws -> Surface)
    /// Moves the whole image, with real motion blur.
    case motion((FXContext) -> MotionPlan)
    /// Only holds values for expressions.
    case control
}

struct EffectProgram {
    let spec: EffectSpec
    let render: EffectRender
    /// How far the effect can draw outside its input, in layer pixels.
    var margin: ((FXValues) -> Double)?
    /// Draws over the whole layer frame, even where the layer has no pixels.
    var fillsFrame = false
    /// Needs the picture at other times.
    var isTemporal = false
}

/// Parameter values for one moment.
struct FXValues {
    let spec: EffectSpec
    let packed: [Float]
    private let offsets: [String: Int]

    init(spec: EffectSpec, packed: [Float]) {
        self.spec = spec; self.packed = packed
        var o: [String: Int] = [:], at = 0
        for p in spec.params where p.width > 0 { o[p.id] = at; at += p.width }
        offsets = o
    }

    subscript(_ id: String) -> Float { packed[offsets[id]!] }
    func f(_ id: String) -> Float { self[id] }
    func d(_ id: String) -> Double { Double(self[id]) }
    func on(_ id: String) -> Bool { self[id] > 0.5 }
    func int(_ id: String) -> Int { Int(self[id].rounded()) }
    func point(_ id: String) -> SIMD2<Float> { let i = offsets[id]!; return SIMD2(packed[i], packed[i + 1]) }
    func color(_ id: String) -> SIMD4<Float> { let i = offsets[id]!; return SIMD4(packed[i], packed[i + 1], packed[i + 2], packed[i + 3]) }
}

/// Everything an effect can use while it draws.
final class FXContext {
    let pass: Pass
    let image: LayerImage
    let values: FXValues
    let instance: EffectInstance
    let layerSize: Vec2
    /// Layer time in seconds.
    let time: Double
    let compTime: Double
    let fps: Double
    /// Final renders use more samples than previews.
    let isFinal: Bool
    /// Values of this effect at another layer time, for motion inside the shutter.
    let valuesAt: (Double) -> FXValues
    /// The effect's input, some frames earlier or later.
    let inputAt: (Double) throws -> Surface?
    /// Another layer, drawn into the same raster rectangle.
    let layerInput: (String) throws -> Surface?
    let host: EffectHost
    /// Seconds since the layer appeared, and until it ends.
    let sinceIn: Double
    let untilOut: Double

    init(pass: Pass, image: LayerImage, values: FXValues, instance: EffectInstance, layerSize: Vec2, time: Double, compTime: Double, fps: Double,
         isFinal: Bool, sinceIn: Double, untilOut: Double, host: EffectHost, valuesAt: @escaping (Double) -> FXValues,
         inputAt: @escaping (Double) throws -> Surface?, layerInput: @escaping (String) throws -> Surface?) {
        self.pass = pass; self.image = image; self.values = values; self.instance = instance; self.layerSize = layerSize
        self.time = time; self.compTime = compTime; self.fps = fps; self.isFinal = isFinal
        self.sinceIn = sinceIn; self.untilOut = untilOut; self.host = host
        self.valuesAt = valuesAt; self.inputAt = inputAt; self.layerInput = layerInput
    }

    var src: Surface { image.surface }
    var scale: Float { Float(image.scale) }
    func f(_ id: String) -> Float { values[id] }
    /// A distance parameter in raster pixels.
    func px(_ id: String) -> Float { values[id] * scale }

    func uniforms(_ w: Int, _ h: Int, aux0: Float = 0, aux1: Float = 0) -> FXUniforms {
        FXUniforms(size: SIMD2(Float(w), Float(h)), origin: SIMD2<Float>(image.origin), layerSize: SIMD2<Float>(layerSize),
                   scale: scale * Float(w) / Float(src.width), time: Float(time), frame: Float((time * fps + 1e-3).rounded(.down)), fps: Float(fps),
                   aux0: aux0, aux1: aux1)
    }

    /// Runs a standard kernel. `size` renders at a different resolution over the same area.
    func run(_ name: String, _ input: Surface? = nil, aux: Surface? = nil, params: [Float]? = nil, size: (Int, Int)? = nil,
             format: MTLPixelFormat = .rgba16Float, aux0: Float = 0, aux1: Float = 0) throws -> Surface {
        let s = input ?? src
        let out = try pass.surface(size?.0 ?? s.width, size?.1 ?? s.height, format)
        var u = uniforms(out.width, out.height, aux0: aux0, aux1: aux1)
        var p = params ?? values.packed
        if p.isEmpty { p = [0] }
        try p.withUnsafeBytes { raw in
            try withUnsafeBytes(of: &u) { ub in
                try pass.dispatch(name, [s.texture, (aux ?? s).texture], to: out.texture,
                                  uniforms: [(ub.baseAddress!, ub.count), (raw.baseAddress!, raw.count)])
            }
        }
        try pass.flushIfNeeded()
        return out
    }

    // MARK: Shared building blocks

    /// Gaussian blur with separate horizontal and vertical sigma in raster pixels.
    func gaussian(_ input: Surface, _ sx: Float, _ sy: Float, clampEdges: Bool = true) throws -> Surface { try pass.gaussian(input, sx, sy, clampEdges: clampEdges) }
    func half(_ s: Surface) throws -> Surface { try pass.halved(s) }
    /// Mixes two images: 0 keeps `a`, 1 gives `b`.
    func mix(_ a: Surface, _ b: Surface, _ amount: Float) throws -> Surface { try run("fxMix", a, aux: b, params: [amount]) }

    /// Adds light: 0 plain add, 1 screen, 2 replace.
    func combineLight(_ base: Surface, _ light: Surface, amount: Float, mode: Int, linear: Bool = true) throws -> Surface {
        try run("fxCombineLight", base, aux: light, params: [amount, Float(mode), linear ? 1 : 0])
    }
}

extension Pass {
    /// Runs an effect kernel on a plain picture, without a layer around it.
    func fx(_ name: String, _ input: Surface, aux: Surface? = nil, _ params: [Float], size: (Int, Int)? = nil, format: MTLPixelFormat = .rgba16Float, scale: Float = 1) throws -> Surface {
        let out = try surface(size?.0 ?? input.width, size?.1 ?? input.height, format), k = scale * Float(out.width) / Float(input.width)
        let u = FXUniforms(size: out.size, origin: .zero, layerSize: out.size / k, scale: k, time: 0, frame: 0, fps: 30)
        try withUnsafeBytes(of: u) { ub in
            try params.withUnsafeBytes { try dispatch(name, [input.texture, (aux ?? input).texture], to: out.texture, uniforms: [(ub.baseAddress!, ub.count), ($0.baseAddress!, $0.count)]) }
        }
        try flushIfNeeded()
        return out
    }

    /// Wide blurs run on a reduced copy, with the blur already added by reducing taken off the kernel, so the result matches at any width.
    func gaussian(_ input: Surface, _ sx: Float, _ sy: Float, clampEdges: Bool = true) throws -> Surface {
        guard max(sx, sy) > 0.15 else { return input }
        var levels = 0
        while max(sx, sy) / Float(1 << levels) > 9, min(input.width, input.height) >> (levels + 1) >= 24, levels < 6 { levels += 1 }
        var s = input
        for _ in 0..<levels { s = try halved(s) }
        let k = Float(1 << levels), edge: Float = clampEdges ? 1 : 0
        func remaining(_ sigma: Float) -> Float {
            let left: Float = max(sigma * sigma - (k * k - 1) * 0.42, 0)
            return max(left.squareRoot() / k, sigma > 0.15 ? 0.3 : 0)
        }
        if sx > 0.15 { s = try fx("fxGaussian", s, [remaining(sx), 1, 0, edge]) }
        if sy > 0.15 { s = try fx("fxGaussian", s, [remaining(sy), 0, 1, edge]) }
        return levels == 0 ? s : try fx("fxUpscale", s, [0], size: (input.width, input.height))
    }
}
/// Services that need state between frames or work outside the GPU.
protocol EffectHost: AnyObject {
    /// Motion between two images as an rg16Float texture. A point at `x` in `a` is found at `x + flow` in `b`, in texture coordinates.
    func opticalFlow(from a: Surface, to b: Surface, quality: Int, smoothness: Double, pass: Pass) throws -> Surface
    /// Person or foreground mask for an image, white where the subject is.
    func subjectMask(_ image: Surface, kind: Int, quality: Int, key: String, pass: Pass) throws -> Surface?
    /// 3D lookup table texture for an imported LUT.
    func lookupTable(_ assetID: UUID) throws -> MTLTexture?
    /// Loudness of the composition's audio in frequency bands, 0...1 each.
    func spectrum(at compTime: Double, bands: Int, layer: UUID?) -> [Float]
    func waveform(at compTime: Double, count: Int, layer: UUID?) -> [Float]
}

/// The complete list of built-in effects.
public enum EffectCatalog {
    static let programs: [EffectProgram] = blur + glow + distort + color + grade + shake + transition + glitch + stylize + generate + time + matte + detail + utility
    static let byID: [String: EffectProgram] = Dictionary(uniqueKeysWithValues: programs.map { ($0.spec.id, $0) })

    public static let all: [EffectSpec] = programs.map(\.spec)
    public static func spec(_ id: String) -> EffectSpec? { byID[id]?.spec }
    public static func search(_ query: String, category: EffectCategory? = nil) -> [EffectSpec] {
        all.filter { (category == nil || $0.category == category) && (query.isEmpty || $0.matches(query)) }
    }

    static func fx(_ id: String, _ name: String, _ category: EffectCategory, _ summary: String, _ keywords: [String] = [], _ params: [ParamSpec],
                   _ render: EffectRender, margin: ((FXValues) -> Double)? = nil, fills: Bool = false, temporal: Bool = false) -> EffectProgram {
        EffectProgram(spec: EffectSpec(id: "\(category.rawValue).\(id)", name: name, category: category, summary: summary, keywords: keywords, params: params),
                      render: render, margin: margin, fillsFrame: fills, isTemporal: temporal)
    }
}
