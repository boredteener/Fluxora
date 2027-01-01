import XCTest
import simd
@testable import FluxoraCore
@testable import FluxoraRender

/// Renders every effect, checks that it does something of its own, and that each of its controls matters.
/// The contact sheets are looked at by eye as well; numbers alone cannot tell whether an effect looks right.
final class EffectTests: XCTestCase {
    private let meter = FakeMeter()
    /// Finding subjects needs the system's trained model, which may not recognise the drawn test figure. SubjectTests covers it.
    private let needsRealPictures: Set<String> = ["matte.subject"]

    /// One scene with a renderer, where effects can be swapped quickly.
    private final class Stage {
        let plain: Project, layer: UUID, comp: UUID, map: UUID, renderer: Renderer
        private var before: [Double: Pixels] = [:]
        init(_ bench: Bench, _ scene: Bench.Scene, _ meter: AudioMeter) {
            (plain, layer) = bench.effectProject(scene)
            comp = plain.mainCompositionID; map = plain.mainComposition.layers[1].id
            renderer = Renderer(gpu: bench.gpu, project: plain, mediaFolder: bench.folder)
            renderer.audio = meter
        }
        func image(_ e: EffectInstance?, _ t: Double) throws -> CGImage {
            var p = plain
            if let e { p.updateLayer(layer, in: comp) { $0.effects = [e] } }
            renderer.project = p
            return try renderer.image(comp, at: t, keepsAlpha: true)
        }
        func untouched(_ t: Double) throws -> Pixels {
            if let hit = before[t] { return hit }
            let p = Pixels(try image(nil, t))
            before[t] = p
            return p
        }
    }

    private func check(_ categories: [EffectCategory]) throws {
        let bench = Bench.shared
        var stages: [Bench.Scene: Stage] = [:]
        func stage(_ s: Bench.Scene) -> Stage { if let hit = stages[s] { return hit }; let new = Stage(bench, s, meter); stages[s] = new; return new }
        for category in categories {
            let start = Date()
            var items: [(String, CGImage)] = [], results: [(id: String, scene: Bench.Scene, picture: Pixels)] = [], weak: [String] = [], dead: [String] = []
            for spec in EffectCatalog.all where spec.category == category {
                if case .control? = EffectCatalog.byID[spec.id]?.render { continue }
                let scene = Bench.scene(for: spec.id), home = stage(scene)
                func instance(_ s: Stage) -> EffectInstance { bench.instance(spec, map: s.map) }
                let e = instance(home)
                // Hits and springs only move for a moment, so the most active of a few moments is shown.
                var time = 1.1, change = -1.0, image: CGImage!, after: Pixels!
                for t in [1.1, 0.16, 3.7] where change < 0.25 {
                    let shown = try home.image(e, t), pixels = Pixels(shown), d = pixels.difference(try home.untouched(t))
                    if d > change { change = d; time = t; image = shown; after = pixels }
                }
                if !needsRealPictures.contains(spec.id) { XCTAssertTrue(home.renderer.problems.isEmpty, "\(spec.id): \(home.renderer.problems)") }
                if change < 0.25 { weak.append("\(spec.id) \(String(format: "%.3f", change))") }
                items.append((String(format: "%@  %.1f", String(spec.id.split(separator: ".")[1]), change), image))
                results.append((spec.id, scene, after))
                if needsRealPictures.contains(spec.id) { continue }

                for p in spec.params where p.canKeyframe {
                    /// True when changing the control changes the picture, starting from the given settings.
                    func matters(_ s: Stage, _ from: EffectInstance, _ times: [Double]) throws -> Bool {
                        for t in times {
                            let base = Pixels(try s.image(from, t))
                            // The demo settings may differ from the normal ones, so those count as another value too.
                            for v in Self.alternatives(p) + [p.defaults] where v != (from.params[p.id]?.base ?? []) {
                                var changed = from
                                changed.params[p.id] = Property(v)
                                if Pixels(try s.image(changed, t)).difference(base) > 0.02 { return true }
                            }
                        }
                        return false
                    }
                    if try matters(home, e, [time, 0.2, 3.7] + (category == .shake ? [0.42, 0.58] : [])) { continue }
                    // Some controls only count together with another one, such as the points of a star while the shape is a circle.
                    var found = false
                    for s in [scene, .cutout, .moving] where !found {
                        let st = stage(s), plain = instance(st)
                        if s != scene, try matters(st, plain, [time, 0.2]) { found = true; break }
                        for q in spec.params where q.id != p.id && q.canKeyframe && !found {
                            let options: [[Double]]
                            switch q.kind {
                            case .toggle, .choice: options = Self.alternatives(q)
                            // Negative amounts often do something else entirely, such as pinching instead of swelling.
                            case .slider(let r, _) where r.lowerBound < 0: options = Array(Self.alternatives(q).prefix(2)) + [[r.lowerBound]]
                            case .slider, .integer, .angle, .point: options = Array(Self.alternatives(q).prefix(2))
                            default: options = []
                            }
                            for o in options where !found {
                                var other = plain
                                other.params[q.id] = Property(o)
                                found = try matters(st, other, [time, 0.2])
                            }
                        }
                    }
                    if !found { dead.append("\(spec.id).\(p.id)") }
                }
            }
            var same: [String] = []
            for i in results.indices { for j in results.indices where j > i && results[i].scene == results[j].scene {
                let d = results[i].picture.difference(results[j].picture)
                if d < 0.3 { same.append("\(results[i].id) = \(results[j].id) (\(String(format: "%.3f", d)))") }
            } }
            Out.sheet(items, columns: 5, name: "effects-\(category.rawValue).jpg")
            metric("\(category.rawValue)", "\(items.count) effects in \(String(format: "%.1f", Date().timeIntervalSince(start))) s")
            XCTAssertTrue(weak.isEmpty, "Effects without a visible result: \(weak.joined(separator: ", "))")
            XCTAssertTrue(dead.isEmpty, "Controls without effect: \(dead.joined(separator: ", "))")
            XCTAssertTrue(same.isEmpty, "Effects that look the same: \(same.joined(separator: ", "))")
        }
    }

    /// Other values worth trying for a control.
    static func alternatives(_ p: ParamSpec) -> [[Double]] {
        let d = p.defaults
        switch p.kind {
        case .slider(let r, _): let span = r.upperBound - r.lowerBound; return [[d[0] + min(span * 0.35, max(abs(d[0]), span * 0.02))], [(r.lowerBound + r.upperBound) / 2], [r.upperBound], [r.lowerBound]].filter { r.contains($0[0]) && $0 != d }
        case .integer(let r): return [[min(d[0] + 1, r.upperBound)], [((r.lowerBound + r.upperBound) / 2).rounded()], [r.lowerBound], [min(d[0] * 2 + 2, r.upperBound)]].filter { $0 != d }
        case .angle: return [[d[0] + 40], [d[0] + 150]]
        case .point: return [[d[0] > 0.5 ? d[0] - 0.45 : d[0] + 0.45, d[1]], [d[0], d[1] > 0.5 ? d[1] - 0.45 : d[1] + 0.45]]
        case .color: return [[1 - d[0], 1 - d[1], 1 - d[2], 1], [0.1, 0.9, 0.3, 1]]
        case .toggle: return [[1 - d[0]]]
        case .choice(let o): return o.indices.map { [Double($0)] }.filter { $0 != d }
        case .seed: return [[d[0] + 1], [d[0] + 7], [d[0] + 2], [d[0] + 3]]
        case .curve: return [[0, 0, 0.5, 0.8, 1, 1]]
        case .wheel: return [[0.3, 0, -0.2, 0], [0, 0, 0, 0.3]]
        case .layer, .lut: return []
        }
    }

    func testBlurAndDetail() throws { try check([.blur, .detail]) }
    func testGlow() throws { try check([.glow]) }
    func testDistort() throws { try check([.distort]) }
    func testColor() throws { try check([.color, .grade]) }
    func testShakeAndTime() throws { try check([.shake, .time]) }
    func testTransition() throws { try check([.transition]) }
    func testGlitch() throws { try check([.glitch]) }
    func testStylize() throws { try check([.stylize]) }
    func testGenerate() throws { try check([.generate]) }
    func testMatteAndUtility() throws { try check([.matte, .utility]) }
}

/// Subject cutout on photographs that come with the Mac. Only the outlines are saved, never the pictures.
final class SubjectTests: XCTestCase {
    func testMainSubjectIsFound() throws {
        let bench = Bench.shared, folder = URL(fileURLWithPath: "/Library/User Pictures")
        let all = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }.filter { ["heic", "tif", "jpg", "png"].contains($0.pathExtension.lowercased()) }.sorted { $0.path < $1.path } ?? []
        let animals = all.filter { $0.path.contains("Animals") }, chosen = Array((animals.isEmpty ? all : animals).prefix(6))
        metric("photographs for the subject test", "\(chosen.count) of \(all.count)")
        try XCTSkipIf(chosen.isEmpty, "This Mac has no sample photographs.")
        var items: [(String, CGImage)] = [], found = 0
        for url in chosen {
            guard let s = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(s, 0, nil) else { continue }
            let name = UUID().uuidString + "." + url.pathExtension
            // These files are links, so the contents are copied.
            try Data(contentsOf: url).write(to: bench.folder.appendingPathComponent(name))
            var a = Asset(name: "subject", kind: .image, fileName: name)
            a.width = image.width; a.height = image.height
            var c = Composition(name: "Subject", width: 320, height: 320, fps: 30, duration: 1)
            let size = Vec2(Double(a.width), Double(a.height)), k = 320 / max(size.x, size.y) * 100
            var l = Layer(name: "Picture", content: .image(a.id), duration: 1, transform: Transform(anchor: [size.x / 2, size.y / 2, 0], position: [160, 160, 0]))
            l.transform.scale = Property([k, k, 100])
            var cut = EffectCatalog.spec("matte.subject")!.makeInstance(), white = EffectCatalog.spec("generate.fill")!.makeInstance()
            cut.params["kind"] = Property(1)
            white.params["color"] = Property([1, 1, 1, 1]); white.params["blend"] = Property(4)
            l.effects = [cut, white]
            c.layers = [l]
            var p = Project(name: "Subject", composition: c)
            p.assets = [a]
            let r = Renderer(gpu: bench.gpu, project: p, mediaFolder: bench.folder), start = Date(), out = try r.image(c.id, at: 0, keepsAlpha: true), px = Pixels(out)
            var solid = 0, empty = 0
            for i in stride(from: 3, to: px.data.count, by: 4) { if px.data[i] > 230 { solid += 1 } else if px.data[i] < 25 { empty += 1 } }
            let share = Double(solid) / Double(px.width * px.height)
            metric("subject in \(url.deletingPathExtension().lastPathComponent)", String(format: "%.0f %% kept, %.0f %% removed, %.0f ms %@", share * 100, Double(empty) / Double(px.width * px.height) * 100, Date().timeIntervalSince(start) * 1000, r.problems.joined(separator: " ")))
            if share > 0.05, share < 0.98 { found += 1 }
            items.append((String(format: "%.0f %%", share * 100), out))
        }
        Out.sheet(items, columns: 6, name: "subject-outlines.jpg", cell: 200)
        try XCTSkipIf(found == 0, "The system's subject model gives no result on this machine.")
        XCTAssertGreaterThanOrEqual(found * 2, items.count)
    }
}