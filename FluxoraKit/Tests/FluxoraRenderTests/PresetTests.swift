import XCTest
import simd
@testable import FluxoraCore
@testable import FluxoraRender

/// The presets that come with the app: every setting exists, each one shows, each looks different, and movement ends at rest.
final class PresetTests: XCTestCase {
    private func picture(_ p: Project, _ t: Double) throws -> CGImage {
        let r = Renderer(gpu: Bench.shared.gpu, project: p, mediaFolder: Bench.shared.folder)
        r.audio = FakeMeter()
        let i = try r.image(p.mainCompositionID, at: t, keepsAlpha: false)
        XCTAssertTrue(r.problems.isEmpty, "\(r.problems)")
        return i
    }

    func testEffectPresets() throws {
        let (plain, layer) = Bench.shared.effectProject()
        let times = [0.12, 0.3, 1.1], before = try times.map { Pixels(try picture(plain, $0)) }, rest = Pixels(try picture(plain, 2.4))
        var items: [(String, CGImage)] = [], seen: [(String, Pixels)] = []
        for preset in StarterPresets.all where !preset.effects.isEmpty {
            for e in preset.effects {
                let spec = try XCTUnwrap(EffectCatalog.spec(e.typeID), "\(preset.name) uses \(e.typeID)")
                for (k, v) in e.params {
                    let p = try XCTUnwrap(spec.params.first { $0.id == k }, "\(preset.name): \(e.typeID) has no \(k)")
                    XCTAssertEqual(v.dimensions, p.defaults.count, "\(preset.name): \(e.typeID).\(k)")
                }
            }
            var p = plain
            p.updateLayer(layer, in: p.mainCompositionID) { preset.apply(to: &$0) }
            var best = -1.0, shown: CGImage!, pixels: Pixels!
            for (i, t) in times.enumerated() {
                let image = try picture(p, t), now = Pixels(image), d = now.difference(before[i])
                if d > best { best = d; shown = image; pixels = now }
            }
            XCTAssertGreaterThan(best, 0.5, "\(preset.name) does not show")
            if preset.kind == .transition { XCTAssertLessThan(Pixels(try picture(p, 2.4)).difference(rest), 0.15, "\(preset.name) does not come to rest") }
            for s in seen { XCTAssertGreaterThan(pixels.difference(s.1), 0.3, "\(preset.name) looks like \(s.0)") }
            seen.append((preset.name, pixels))
            items.append((preset.name, shown))
        }
        Out.sheet(items, columns: 6, name: "presets.jpg")
    }

    func testTextPresets() throws {
        var c = Composition(name: "Main", width: 540, height: 360, fps: 30, duration: 4)
        c.background = [0.08, 0.09, 0.11, 1]
        var t = TextContent(string: "Move every\nword", size: 76)
        t.fill.color = Property([1, 1, 1, 1])
        c.insert(Layer(name: "T", content: .text(t), duration: 4, transform: Transform(position: [270, 180, 0])))
        let plain = Project(name: "P", composition: c), id = plain.mainComposition.layers[0].id, still = Pixels(try picture(plain, 2.5))
        var items: [(String, CGImage)] = []
        for preset in StarterPresets.all where preset.kind == .text {
            var p = plain
            p.updateLayer(id, in: p.mainCompositionID) { preset.apply(to: &$0) }
            for at in [0.25, 0.5] { items.append(("\(preset.name) \(at)", try picture(p, preset.sourceDuration * at))) }
            XCTAssertGreaterThan(Pixels(items[items.count - 1].1).difference(still), 0.3, "\(preset.name) does not show")
            // Moving text that never settles is meant to keep going.
            if preset.animators[0].selector.kind == .range { XCTAssertLessThan(Pixels(try picture(p, preset.sourceDuration + 0.5)).difference(still), 0.1, "\(preset.name) does not end as plain text") }
        }
        Out.sheet(items, columns: 6, name: "text-presets.jpg")
    }

    func testVelocityPresets() {
        for preset in StarterPresets.all where preset.kind == .velocity {
            var l = Layer(name: "C", content: .video(UUID()), duration: 8)
            l.inPoint = 1
            preset.apply(to: &l)
            let map = RetimeMap(retime: l.retime, sourceDuration: 8)
            XCTAssertEqual(map.rawSourceTime(1), 1, accuracy: 1e-9, "\(preset.name) starts on another frame")
            var last = map.rate(1)
            for i in 1...700 { let r = map.rate(1 + Double(i) / 100); XCTAssertLessThan(abs(r - last), 1.2, "\(preset.name) jumps"); last = r }
        }
    }
}