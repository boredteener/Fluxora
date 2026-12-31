import XCTest
import simd
@testable import FluxoraCore
@testable import FluxoraRender

final class CompositingTests: XCTestCase {
    private let bench = Bench.shared

    private func comp(_ w: Int = 640, _ h: Int = 360, _ layers: [Layer]) -> Project {
        var c = Composition(name: "Main", width: w, height: h, fps: 30, duration: 4)
        c.layers = layers
        var p = Project(name: "Test", composition: c)
        p.assets = [bench.photo, bench.map, bench.green, bench.lut]
        return p
    }

    private func picture(_ p: Project, at t: Double = 0, scale: Double = 1, final: Bool = true, alpha: Bool = false) throws -> CGImage {
        let r = Renderer(gpu: bench.gpu, project: p, mediaFolder: bench.folder)
        r.settings = final ? .final(scale: scale) : .preview(scale: scale)
        let i = try r.image(p.mainCompositionID, at: t, keepsAlpha: alpha)
        XCTAssertTrue(r.problems.isEmpty, "\(r.problems)")
        return i
    }

    private func solid(_ name: String, _ w: Double, _ h: Double, _ c: [Double], at p: [Double]) -> Layer {
        Layer(name: name, content: .solid(SolidContent(width: w, height: h, color: c)), duration: 4, transform: Transform(anchor: [w / 2, h / 2, 0], position: p.count > 2 ? p : p + [0]))
    }

    private func photo(_ w: Int = 640, _ h: Int = 360) -> Layer {
        var l = Layer(name: "Photo", content: .image(bench.photo.id), duration: 4, transform: Transform(anchor: [640, 360, 0], position: [Double(w) / 2, Double(h) / 2, 0]))
        l.transform.scale = Property([Double(w) / 12.8, Double(w) / 12.8, 100])
        return l
    }

    func testPlacementIsExact() throws {
        let p = Pixels(try picture(comp(64, 48, [solid("Box", 20, 10, [1, 0.5, 0.25, 1], at: [30, 25])])))
        XCTAssertEqual(p[20, 20].x, 255); XCTAssertEqual(p[39, 29].x, 255)
        XCTAssertEqual(p[19, 25].x, 0); XCTAssertEqual(p[40, 25].x, 0); XCTAssertEqual(p[30, 19].x, 0); XCTAssertEqual(p[30, 30].x, 0)
        XCTAssertEqual(Double(p[30, 25].y), 127.5, accuracy: 1.5); XCTAssertEqual(Double(p[30, 25].z), 63.75, accuracy: 1.5)
        // Half a pixel to the right gives edges that are half covered.
        let q = Pixels(try picture(comp(64, 48, [solid("Box", 20, 10, [1, 1, 1, 1], at: [30.5, 25])])))
        XCTAssertEqual(Double(q[20, 25].x), 127.5, accuracy: 3); XCTAssertEqual(Double(q[40, 25].x), 127.5, accuracy: 3)
    }

    func testPhotoPassesThroughUnchanged() throws {
        var l = Layer(name: "Photo", content: .image(bench.photo.id), duration: 4, transform: Transform(anchor: [640, 360, 0], position: [640, 360, 0]))
        let source = Pixels(ImageFile.load(bench.folder.appendingPathComponent("photo.png"))!), out = Pixels(try picture(comp(1280, 720, [l])))
        XCTAssertLessThanOrEqual(out.maxDifference(source), 1)
        l.transform.opacity = Property(50)
        let half = Pixels(try picture(comp(1280, 720, [l])))
        XCTAssertEqual(Double(half[300, 300].x), Double(source[300, 300].x) / 2, accuracy: 1.5)
    }

    func testBlendModesMatchTheirFormulas() throws {
        let b = [0.6, 0.3, 0.8], s = [0.4, 0.7, 0.2]
        let expected: [BlendMode: (Double, Double) -> Double] = [
            .normal: { _, s in s }, .multiply: { $0 * $1 }, .screen: { $0 + $1 - $0 * $1 }, .darken: { min($0, $1) }, .lighten: { max($0, $1) }, .add: { min($0 + $1, 1) }, .difference: { abs($0 - $1) },
            .exclusion: { $0 + $1 - 2 * $0 * $1 }, .subtract: { max($0 - $1, 0) }, .divide: { min($0 / $1, 1) }, .linearBurn: { max($0 + $1 - 1, 0) }, .colorBurn: { 1 - min(1, (1 - $0) / $1) }, .colorDodge: { min(1, $0 / (1 - $1)) },
            .overlay: { $0 < 0.5 ? 2 * $0 * $1 : 1 - 2 * (1 - $0) * (1 - $1) }, .hardLight: { $1 < 0.5 ? 2 * $0 * $1 : 1 - 2 * (1 - $0) * (1 - $1) }, .linearLight: { min(max($0 + 2 * $1 - 1, 0), 1) }, .pinLight: { $1 < 0.5 ? min($0, 2 * $1) : max($0, 2 * $1 - 1) },
        ]
        for (mode, f) in expected {
            var top = solid("Top", 32, 32, s + [1], at: [16, 16])
            top.blendMode = mode
            let p = Pixels(try picture(comp(32, 32, [top, solid("Base", 32, 32, b + [1], at: [16, 16])])))[16, 16]
            for (i, v) in [p.x, p.y, p.z].enumerated() { XCTAssertEqual(Double(v) / 255, f(b[i], s[i]), accuracy: 0.008, "\(mode.title) channel \(i)") }
        }
        var tiles: [(String, CGImage)] = []
        for mode in BlendMode.allCases {
            var top = Layer(name: "Map", content: .image(bench.map.id), duration: 4, transform: Transform(anchor: [320, 180, 0], position: [320, 180, 0]))
            top.blendMode = mode; top.transform.opacity = Property(80)
            top.effects = [EffectCatalog.spec("color.gradientmap")!.makeInstance()]
            tiles.append((mode.title, try picture(comp([top, photo()]))))
        }
        Out.sheet(tiles, columns: 7, name: "compositing-blend-modes.jpg", cell: 220)
    }

    private func comp(_ layers: [Layer]) -> Project { comp(640, 360, layers) }

    func testMattesMasksAndDepth() throws {
        var tiles: [(String, CGImage)] = []
        func add(_ name: String, _ p: Project, at t: Double = 0.5) throws { tiles.append((name, try picture(p, at: t))) }

        var text = Layer(name: "Title", content: .text(TextContent(string: "MATTE", size: 170)), duration: 4, transform: Transform(anchor: [320, 180, 0], position: [320, 180, 0]))
        for mode in MatteMode.allCases {
            var l = photo(); l.matte = MatteLink(layerID: text.id, mode: mode)
            var hidden = text; hidden.isVisible = false
            try add("Matte \(mode.title)", comp([hidden, l]))
        }
        var masked = photo()
        var a = Mask(name: "A", path: .ellipse(center: [420, 420], radius: [260, 260])), b = Mask(name: "B", path: .rectangle(x: 500, y: 200, width: 500, height: 360, radius: 60))
        masked.masks = [a]; try add("Mask", comp([masked]))
        a.feather = Property([160, 160]); masked.masks = [a]; try add("Feather 160", comp([masked]))
        a.feather = Property([0, 0]); b.mode = .subtract; masked.masks = [a, b]; try add("Subtract", comp([masked]))
        b.mode = .intersect; masked.masks = [a, b]; try add("Intersect", comp([masked]))
        b.mode = .difference; masked.masks = [a, b]; try add("Difference", comp([masked]))
        a.isInverted = true; masked.masks = [a]; try add("Inverted", comp([masked]))
        a.isInverted = false; a.expansion = Property(-80); masked.masks = [a]; try add("Expansion -80", comp([masked]))

        var turned = photo(); turned.is3D = true; turned.transform.rotationY = Property(48)
        try add("Turned 48° in 3D", comp([turned]))
        var lamp = Layer(name: "Light", content: .light(LightContent(kind: .spot, pointOfInterest: [320, 180, 0])), duration: 4, transform: Transform(position: [150, -40, -420]))
        turned.transform.rotationY = Property(18)
        try add("Spot light", comp([lamp, turned]))
        lamp = Layer(name: "Light", content: .light(LightContent(kind: .point)), duration: 4, transform: Transform(position: [500, 100, -160]))
        try add("Point light", comp([lamp, turned]))

        var camera = CameraContent(width: 640, height: 360); camera.depthOfField = true; camera.aperture = Property(60)
        camera.focusDistance = Property(889)
        let eye = Layer(name: "Camera", content: .camera(camera), duration: 4, transform: Transform(position: [500, 60, -860]))
        var near = solid("Near", 120, 120, [0.9, 0.2, 0.2, 1], at: [200, 200, -420]), middle = solid("Middle", 120, 120, [0.2, 0.8, 0.3, 1], at: [330, 200, 0]), far = solid("Far", 200, 200, [0.2, 0.4, 0.95, 1], at: [520, 160, 900])
        near.is3D = true; middle.is3D = true; far.is3D = true
        try add("Camera and focus", comp([eye, far, near, middle, solid("Back", 640, 360, [0.12, 0.12, 0.14, 1], at: [320, 180])]))

        var fast = solid("Fast", 60, 60, [1, 0.8, 0.2, 1], at: [0, 180])
        fast.transform.position = Property([0, 180, 0], keyframes: [Keyframe(time: 0, value: [0, 180, 0]), Keyframe(time: 1, value: [2400, 180, 0])]); fast.motionBlur = true
        try add("Motion blur", comp([fast]), at: 0.13)
        var spin = photo(); spin.transform.rotation = Property([0], keyframes: [Keyframe(time: 0, value: [0]), Keyframe(time: 1, value: [500])]); spin.motionBlur = true
        try add("Spin blur", comp([spin]))
        var tint = Layer(name: "Adjust", content: .adjustment, duration: 4, transform: Transform(anchor: [320, 180, 0], position: [320, 180, 0]))
        tint.effects = [EffectCatalog.spec("color.bw")!.makeInstance()]; tint.masks = [Mask(name: "M", path: .rectangle(x: 0, y: 0, width: 320, height: 360))]
        try add("Adjustment, masked", comp([tint, photo()]))
        tint.masks = []; tint.transform.scale = Property([50, 50, 100]); tint.transform.rotation = Property(20)
        try add("Adjustment, moved", comp([tint, photo()]))
        text.preservesTransparency = true
        try add("Keep transparency", comp([text, solid("S", 300, 200, [0.2, 0.3, 0.9, 1], at: [320, 180])]))
        Out.sheet(tiles, columns: 5, name: "compositing-layers.jpg")
    }

    func testTextAndShapes() throws {
        var tiles: [(String, CGImage)] = []
        func add(_ name: String, _ content: LayerContent, at t: Double = 0.5, back: Bool = true, _ change: (inout Layer) -> Void = { _ in }) throws {
            var l = Layer(name: "L", content: content, duration: 4, transform: Transform(anchor: [320, 180, 0], position: [320, 180, 0]))
            change(&l)
            tiles.append((name, try picture(comp(back ? [l, solid("Back", 640, 360, [0.1, 0.12, 0.17, 1], at: [320, 180])] : [l]), at: t)))
        }
        func text(_ s: String, _ size: Double = 110, _ change: (inout TextContent) -> Void = { _ in }) -> LayerContent { var t = TextContent(string: s, size: size); change(&t); return .text(t) }
        try add("Plain", text("Velocity"))
        try add("Gradient, stroke, shadow", text("Velocity") {
            $0.fill = Paint(kind: .linearGradient, stops: [GradientStop(0, [1, 0.9, 0.4, 1]), GradientStop(1, [0.95, 0.3, 0.2, 1])]); $0.strokes = [Stroke(paint: Paint(color: [0.05, 0.05, 0.1, 1]), width: 10)]; $0.strokes[0].isBehindFill = true
            $0.shadow.isEnabled = true
        })
        try add("Three lines, right", text("One line\nand another\nthen the last", 56) { $0.alignment = .trailing })
        try add("Boxed, justified", text("A longer paragraph wraps inside its box and both of its edges line up.", 36) { $0.boxWidth = Property(420); $0.alignment = .justified })
        for style in TextWarp.Style.allCases where style != .none { try add("Warp \(style.title)", text("WARPED", 100) { $0.warp.style = style }) }
        try add("On a circle", text("TEXT AROUND A CIRCLE  ", 44) { $0.pathOptions = TextPathOptions(path: .ellipse(center: [320, 180], radius: [120, 120])); $0.alignment = .leading; $0.tracking = Property(120) })
        var rise = TextAnimator(name: "Rise"); rise.position = Property([0, 90, 0]); rise.opacity = Property(0); rise.rotation = Property([0, 0, 40]); rise.selector.shape = .rampUp; rise.selector.offset = Property([-100], keyframes: [Keyframe(time: 0, value: [-100]), Keyframe(time: 1, value: [100])])
        for t in [0.2, 0.5, 0.8] { try add("Animator at \(t)", text("ANIMATE", 100) { $0.animators = [rise] }, at: t) }
        var flip = TextAnimator(name: "Flip"); flip.rotation = Property([0, 80, 0]); flip.blur = Property(14); flip.fillColor = Property([1, 0.2, 0.3, 1]); flip.selector.unit = .words; flip.selector.start = Property(50)
        try add("By word, turned, blurred", text("two words", 100) { $0.animators = [flip] })
        var wiggle = TextAnimator(name: "Wiggle"); wiggle.selector.kind = .wiggly; wiggle.position = Property([0, 40, 0]); wiggle.rotation = Property([0, 0, 25]); wiggle.fillHue = Property(120)
        try add("Wiggly", text("WIGGLE", 100) { $0.animators = [wiggle]; $0.fill = Paint(color: [1, 0.4, 0.2, 1]) })
        var decode = TextAnimator(name: "Decode"); decode.characterOffset = Property(12); decode.selector.start = Property(40)
        try add("Decode", text("DECODE", 100) { $0.animators = [decode] })
        try add("Emoji and script", text("Hi 👋🏽 مرحبا 日本", 70))

        func item(_ g: ShapeGeometry, _ c: [Double] = [0.95, 0.55, 0.15, 1], _ change: (inout ShapeItem) -> Void = { _ in }) -> LayerContent { var i = ShapeItem(name: "S", geometry: g, fill: Paint(color: c)); change(&i); return .shape(ShapeContent(items: [i])) }
        let star = ShapeGeometry.star(points: Property(5), outer: Property(130), inner: Property(60), roundness: Property(0)), box = ShapeGeometry.rectangle(size: Property([260, 160]), radius: Property(0))
        try add("Star", item(star))
        try add("Round corners 24", item(star) { $0.roundCorners = Property(24) })
        try add("Pucker 40", item(box) { $0.puckerBloat = Property(40) })
        try add("Zig zag", item(box) { $0.zigZag = Property([10, 6]) })
        try add("Twist", item(box) { $0.twist = Property(80) })
        try add("Wiggle path", item(box) { $0.wigglePath = Property([24, 6, 2]) })
        try add("Offset +30", item(star) { $0.offsetPath = Property(30); $0.stroke = Stroke(paint: Paint(color: [1, 1, 1, 1]), width: 3) })
        try add("Trim 10-60%", item(star) { $0.fill = Paint(kind: .none); $0.stroke = Stroke(paint: Paint(color: [0.3, 0.8, 1, 1]), width: 14); $0.trim.isEnabled = true; $0.trim.start = Property(10); $0.trim.end = Property(60) })
        try add("Dashes", item(box) { $0.fill = Paint(kind: .none); $0.stroke = Stroke(paint: Paint(color: [0.3, 1, 0.6, 1]), width: 8); $0.stroke.dash = Property([24, 18]) })
        try add("Repeater", item(.rectangle(size: Property([24, 90]), radius: Property(12))) { $0.repeater.isEnabled = true; $0.repeater.copies = Property(12); $0.repeater.position = Property([0, 0]); $0.repeater.rotation = Property(30); $0.repeater.endOpacity = Property(10); $0.repeater.offset = Property(0) })
        try add("Radial gradient", item(.ellipse(size: Property([240, 240]))) { $0.fill = Paint(kind: .radialGradient, stops: [GradientStop(0, [1, 1, 0.8, 1]), GradientStop(1, [0.8, 0.1, 0.4, 1])]); $0.fill.start = Property([0.35, 0.3]); $0.fill.end = Property([1, 0.9]) })
        Out.sheet(tiles, columns: 6, name: "text-and-shapes.jpg", cell: 260)
    }

    func testParticlesAndText3D() throws {
        var tiles: [(String, CGImage)] = []
        for preset in ParticleContent.presets {
            let l = Layer(name: preset.name, content: .particles(preset.content), duration: 4, transform: Transform(anchor: [960, 540, 0], position: [960, 540, 0]))
            tiles.append((preset.name, try picture(comp(1920, 1080, [l]), at: 0.6, scale: 1.0 / 3)))
        }
        for style in MaterialStyle.allCases {
            var t = Text3DContent(string: "Depth 8&"); t.frontMaterial = style; t.sideMaterial = style; t.size = Property(330); t.depth = Property(110); t.bevelSize = Property(9)
            t.frontColor = style == .neon ? Property([0.2, 1, 0.8, 1]) : Property([1, 1, 1, 1]); if style == .matte || style == .plastic { t.frontColor = Property([0.85, 0.2, 0.15, 1]); t.sideColor = Property([0.4, 0.08, 0.08, 1]) }
            var l = Layer(name: "3D", content: .text3D(t), duration: 4, transform: Transform(anchor: [960, 540, 0], position: [960, 540, 0]))
            l.is3D = true; l.transform.rotationY = Property(-28); l.transform.rotationX = Property(10)
            tiles.append(("3D \(style.title)", try picture(comp(1920, 1080, [l, solid("Back", 1920, 1080, [0.16, 0.17, 0.2, 1], at: [960, 540])]), at: 0.6, scale: 1.0 / 3)))
        }
        Out.sheet(tiles, columns: 4, name: "particles-and-3d-text.jpg", cell: 380)
    }

    /// Triangles must cover exactly the area of the letters they came from.
    func testLetterTriangulation() {
        for name in ["HelveticaNeue-Bold", "TimesNewRomanPSMT", "Courier"] {
            let font = FontLibrary.shared.font(name, size: 100)
            for c in "ABDOPQRSabdegijk&@%8906#$" {
                var u = Array(String(c).utf16), g = [CGGlyph](repeating: 0, count: 1)
                guard CTFontGetGlyphsForCharacters(font, &u, &g, 1), let path = CTFontCreatePathForGlyph(font, g[0], nil) else { continue }
                let rings = path.normalized(using: .winding).bezierPaths.map { $0.flattened(tolerance: 0.05) }.filter { $0.count > 2 && abs(Triangulator.area($0)) > 0.05 }
                let sorted = Triangulator.oriented(rings), area = sorted.reduce(0) { $0 + Triangulator.area($1.points) }, t = Triangulator.triangles(sorted)
                let covered = stride(from: 0, to: t.count - 2, by: 3).reduce(0.0) { $0 + abs(Triangulator.area([t[$1], t[$1 + 1], t[$1 + 2]])) }
                XCTAssertEqual(covered, area, accuracy: area * 0.01, "\(name) \(c)")
            }
        }
    }
}
