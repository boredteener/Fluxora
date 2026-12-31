import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Metal
import simd

/// Mirrors YUVUniforms in Compositing.metal.
private struct YUVUniforms {
    var toRGB: simd_float4x4
    /// Output position to source position, for footage stored sideways.
    var u: SIMD4<Float>
    var v: SIMD4<Float>
}

/// Mirrors OutputUniforms in Compositing.metal.
private struct OutputUniforms {
    var background: SIMD4<Float>
    var dither: Int32
    var straighten: Int32
    var origin: SIMD2<Float>
}

/// How stored pixels turn to appear upright.
public enum FrameRotation: Int, Codable, Sendable {
    case none, right, half, left

    public init(_ t: CGAffineTransform) {
        switch (Int(t.a.rounded()), Int(t.b.rounded())) {
        case (0, 1): self = .right
        case (-1, 0): self = .half
        case (0, -1): self = .left
        default: self = .none
        }
    }
    public var isSideways: Bool { self == .right || self == .left }

    /// Stored position for an upright one, both 0...1, as (x factor, y factor, offset).
    var map: (u: SIMD4<Float>, v: SIMD4<Float>) {
        switch self {
        case .none: return ([1, 0, 0, 0], [0, 1, 0, 0])
        case .right: return ([0, 1, 0, 0], [-1, 0, 1, 0])
        case .half: return ([-1, 0, 1, 0], [0, -1, 1, 0])
        case .left: return ([0, -1, 1, 0], [1, 0, 0, 0])
        }
    }
}

extension GPU {
    /// Views one plane of a pixel buffer as a texture without copying.
    func texture(from buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat, keptBy pass: Pass) -> MTLTexture? {
        guard let cache = textureCache else { return nil }
        let planar = CVPixelBufferGetPlaneCount(buffer) > 0
        let w = planar ? CVPixelBufferGetWidthOfPlane(buffer, plane) : CVPixelBufferGetWidth(buffer), h = planar ? CVPixelBufferGetHeightOfPlane(buffer, plane) : CVPixelBufferGetHeight(buffer)
        var out: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, [kCVMetalTextureUsage: NSNumber(value: MTLTextureUsage([.shaderRead, .shaderWrite, .renderTarget]).rawValue)] as CFDictionary, format, w, h, plane, &out)
        guard let out, let t = CVMetalTextureGetTexture(out) else { return nil }
        pass.keep(object: out)
        pass.keep(object: buffer)
        return t
    }
}

extension Pass {
    /// Converts a decoded video frame to RGB, upright, at up to half its size or larger.
    func convert(_ buffer: CVPixelBuffer, rotation: FrameRotation, width: Int, height: Int) throws -> Surface {
        let type = CVPixelBufferGetPixelFormatType(buffer), out = try surface(width, height)
        let wide = type == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || type == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let full = type == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || type == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let map = rotation.map
        if CVPixelBufferGetPlaneCount(buffer) == 2, let y = gpu.texture(from: buffer, plane: 0, format: wide ? .r16Unorm : .r8Unorm, keptBy: self), let c = gpu.texture(from: buffer, plane: 1, format: wide ? .rg16Unorm : .rg8Unorm, keptBy: self) {
            let name = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
            try dispatch("yuvToRGB", [y, c], to: out.texture, value: YUVUniforms(toRGB: Self.matrix(name, full: full, wide: wide), u: map.u, v: map.v))
            return out
        }
        // Formats with alpha arrive as ordinary color.
        let format: MTLPixelFormat = type == kCVPixelFormatType_64RGBAHalf ? .rgba16Float : .bgra8Unorm
        guard let t = gpu.texture(from: buffer, plane: 0, format: format, keptBy: self) else { throw RenderError.outOfMemory }
        try dispatch("copyTurned", [t], to: out.texture, value: YUVUniforms(toRGB: matrix_identity_float4x4, u: map.u, v: map.v))
        return out
    }

    private static func matrix(_ name: String?, full: Bool, wide: Bool) -> simd_float4x4 {
        let kr: Float, kb: Float
        switch name {
        case String(kCVImageBufferYCbCrMatrix_ITU_R_601_4), String(kCVImageBufferYCbCrMatrix_SMPTE_240M_1995): (kr, kb) = (0.299, 0.114)
        case String(kCVImageBufferYCbCrMatrix_ITU_R_2020): (kr, kb) = (0.2627, 0.0593)
        default: (kr, kb) = (0.2126, 0.0722)
        }
        let kg = 1 - kr - kb
        // Ten bit samples sit in the upper bits of sixteen, so their code values are scaled by 64 / 65535.
        let unit: Float = wide ? 65535 / 64 / 1023 : 1, top: Float = wide ? 1023 : 255, step: Float = wide ? 4 : 1
        let black = full ? 0 : 16 * step / top, luma = full ? 1 : top / (219 * step), chroma = full ? 1 : top / (224 * step), middle = 128 * step / top
        let r = 2 * (1 - kr) * chroma, b = 2 * (1 - kb) * chroma, gu = -2 * kb * (1 - kb) / kg * chroma, gv = -2 * kr * (1 - kr) / kg * chroma
        return simd_float4x4(columns: (SIMD4(luma, luma, luma, 0) * unit, SIMD4(0, gu, b, 0) * unit, SIMD4(r, gv, 0, 0) * unit,
                                       SIMD4(-black * luma - middle * r, -black * luma - middle * (gu + gv), -black * luma - middle * b, 1)))
    }

    /// Final step for screens and files: flattens onto a background and hides banding.
    func writeOutput(_ s: Surface, to target: MTLTexture, background: SIMD4<Double>, dither: Bool, straighten: Bool) throws {
        let u = OutputUniforms(background: SIMD4<Float>(background), dither: dither ? 1 : 0, straighten: straighten ? 1 : 0, origin: .zero)
        try dispatch("writeOutput", [s.texture], to: target, value: u)
    }

    func halved(_ s: Surface) throws -> Surface {
        let h = try surface((s.width + 1) / 2, (s.height + 1) / 2)
        try dispatch("halveImage", [s.texture], to: h.texture)
        return h
    }

    /// Whole picture at another size, filtered well in both directions.
    func resized(_ s: Surface, _ w: Int, _ h: Int) throws -> Surface {
        var source = s
        while source.width >= w * 2, source.height >= h * 2 { source = try halved(source) }
        guard source.width != w || source.height != h else { return source }
        let out = try surface(w, h)
        try dispatch("copyInto", [source.texture], to: out.texture, value: SIMD4<Float>(0, 0, 1 / Float(w), 1 / Float(h)))
        return out
    }

    /// The part of `s` that starts at `x`, `y` and has the given size, in its own pixels times `scale`.
    func region(_ s: Surface, x: Double, y: Double, scale: Double, width: Int, height: Int) throws -> Surface {
        let out = try surface(width, height), sw = Double(s.width), sh = Double(s.height)
        try dispatch("copyInto", [s.texture], to: out.texture, value: SIMD4<Float>(Float(x / sw), Float(y / sh), Float(1 / (scale * sw)), Float(1 / (scale * sh))))
        return out
    }
}

/// Reads still pictures, upright and converted to the working color space.
enum ImageFile {
    static func load(_ url: URL, limit: Int = 8192) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any], w = p?[kCGImagePropertyPixelWidth] as? Int ?? limit, h = p?[kCGImagePropertyPixelHeight] as? Int ?? limit
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                               kCGImageSourceThumbnailMaxPixelSize: min(max(w, h), limit), kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    /// Texture with smaller versions for clean reduction.
    static func texture(_ image: CGImage, gpu: GPU, pass: Pass) throws -> Surface {
        let w = image.width, h = image.height, row = (w * 8 + 255) & ~255
        guard let b = gpu.device.makeBuffer(length: row * h, options: .storageModeShared) else { throw RenderError.outOfMemory }
        // Half floats keep wide gradients and out of range colors intact during conversion.
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        guard let ctx = CGContext(data: b.contents(), width: w, height: h, bitsPerComponent: 16, bytesPerRow: row, space: sRGB, bitmapInfo: info) else { throw RenderError.outOfMemory }
        ctx.setBlendMode(.copy)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let s = try pass.surface(w, h, .rgba16Float, mips: true)
        pass.blit { e in
            e.copy(from: b, sourceOffset: 0, sourceBytesPerRow: row, sourceBytesPerImage: row * h, sourceSize: MTLSize(width: w, height: h, depth: 1), to: s.texture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            if s.texture.mipmapLevelCount > 1 { e.generateMipmaps(for: s.texture) }
        }
        return s
    }
}
