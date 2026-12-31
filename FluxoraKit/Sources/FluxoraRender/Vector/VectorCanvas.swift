import CoreGraphics
import CoreText
import Foundation
import Metal
import simd
import FluxoraCore

/// Reads a layer's properties at one composition time, with expressions applied.
struct LayerValues {
    let evaluator: Evaluator
    let layer: Layer
    let compTime: Double
    var time: Double { layer.localTime(compTime) }

    func callAsFunction(_ p: Property) -> [Double] { evaluator.value(p, layer, at: compTime) }
    func s(_ p: Property) -> Double { evaluator.scalar(p, layer, at: compTime) }
    func v2(_ p: Property) -> Vec2 { let v = self(p); return Vec2(v.first ?? 0, v.count > 1 ? v[1] : v.first ?? 0) }
}

/// Artwork that can be drawn at any size. Coordinates are layer pixels with Y pointing down.
struct VectorDrawing {
    var bounds: CGRect
    var draw: (CGContext, _ scale: Double) -> Void
}

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func cgColor(_ c: [Double], opacity: Double = 1) -> CGColor {
    CGColor(colorSpace: sRGB, components: [c[0], c[1], c[2], (c.count > 3 ? c[3] : 1) * opacity].map { CGFloat($0) })!
}

/// Evaluated paint, ready to draw.
struct ResolvedPaint {
    var kind: PaintKind
    var color: [Double]
    var stops: [GradientStop]
    var start: Vec2
    var end: Vec2
    var opacity: Double

    init(_ p: Paint, _ v: LayerValues) {
        kind = p.kind; color = v(p.color); stops = p.stops; start = v.v2(p.start); end = v.v2(p.end); opacity = v.s(p.opacity) / 100
    }

    func fill(_ path: CGPath, in ctx: CGContext, bounds: CGRect, evenOdd: Bool = false, opacity extra: Double = 1, override: [Double]? = nil, hue: Double = 0) {
        let alpha = opacity * extra
        guard kind != .none, alpha > 0, !path.isEmpty else { return }
        let rule: CGPathFillRule = evenOdd ? .evenOdd : .winding
        if kind == .solid || override != nil {
            ctx.setFillColor(cgColor(shiftHue(override ?? color, hue), opacity: alpha))
            ctx.addPath(path); ctx.fillPath(using: rule)
            return
        }
        let sorted = stops.sorted { $0.position < $1.position }
        guard let g = CGGradient(colorsSpace: sRGB, colors: sorted.map { cgColor(shiftHue($0.color, hue), opacity: alpha) } as CFArray, locations: sorted.map { CGFloat($0.position) }) else { return }
        ctx.saveGState()
        ctx.addPath(path); ctx.clip(using: rule)
        let a = CGPoint(x: bounds.minX + bounds.width * start.x, y: bounds.minY + bounds.height * start.y)
        let b = CGPoint(x: bounds.minX + bounds.width * end.x, y: bounds.minY + bounds.height * end.y)
        if kind == .linearGradient { ctx.drawLinearGradient(g, start: a, end: b, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]) }
        else { ctx.drawRadialGradient(g, startCenter: a, startRadius: 0, endCenter: a, endRadius: hypot(b.x - a.x, b.y - a.y), options: [.drawsAfterEndLocation]) }
        ctx.restoreGState()
    }
}

func shiftHue(_ c: [Double], _ degrees: Double) -> [Double] {
    guard abs(degrees) > 0.01 else { return c }
    let hi = max(c[0], c[1], c[2]), lo = min(c[0], c[1], c[2]), d = hi - lo
    guard d > 1e-6 else { return c }
    var h = hi == c[0] ? (c[1] - c[2]) / d : hi == c[1] ? (c[2] - c[0]) / d + 2 : (c[0] - c[1]) / d + 4
    h = (h * 60 + degrees).truncatingRemainder(dividingBy: 360); if h < 0 { h += 360 }
    let s = d / hi
    func f(_ n: Double) -> Double { let k = (n + h / 60).truncatingRemainder(dividingBy: 6); return hi - hi * s * max(0, min(k, 4 - k, 1)) }
    return [f(5), f(3), f(1)] + c.dropFirst(3)
}

struct ResolvedStroke {
    var paint: ResolvedPaint
    var width: Double
    var cap: CGLineCap
    var join: CGLineJoin
    var dash: [Double]
    var dashOffset: Double
    var isBehind: Bool

    init(_ s: Stroke, _ v: LayerValues) {
        paint = ResolvedPaint(s.paint, v); width = max(0, v.s(s.width)); dash = v(s.dash).map { max(0, $0) }; dashOffset = v.s(s.dashOffset); isBehind = s.isBehindFill
        cap = [.butt, .round, .square][s.cap.rawValue]; join = [.miter, .round, .bevel][s.join.rawValue]
    }

    func draw(_ path: CGPath, in ctx: CGContext, bounds: CGRect, extraWidth: Double = 0, opacity: Double = 1) {
        let w = width + extraWidth
        guard w > 0.01, paint.kind != .none else { return }
        var p = path
        if dash.count > 1, dash[0] > 0.01 {
            p = p.copy(dashingWithPhase: CGFloat(dashOffset), lengths: [CGFloat(dash[0]), CGFloat(max(dash[1], 0.01))])
        }
        paint.fill(p.copy(strokingWithWidth: CGFloat(w), lineCap: cap, lineJoin: join, miterLimit: 8), in: ctx, bounds: bounds, opacity: opacity)
    }
}

extension BezierPath {
    var cgPath: CGPath {
        let p = CGMutablePath()
        guard let f = vertices.first else { return p }
        p.move(to: CGPoint(x: f.point.x, y: f.point.y))
        for i in 0..<segmentCount {
            let (_, b, c, d) = controlPoints(i)
            p.addCurve(to: CGPoint(x: d.x, y: d.y), control1: CGPoint(x: b.x, y: b.y), control2: CGPoint(x: c.x, y: c.y))
        }
        if isClosed { p.closeSubpath() }
        return p
    }
}

extension CGPath {
    /// Moves every point of the outline. Straight parts are divided so they can bend.
    func mapped(maxSegment: CGFloat = 12, _ f: (CGPoint) -> CGPoint) -> CGPath {
        let out = CGMutablePath()
        var last = CGPoint.zero, start = CGPoint.zero
        func line(to p: CGPoint) {
            let n = max(1, min(64, Int(hypot(p.x - last.x, p.y - last.y) / maxSegment)))
            for i in 1...n { let t = CGFloat(i) / CGFloat(n); out.addLine(to: f(CGPoint(x: last.x + (p.x - last.x) * t, y: last.y + (p.y - last.y) * t))) }
            last = p
        }
        func curve(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint) {
            let n = max(1, min(16, Int((hypot(a.x - last.x, a.y - last.y) + hypot(b.x - a.x, b.y - a.y) + hypot(c.x - b.x, c.y - b.y)) / maxSegment / 2)))
            var p0 = last, p1 = a, p2 = b; let p3 = c
            // Splitting first keeps the bend accurate along long curves.
            for i in 0..<n {
                let t = 1 / CGFloat(n - i)
                func mix(_ x: CGPoint, _ y: CGPoint) -> CGPoint { CGPoint(x: x.x + (y.x - x.x) * t, y: x.y + (y.y - x.y) * t) }
                let ab = mix(p0, p1), bc = mix(p1, p2), cd = mix(p2, p3), abc = mix(ab, bc), bcd = mix(bc, cd), m = mix(abc, bcd)
                out.addCurve(to: f(m), control1: f(ab), control2: f(abc))
                p0 = m; p1 = bcd; p2 = cd
            }
            last = c
        }
        applyWithBlock { e in
            let p = e.pointee.points
            switch e.pointee.type {
            case .moveToPoint: out.move(to: f(p[0])); last = p[0]; start = p[0]
            case .addLineToPoint: line(to: p[0])
            case .addQuadCurveToPoint:
                let a = last, q = p[0], c = p[1]
                curve(CGPoint(x: a.x + (q.x - a.x) * 2 / 3, y: a.y + (q.y - a.y) * 2 / 3), CGPoint(x: c.x + (q.x - c.x) * 2 / 3, y: c.y + (q.y - c.y) * 2 / 3), c)
            case .addCurveToPoint: curve(p[0], p[1], p[2])
            case .closeSubpath: if last != start { line(to: start) }; out.closeSubpath()
            @unknown default: break
            }
        }
        return out
    }

    /// Separate outlines as editable paths.
    var bezierPaths: [BezierPath] {
        var out: [BezierPath] = [], current = BezierPath(vertices: [], isClosed: false)
        func v(_ p: CGPoint) -> Vec2 { Vec2(Double(p.x), Double(p.y)) }
        func flush() { if current.vertices.count > 1 { out.append(current) }; current = BezierPath(vertices: [], isClosed: false) }
        applyWithBlock { e in
            let p = e.pointee.points
            switch e.pointee.type {
            case .moveToPoint: flush(); current.vertices = [PathVertex(v(p[0]))]
            case .addLineToPoint: current.vertices.append(PathVertex(v(p[0])))
            case .addQuadCurveToPoint:
                guard let l = current.vertices.last?.point else { return }
                let q = v(p[0]), c = v(p[1])
                current.vertices[current.vertices.count - 1].outTangent = (q - l) * (2.0 / 3)
                current.vertices.append(PathVertex(c, in: (q - c) * (2.0 / 3)))
            case .addCurveToPoint:
                guard let l = current.vertices.last?.point else { return }
                current.vertices[current.vertices.count - 1].outTangent = v(p[0]) - l
                current.vertices.append(PathVertex(v(p[2]), in: v(p[1]) - v(p[2])))
            case .closeSubpath:
                if let a = current.vertices.first, let b = current.vertices.last, current.vertices.count > 2, simd_distance(a.point, b.point) < 1e-6 {
                    current.vertices[0].inTangent = b.inTangent; current.vertices.removeLast()
                }
                current.isClosed = true; flush()
            @unknown default: break
            }
        }
        flush()
        return out
    }
}

extension Pass {
    /// Draws artwork on the CPU and copies it to a texture.
    func raster(_ drawing: VectorDrawing, origin: Vec2, scale: Double, width: Int, height: Int, format: MTLPixelFormat = .bgra8Unorm) throws -> Surface {
        let mono = format == .r8Unorm, bpp = mono ? 1 : 4, row = (width * bpp + 255) & ~255
        guard let b = gpu.device.makeBuffer(length: row * height, options: .storageModeShared) else { throw RenderError.outOfMemory }
        memset(b.contents(), 0, row * height)
        let info = mono ? CGImageAlphaInfo.none.rawValue : CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: b.contents(), width: width, height: height, bitsPerComponent: 8, bytesPerRow: row,
                                  space: mono ? CGColorSpaceCreateDeviceGray() : sRGB, bitmapInfo: info) else { throw RenderError.outOfMemory }
        ctx.translateBy(x: 0, y: CGFloat(height)); ctx.scaleBy(x: CGFloat(scale), y: -CGFloat(scale)); ctx.translateBy(x: CGFloat(-origin.x), y: CGFloat(-origin.y))
        ctx.setShouldAntialias(true); ctx.setAllowsFontSmoothing(false); ctx.interpolationQuality = .high
        drawing.draw(ctx, scale)
        ctx.flush()
        return try upload(b, bytesPerRow: row, width: width, height: height, format: format)
    }

    func upload(_ b: MTLBuffer, bytesPerRow: Int, width: Int, height: Int, format: MTLPixelFormat) throws -> Surface {
        let s = try surface(width, height, format)
        blit { $0.copy(from: b, sourceOffset: 0, sourceBytesPerRow: bytesPerRow, sourceBytesPerImage: bytesPerRow * height, sourceSize: MTLSize(width: width, height: height, depth: 1),
                       to: s.texture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)) }
        return s
    }
}
