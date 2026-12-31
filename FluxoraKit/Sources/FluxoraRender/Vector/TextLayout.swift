import CoreGraphics
import CoreText
import Foundation
import simd
import FluxoraCore

/// Fonts by name, including files imported into the project.
public final class FontLibrary: @unchecked Sendable {
    public static let shared = FontLibrary()
    private let lock = NSLock()
    private var registered: [URL: String] = [:]
    private var fonts: [String: CTFont] = [:]
    private var outlines: [String: CGPath] = [:]

    /// Makes a font file usable and returns its PostScript name.
    @discardableResult
    public func register(_ url: URL) -> String? {
        lock.lock(); defer { lock.unlock() }
        if let n = registered[url] { return n }
        guard let d = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor], let first = d.first,
              let name = CTFontDescriptorCopyAttribute(first, kCTFontNameAttribute) as? String else { return nil }
        // Registering twice only reports an error for the second call, which is harmless.
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        registered[url] = name
        return name
    }

    func font(_ name: String, size: Double) -> CTFont {
        let key = "\(name)|\(size)"
        lock.lock(); defer { lock.unlock() }
        if let f = fonts[key] { return f }
        if fonts.count > 200 { fonts.removeAll() }
        let f = CTFontCreateWithName(name as CFString, CGFloat(max(size, 0.1)), nil)
        fonts[key] = f
        return f
    }

    func outline(_ glyph: CGGlyph, _ font: CTFont) -> CGPath? {
        let key = "\(CTFontCopyPostScriptName(font))|\(CTFontGetSize(font))|\(glyph)"
        lock.lock(); defer { lock.unlock() }
        if let p = outlines[key] { return p }
        guard let p = CTFontCreatePathForGlyph(font, glyph, nil) else { return nil }
        if outlines.count > 4000 { outlines.removeAll() }
        outlines[key] = p
        return p
    }

    public static func hasColorGlyphs(_ font: CTFont) -> Bool { CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs) }
}

/// One character in its final place.
struct GlyphDraw {
    var glyph: CGGlyph
    var font: CTFont
    /// Finished outline in layer coordinates, or nil for color emoji.
    var path: CGPath?
    /// Glyph space to layer space, used for emoji.
    var place: CGAffineTransform
    var opacity = 1.0
    var blur = 0.0
    var extraStroke = 0.0
    var fill: [Double]?
    var hue = 0.0
}

/// An animator's values at one moment, read once instead of once per letter.
private struct AnimatorValues {
    var position, rotation: SIMD3<Double>
    var scale, anchor: Vec2
    var skew, opacity, baselineShift, blur, strokeWidth, fillHue: Double
    var fillColor: [Double]?

    init(_ a: TextAnimator, _ v: LayerValues) {
        let p = v(a.position), r = v(a.rotation)
        position = SIMD3(p[0], p[1], p.count > 2 ? p[2] : 0)
        rotation = r.count > 2 ? SIMD3(r[0], r[1], r[2]) : SIMD3(0, 0, r[0])
        scale = v.v2(a.scale) / 100; anchor = v.v2(a.anchor)
        skew = v.s(a.skew); opacity = v.s(a.opacity) / 100; baselineShift = v.s(a.baselineShift)
        blur = v.s(a.blur); strokeWidth = v.s(a.strokeWidth); fillHue = v.s(a.fillHue)
        fillColor = a.fillColor.map { v($0) }
    }
}

struct TextLayout {
    var glyphs: [GlyphDraw] = []
    /// Text block before animators.
    var block = CGRect.zero

    private struct Item {
        var glyph: CGGlyph, font: CTFont, x: Double, advance: Double, line: Int, character: Int
    }

    private struct Units { var index: [SelectorUnit: [Int]] = [:]; var count: [SelectorUnit: Int] = [:] }

    init(_ t: TextContent, _ v: LayerValues, center: Vec2, fontName: String) {
        let size = max(v.s(t.size), 0.1), font = FontLibrary.shared.font(fontName, size: size)
        var characters = Array(t.string(at: v.time)); guard !characters.isEmpty else { return }
        let box = v.s(t.boxWidth), splits = !t.animators.isEmpty || abs(v.s(t.tracking)) > 0.01 || t.pathOptions != nil
        var (items, lines) = Self.shape(characters, font: font, box: box, alignment: t.alignment, separate: splits)

        // Which character, word and line each character belongs to.
        var units = Units()
        var lineOf = [Int](repeating: 0, count: characters.count)
        for i in items where i.character < lineOf.count { lineOf[i.character] = i.line }
        var chars: [Int] = [], solid: [Int] = [], words: [Int] = [], c = 0, s = 0, w = -1, inWord = false
        for ch in characters {
            chars.append(c); if !ch.isNewline { c += 1 }
            solid.append(s); if !ch.isWhitespace { s += 1 }
            if ch.isWhitespace { inWord = false } else if !inWord { w += 1; inWord = true }
            words.append(max(w, 0))
        }
        units.index = [.characters: chars, .charactersExcludingSpaces: solid, .words: words, .lines: lineOf]
        units.count = [.characters: max(c, 1), .charactersExcludingSpaces: max(s, 1), .words: max(w + 1, 1), .lines: max(lines, 1)]

        let animators = t.animators.map { a in (a, Self.amounts(a.selector, v, units, count: characters.count)) }
        let offsets = t.animators.map { AnimatorValues($0, v) }

        // Decode style effects change letters, so the text is shaped again with the new ones.
        for (a, amount) in animators {
            let o = v.s(a.characterOffset)
            guard abs(o) >= 0.5 else { continue }
            for i in characters.indices { characters[i] = Self.shifted(characters[i], by: Int((o * amount[i]).rounded())) }
        }
        if characters != Array(t.string(at: v.time)) { (items, lines) = Self.shape(characters, font: font, box: box, alignment: t.alignment, separate: splits) }

        // Tracking moves everything after it, so it is added up along each line before aligning.
        let baseTracking = v.s(t.tracking) / 1000 * size
        var extra = [Double](repeating: 0, count: characters.count)
        for (a, amount) in animators { let k = v.s(a.tracking) / 1000 * size; if k != 0 { for i in extra.indices { extra[i] += k * amount[i] } } }
        var widths = [Double](repeating: 0, count: lines), shift = [Double](repeating: 0, count: lines)
        for i in items.indices {
            let l = items[i].line
            items[i].x += shift[l]
            let k = baseTracking + (items[i].character < extra.count ? extra[items[i].character] : 0)
            shift[l] += k
            widths[l] = max(widths[l], items[i].x + items[i].advance)
        }
        let blockWidth = box > 0 ? box : widths.max() ?? 0, leading = v.s(t.lineSpacing) / 100 * size, cap = Double(CTFontGetCapHeight(font))
        let first = -Double(lines - 1) * leading / 2 + cap / 2
        let ascent = Double(CTFontGetAscent(font)), descent = Double(CTFontGetDescent(font))
        block = CGRect(x: center.x - blockWidth / 2, y: center.y + first - ascent, width: blockWidth, height: Double(lines - 1) * leading + ascent + descent)

        let measure = t.pathOptions.map { o -> PathMeasure in
            var p = o.path.path(at: v.time)
            if o.isReversed { p = BezierPath(vertices: p.vertices.reversed().map { PathVertex($0.point, in: $0.outTangent, out: $0.inTangent) }, isClosed: p.isClosed) }
            return PathMeasure(p)
        }
        let margin = t.pathOptions.map { v.s($0.firstMargin) } ?? 0
        let warp = WarpFunction(t.warp, v, block: block)

        let baseColor = t.fill.kind == .solid ? v(t.fill.color) : t.fill.stops.first?.color ?? [1, 1, 1, 1]
        for item in items {
            let i = min(item.character, characters.count - 1)
            if characters[i].isWhitespace { continue }
            let free = blockWidth - widths[item.line]
            let lineStart: Double
            switch t.alignment { case .leading, .justified: lineStart = 0; case .center: lineStart = free / 2; case .trailing: lineStart = free }
            let x = lineStart + item.x; var y = first + Double(item.line) * leading
            var g = GlyphDraw(glyph: item.glyph, font: item.font, path: nil, place: .identity)
            var offset = SIMD3<Double>.zero, scale = Vec2(1, 1), turn = SIMD3<Double>.zero, skew = 0.0, anchor = Vec2.zero, alpha = 1.0
            for (n, (_, amount)) in animators.enumerated() {
                let k = amount[i], o = offsets[n]
                guard abs(k) > 1e-5 else { continue }
                let inside = min(max(k, 0), 1)
                offset += o.position * k
                scale *= Vec2(1, 1) + (o.scale - Vec2(1, 1)) * k
                turn += o.rotation * k
                anchor += o.anchor * k
                skew += o.skew * k
                alpha *= min(max(1 + (o.opacity - 1) * inside, 0), 1)
                y -= o.baselineShift * k
                g.blur += max(0, o.blur * abs(k)); g.extraStroke += o.strokeWidth * k; g.hue += o.fillHue * k
                if let to = o.fillColor {
                    let from = g.fill ?? baseColor
                    g.fill = zip(from, to).map { $0 + ($1 - $0) * inside }
                }
            }
            guard alpha > 0.001 else { continue }
            g.opacity = alpha
            // The pivot sits in the middle of the letter on its own baseline half height.
            let half = item.advance / 2, pivot = Vec2(half + anchor.x, -cap / 2 + anchor.y)
            var m = CGAffineTransform(scaleX: 1, y: -1).concatenating(CGAffineTransform(translationX: -pivot.x, y: -pivot.y))
            if skew != 0 { m = m.concatenating(CGAffineTransform(a: 1, b: 0, c: -tan(min(max(skew, -80), 80) * .pi / 180), d: 1, tx: 0, ty: 0)) }
            m = m.concatenating(CGAffineTransform(scaleX: scale.x, y: scale.y)).concatenating(CGAffineTransform(rotationAngle: turn.z * .pi / 180))
            var target = Vec2(x + pivot.x - blockWidth / 2, y + pivot.y)
            if let measure, let o = t.pathOptions {
                let along = measure.sample(at: margin + x + pivot.x), n = Vec2(-along.direction.y, along.direction.x), up = target.y
                target = along.point - center
                if o.isPerpendicular {
                    m = m.concatenating(CGAffineTransform(rotationAngle: atan2(along.direction.y, along.direction.x)))
                    target += n * up
                } else { target.y += up }
            }
            target += Vec2(offset.x, offset.y) + center
            // Depth and tilt use the same perspective as the default camera.
            let depth = 3000.0, needsDepth = turn.x != 0 || turn.y != 0 || offset.z != 0
            let place = m.concatenating(CGAffineTransform(translationX: target.x, y: target.y))
            g.place = place
            if !FontLibrary.hasColorGlyphs(item.font), let outline = FontLibrary.shared.outline(item.glyph, item.font) {
                if needsDepth {
                    let rx = turn.x * .pi / 180, ry = turn.y * .pi / 180
                    g.path = outline.mapped(maxSegment: CGFloat(size / 12)) { p in
                        let q = p.applying(m), dx = Double(q.x), dy = Double(q.y)
                        let y1 = dy * cos(rx), z1 = dy * sin(rx), x2 = dx * cos(ry) + z1 * sin(ry), z2 = -dx * sin(ry) + z1 * cos(ry)
                        let w = depth / max(depth + z2 + offset.z, 10)
                        return CGPoint(x: center.x + (target.x + x2 - center.x) * w, y: center.y + (target.y + y1 - center.y) * w)
                    }
                } else {
                    var full = place
                    g.path = outline.copy(using: &full)
                }
                if let warp { g.path = g.path?.mapped(maxSegment: CGFloat(size / 10), warp.apply) }
            }
            glyphs.append(g)
        }
    }

    /// Splits text into lines and letters with proper kerning and fallback fonts.
    private static func shape(_ characters: [Character], font: CTFont, box: Double, alignment: TextAlignment, separate: Bool) -> ([Item], Int) {
        let string = String(characters) as NSString
        // Maps text storage positions to character numbers.
        var owner = [Int](); owner.reserveCapacity(string.length)
        for (i, c) in characters.enumerated() { for _ in 0..<String(c).utf16.count { owner.append(i) } }
        var attributes: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): font]
        if separate { attributes[NSAttributedString.Key(kCTLigatureAttributeName as String)] = 0 }
        let text = NSAttributedString(string: string as String, attributes: attributes), setter = CTTypesetterCreateWithAttributedString(text)
        var items: [Item] = [], line = 0, start = 0
        while start < string.length {
            let paragraph = string.lineRange(for: NSRange(location: start, length: 0)); var at = start
            let end = NSMaxRange(paragraph)
            repeat {
                let n = box > 0 ? max(1, CTTypesetterSuggestLineBreak(setter, at, box)) : end - at
                let length = min(n, end - at)
                var ct = CTTypesetterCreateLine(setter, CFRange(location: at, length: length))
                if alignment == .justified, box > 0, at + length < end, let j = CTLineCreateJustifiedLine(ct, 1, box) { ct = j }
                for run in CTLineGetGlyphRuns(ct) as! [CTRun] {
                    let count = CTRunGetGlyphCount(run)
                    guard count > 0 else { continue }
                    var g = [CGGlyph](repeating: 0, count: count), p = [CGPoint](repeating: .zero, count: count), a = [CGSize](repeating: .zero, count: count), idx = [CFIndex](repeating: 0, count: count)
                    let all = CFRange(location: 0, length: 0)
                    CTRunGetGlyphs(run, all, &g); CTRunGetPositions(run, all, &p); CTRunGetAdvances(run, all, &a); CTRunGetStringIndices(run, all, &idx)
                    let f = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName as String] as! CTFont
                    for k in 0..<count {
                        let character = owner.indices.contains(idx[k]) ? owner[idx[k]] : 0
                        items.append(Item(glyph: g[k], font: f, x: Double(p[k].x), advance: Double(a[k].width), line: line, character: character))
                    }
                }
                at += length; line += 1
            } while at < end
            start = end
        }
        if characters.last?.isNewline == true { line += 1 }
        return (items, max(line, 1))
    }

    private static func shifted(_ c: Character, by n: Int) -> Character {
        guard n != 0, let a = c.asciiValue else { return c }
        func wrap(_ base: UInt8, _ size: Int) -> Character { Character(UnicodeScalar(base + UInt8(((Int(a - base) + n) % size + size) % size))) }
        switch a { case 65...90: return wrap(65, 26); case 97...122: return wrap(97, 26); case 48...57: return wrap(48, 10); default: return c }
    }

    /// How much each character is affected. Range gives 0...1, wiggly -1...1.
    private static func amounts(_ s: TextSelector, _ v: LayerValues, _ units: Units, count: Int) -> [Double] {
        let index = units.index[s.unit]!, n = units.count[s.unit]!, amount = v.s(s.amount) / 100
        if s.kind == .wiggly {
            let rate = v.s(s.wigglesPerSecond), together = min(max(v.s(s.correlation) / 100, 0), 1), t = v.time * rate
            let apart: Double = max(1 - together, 0), seed: Double = Double(s.seed) * 3.1
            return (0..<count).map { i -> Double in
                let place: Double = Double(index[i]) * apart
                return smoothNoise(t + place * 1.37, seed + place * 7.7) * amount
            }
        }
        var order = Array(0..<n)
        if s.randomizesOrder { order.sort { steppedRandom(Double($0), Double(s.seed) + 0.5) < steppedRandom(Double($1), Double(s.seed) + 0.5) } }
        var rank = [Int](repeating: 0, count: n); for (r, u) in order.enumerated() { rank[u] = r }
        let offset = v.s(s.offset) / 100
        var a = v.s(s.start) / 100 + offset, b = v.s(s.end) / 100 + offset
        if a > b { swap(&a, &b) }
        let high = min(max(v.s(s.easeHigh) / 100, -1), 1), low = min(max(v.s(s.easeLow) / 100, -1), 1), smooth = min(max(v.s(s.smoothness) / 100, 0), 1)
        func ease(_ x: Double) -> Double {
            guard high != 0 || low != 0 else { return x }
            return CubicSegment(t0: 0, v0: 0, t1: 1, v1: 1, x1: max(low, 0), y1: max(-low, 0), x2: 1 - max(high, 0), y2: 1 - max(-high, 0)).value(at: x)
        }
        let values = (0..<n).map { u -> Double in
            let i = Double(rank[u]), lo = i / Double(n), hi = (i + 1) / Double(n), mid = (lo + hi) / 2, span = max(b - a, 1e-9), x = (mid - a) / span
            var r: Double
            switch s.shape {
            case .square:
                let cover = max(0, min(hi, b) - max(lo, a)) * Double(n)
                // Without smoothness a letter switches at once when half of it is covered.
                r = smooth >= 1 ? cover : min(max((cover - 0.5) / max(smooth, 1e-3) + 0.5, 0), 1)
            case .rampUp: r = min(max(x, 0), 1)
            case .rampDown: r = 1 - min(max(x, 0), 1)
            case .triangle: r = x <= 0 || x >= 1 ? 0 : 1 - abs(2 * x - 1)
            case .round: r = x <= 0 || x >= 1 ? 0 : (1 - (2 * x - 1) * (2 * x - 1)).squareRoot()
            case .smooth: r = x <= 0 || x >= 1 ? 0 : 0.5 - 0.5 * cos(x * 2 * .pi)
            }
            r = ease(min(max(r, 0), 1))
            return r * amount
        }
        return (0..<count).map { values[min(index[$0], n - 1)] }
    }
}

/// Bends finished letters inside the text block's frame.
struct WarpFunction {
    let style: TextWarp.Style, bend: Double, horizontal: Double, vertical: Double, block: CGRect

    init?(_ w: TextWarp, _ v: LayerValues, block: CGRect) {
        bend = v.s(w.bend) / 100; horizontal = v.s(w.horizontal) / 100; vertical = v.s(w.vertical) / 100
        style = w.style; self.block = block
        if w.style == .none, horizontal == 0, vertical == 0 { return nil }
        if block.width < 1 || block.height < 1 { return nil }
    }

    func apply(_ p: CGPoint) -> CGPoint {
        let hw = Double(block.width) / 2, hh = Double(block.height) / 2, cx = Double(block.midX), cy = Double(block.midY)
        var x = (Double(p.x) - cx) / hw, y = (Double(p.y) - cy) / hh; let b = bend
        switch style {
        case .none: break
        case .arc:
            let a = b * .pi / 2
            if abs(a) > 1e-3 { let r = hw / a, q = r - y * hh, t = x * a; x = sin(t) * q / hw; y = (r - cos(t) * q) / hh; y -= (r - cos(a * 0.6) * r) / hh * 0.5 }
        case .arch: y -= b * (1 - x * x) * 1.2 - b * 0.6
        case .bulge: y *= 1 + b * (1 - x * x) * 1.4
        case .flag: y += b * sin(x * .pi) * 0.9
        case .wave: y += b * sin((x * 1.5 + 0.2 * y) * .pi) * 0.6; x += b * sin(y * .pi) * 0.04
        case .fish: y *= 1 + b * (x < 0.5 ? cos((x - 0.0) * .pi * 0.66) * 0.7 : (x - 0.5) * 2.2)
        case .rise: let u = min(max((x + 1) / 2, 0), 1); y -= b * (u * u * (3 - 2 * u) - 0.5) * 2
        case .inflate: let k = 1 + b * max(0, 1 - x * x * 0.8) * max(0, 1 - y * y * 0.5) * 0.6; x *= 1 + (k - 1) * 0.35; y *= k
        case .squeeze: x *= 1 - b * (1 - min(y * y, 1)) * 0.5
        case .twist: let a = b * x * .pi / 2; y = y * cos(a); x *= 1 + sin(a) * y * 0.06
        }
        y *= 1 + horizontal * x; x *= 1 + vertical * y
        return CGPoint(x: cx + x * hw, y: cy + y * hh)
    }
}

extension VectorDrawing {
    static func text(_ t: TextContent, _ v: LayerValues, center: Vec2, fontName: String) -> VectorDrawing? {
        let layout = TextLayout(t, v, center: center, fontName: fontName)
        guard !layout.glyphs.isEmpty else { return nil }
        let fill = ResolvedPaint(t.fill, v), strokes = t.strokes.map { ResolvedStroke($0, v) }, block = layout.block, size = v.s(t.size)
        let widest = strokes.map(\.width).max() ?? 0
        var bounds = CGRect.null
        for g in layout.glyphs {
            let r = g.path?.boundingBoxOfPath ?? CGRect(x: 0, y: -size * 0.3, width: size * 1.4, height: size * 1.5).applying(g.place)
            if r.isNull || r.isInfinite { continue }
            bounds = bounds.union(r.insetBy(dx: -(widest + max(g.extraStroke, 0)) * 0.75 - g.blur * 2 - 2, dy: -(widest + max(g.extraStroke, 0)) * 0.75 - g.blur * 2 - 2))
        }
        guard !bounds.isNull else { return nil }
        let shadow = t.shadow.isEnabled ? (color: v(t.shadow.color), opacity: v.s(t.shadow.opacity) / 100, angle: v.s(t.shadow.angle) * .pi / 180, distance: v.s(t.shadow.distance), soft: max(v.s(t.shadow.softness), 0)) : nil
        if let s = shadow { bounds = bounds.union(bounds.offsetBy(dx: cos(s.angle) * s.distance, dy: sin(s.angle) * s.distance).insetBy(dx: -s.soft * 1.6 - 1, dy: -s.soft * 1.6 - 1)) }

        func paint(_ ctx: CGContext, _ scale: Double) {
            func soften(_ g: GlyphDraw, _ color: [Double], _ body: () -> Void) {
                guard g.blur > 0.05 else { return body() }
                ctx.saveGState()
                let far = Double(ctx.width) * 2 + 4000
                ctx.setShadow(offset: CGSize(width: far, height: 0), blur: CGFloat(g.blur * scale * 2), color: cgColor(color))
                ctx.translateBy(x: CGFloat(-far / scale), y: 0)
                body()
                ctx.restoreGState()
            }
            let solid = fill.kind == .solid ? fill.color : fill.stops.first?.color ?? [1, 1, 1, 1]
            for s in strokes where s.isBehind { for g in layout.glyphs { if let p = g.path { soften(g, s.paint.color) { s.draw(p, in: ctx, bounds: block, extraWidth: g.extraStroke, opacity: g.opacity) } } } }
            for g in layout.glyphs {
                if let p = g.path {
                    soften(g, shiftHue(g.fill ?? solid, g.hue)) { fill.fill(p, in: ctx, bounds: block, opacity: g.opacity, override: g.fill, hue: g.hue) }
                    for s in strokes where !s.isBehind { soften(g, s.paint.color) { s.draw(p, in: ctx, bounds: block, extraWidth: g.extraStroke, opacity: g.opacity) } }
                    if strokes.isEmpty, g.extraStroke > 0.01 { ctx.setStrokeColor(cgColor(solid, opacity: g.opacity)); ctx.setLineWidth(CGFloat(g.extraStroke)); ctx.setLineJoin(.round); ctx.addPath(p); ctx.strokePath() }
                } else {
                    ctx.saveGState(); ctx.setAlpha(CGFloat(g.opacity)); ctx.concatenate(g.place)
                    var glyph = g.glyph, at = CGPoint.zero
                    ctx.textMatrix = .identity
                    CTFontDrawGlyphs(g.font, &glyph, &at, 1, ctx)
                    ctx.restoreGState()
                }
            }
        }
        return VectorDrawing(bounds: bounds) { ctx, scale in
            guard let s = shadow else { return paint(ctx, scale) }
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: cos(s.angle) * s.distance * scale, height: -sin(s.angle) * s.distance * scale), blur: CGFloat(s.soft * scale), color: cgColor(s.color, opacity: s.opacity))
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            paint(ctx, scale)
            ctx.endTransparencyLayer()
            ctx.restoreGState()
        }
    }
}
