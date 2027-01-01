import CoreGraphics
import CoreText
import Foundation
import Metal
import QuartzCore
import simd
import FluxoraCore

/// A finished frame that waits in memory for its turn on screen.
public final class PreviewFrame: @unchecked Sendable {
    let texture: MTLTexture
    public let time: Double
    public var width: Int { texture.width }
    public var height: Int { texture.height }
    public var bytes: Int { texture.allocatedSize }
    init(texture: MTLTexture, time: Double) { self.texture = texture; self.time = time }
}

public extension Renderer {
    /// Renders a frame for the screen and waits until it is complete, so it can be shown at any later moment.
    func previewFrame(_ compID: UUID, at time: Double, transparent: Bool = false) throws -> PreviewFrame {
        guard let comp = project.composition(compID) else { throw RenderError.commandFailed("The composition no longer exists.") }
        let picture = try frame(compID, at: time), p = try Pass(gpu, pool: pool)
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: picture.width, height: picture.height, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        guard let t = gpu.device.makeTexture(descriptor: d) else { throw RenderError.outOfMemory }
        try p.writeOutput(picture, to: t, background: transparent ? .zero : SIMD4(comp.background), dither: true, straighten: false)
        try p.finish()
        return PreviewFrame(texture: t, time: time)
    }
}

/// Puts finished frames on a screen layer.
public final class FramePresenter {
    private let gpu: GPU
    public init(gpu: GPU) { self.gpu = gpu }

    public func prepare(_ layer: CAMetalLayer) {
        layer.device = gpu.device
        layer.pixelFormat = .bgra8Unorm
        // Frames are copied into the drawable, which a display-only texture does not allow.
        layer.framebufferOnly = false
        layer.maximumDrawableCount = 3
        layer.isOpaque = false
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
    }

    @discardableResult
    public func present(_ frame: PreviewFrame, on layer: CAMetalLayer) -> Bool {
        let size = CGSize(width: frame.width, height: frame.height)
        if layer.drawableSize != size { layer.drawableSize = size }
        guard let drawable = layer.nextDrawable(), drawable.texture.width == frame.width, drawable.texture.height == frame.height,
              let buffer = gpu.queue.makeCommandBuffer(), let e = buffer.makeBlitCommandEncoder() else { return false }
        e.copy(from: frame.texture, to: drawable.texture)
        e.endEncoding()
        buffer.addCompletedHandler { _ in withExtendedLifetime(frame) {} }
        buffer.present(drawable)
        buffer.commit()
        return true
    }
}

/// The rectangle a layer really fills, in its own pixels. Text and shapes are usually much smaller than their frame.
public enum LayerBounds {
    public static func rect(of layer: Layer, in evaluator: Evaluator, at time: Double, mediaFolder: URL) -> CGRect {
        let size = evaluator.project.size(of: layer, in: evaluator.comp), whole = CGRect(x: 0, y: 0, width: size.x, height: size.y)
        let k = LayerValues(evaluator: evaluator, layer: layer, compTime: time)
        func font(_ name: String, _ id: UUID?) -> String {
            guard let a = evaluator.project.asset(id) else { return name }
            return FontLibrary.shared.register(mediaFolder.appendingPathComponent(a.fileName)) ?? name
        }
        switch layer.content {
        case .text(let c): return VectorDrawing.text(c, k, center: size / 2, fontName: font(c.fontName, c.fontAssetID))?.bounds ?? CGRect(x: size.x / 2 - 60, y: size.y / 2 - 30, width: 120, height: 60)
        case .shape(let c): return VectorDrawing.shapes(c, k, center: size / 2)?.bounds ?? CGRect(x: size.x / 2 - 60, y: size.y / 2 - 60, width: 120, height: 120)
        case .text3D(let c):
            let height = max(k.s(c.size), 1), f = FontLibrary.shared.font(font(c.fontName, c.fontAssetID), size: height)
            let lines = c.string.components(separatedBy: "\n")
            let wide = lines.map { line -> Double in
                let text = NSAttributedString(string: line, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): f])
                return CTLineGetTypographicBounds(CTLineCreateWithAttributedString(text), nil, nil, nil) + k.s(c.tracking) / 1000 * height * Double(max(line.count - 1, 0))
            }.max() ?? 0
            let tall = height * (0.9 + 1.2 * Double(lines.count - 1))
            return CGRect(x: size.x / 2 - wide / 2, y: size.y / 2 - tall / 2, width: wide, height: tall)
        case .null: return whole
        default: return whole
        }
    }
}
