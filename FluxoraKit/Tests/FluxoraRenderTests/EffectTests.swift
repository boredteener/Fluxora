import XCTest
import simd
@testable import FluxoraCore
@testable import FluxoraRender

/// Renders every effect, checks that it does something of its own, and that each of its controls matters.
/// The contact sheets are looked at by eye as well; numbers alone cannot tell whether an effect looks right.
final class EffectTests: XCTestCase {
    private let meter = FakeMeter()

    private func check(_ categories: [EffectCategory]) throws {
        let bench = Bench.shared
        for category in categories {
            let start = Date()
            var items: [(String, CGImage)] = [], results: [(String, Pixels)] = [], weak: [String] = [], dead: [String] = []
            for spec in EffectCatalog.all where spec.category == category {
                guard case .control? = EffectCatalog.byID[spec.id]?.render else {
                    let usesGreen = spec.category == .matte && ["chroma", "spill"].contains(String(spec.id.split(separator: ".")[1]))
                    var (project, layer) = bench.effectProject(source: usesGreen ? bench.green : nil)
                    let map = project.mainComposition.layers[1].id, comp = project.mainCompositionID, plain = project, e = bench.instance(spec, map: map)
                    let renderer = Renderer(gpu: bench.gpu, project: project, mediaFolder: bench.folder)
                    renderer.audio = meter
                    project.updateLayer(layer, in: comp) { $0.effects = [e] }
                    // Hits and springs only move for a moment, so the most active of a few moments is shown.
                    var time = 1.1, change = -1.0, image: CGImage!, after: Pixels!
                    for t in [1.1, 0.16, 3.7] where change < 0.25 {
                        renderer.project = plain
                        let before = Pixels(try renderer.image(comp, at: t, keepsAlpha: true))
                        renderer.project = project
                        let shown = try renderer.image(comp, at: t, keepsAlpha: true), pixels = Pixels(shown), d = pixels.difference(before)
                        if d > change { change = d; time = t; image = shown; after = pixels }
                    }
                    XCTAssertTrue(renderer.problems.isEmpty, "\(spec.id): \(renderer.problems)")
                    if change < 0.25 { weak.append("\(spec.id) \(String(format: "%.3f", change))") }
                    items.append((String(format: "%@  %.1f", String(spec.id.split(separator: ".")[1]), change), image))
                    results.append((spec.id, after))

                    for p in spec.params where p.canKeyframe {
                        var best = 0.0
                        for v in Self.alternatives(p) {
                            var changed = e
                            changed.params[p.id] = Property(v)
                            project.updateLayer(layer, in: comp) { $0.effects = [changed] }
                            renderer.project = project
                            // A few moments are tried, because some controls only show at certain times.
                            for t in [time, 0.2, 3.7] {
                                let base: Pixels
                                if t == time { base = after } else {
                                    project.updateLayer(layer, in: comp) { $0.effects = [e] }
                                    renderer.project = project
                                    base = Pixels(try renderer.image(comp, at: t, keepsAlpha: true))
                                    project.updateLayer(layer, in: comp) { $0.effects = [changed] }
                                    renderer.project = project
                                }
                                best = max(best, Pixels(try renderer.image(comp, at: t, keepsAlpha: true)).difference(base))
                                if best > 0.02 { break }
                            }
                            if best > 0.02 { break }
                        }
                        if best <= 0.02 { dead.append("\(spec.id).\(p.id)") }
                    }
                    continue
                }
            }
            for i in results.indices { for j in results.indices where j > i { let d = results[i].1.difference(results[j].1); if d < 0.3 { print("METRIC same look: \(results[i].0) and \(results[j].0) differ by \(String(format: "%.3f", d))") } } }
            Out.sheet(items, columns: 5, name: "effects-\(category.rawValue).jpg")
            metric("\(category.rawValue)", "\(items.count) effects in \(String(format: "%.1f", Date().timeIntervalSince(start))) s")
            if !weak.isEmpty { metric("barely visible in \(category.rawValue)", weak.joined(separator: ", ")) }
            if !dead.isEmpty { metric("controls without effect in \(category.rawValue)", dead.joined(separator: ", ")) }
            XCTAssertTrue(weak.isEmpty, "Effects without a visible result: \(weak)")
        }
    }

    /// Other values worth trying for a control.
    static func alternatives(_ p: ParamSpec) -> [[Double]] {
        let d = p.defaults
        switch p.kind {
        case .slider(let r, _): let span = r.upperBound - r.lowerBound; return [[d[0] + min(span * 0.35, max(abs(d[0]), span * 0.02))], [r.upperBound], [r.lowerBound], [(r.lowerBound + r.upperBound) / 2]].filter { r.contains($0[0]) && $0 != d }
        case .integer(let r): return [[min(d[0] + 1, r.upperBound)], [r.lowerBound], [min(d[0] * 2 + 2, r.upperBound)]].filter { $0 != d }
        case .angle: return [[d[0] + 40], [d[0] + 150]]
        case .point: return [[d[0] > 0.5 ? d[0] - 0.3 : d[0] + 0.3, d[1]], [d[0], d[1] > 0.5 ? d[1] - 0.3 : d[1] + 0.3]]
        case .color: return [[1 - d[0], 1 - d[1], 1 - d[2], 1], [0.1, 0.9, 0.3, 1]]
        case .toggle: return [[1 - d[0]]]
        case .choice(let o): return o.indices.map { [Double($0)] }.filter { $0 != d }
        case .seed: return [[d[0] + 1], [d[0] + 7]]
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
