import XCTest
import simd
@testable import FluxoraCore
@testable import FluxoraRender

/// Moves a picture in a known way and checks that the trackers find exactly that movement.
final class TrackingTests: XCTestCase {
    private let bench = Bench.shared

    /// The photo inside its own composition, moved by `move` at every frame.
    private func moving(_ frames: Int, fps: Double = 30, _ move: (Double) -> (Vec2, rotation: Double, scale: Double)) -> (Project, comp: UUID, layer: UUID) {
        let length = Double(frames) / fps
        var inner = Composition(name: "Shot", width: 640, height: 360, fps: fps, duration: length)
        var l = Layer(name: "Photo", content: .image(bench.photo.id), duration: length, transform: Transform(anchor: [640, 360, 0], position: [320, 180, 0]))
        let samples = (0..<frames).map { i in (Double(i) / fps, move(Double(i) / fps)) }
        l.transform.position = Property([320, 180, 0], keyframes: samples.map { Keyframe(time: $0.0, value: [320 + $0.1.0.x, 180 + $0.1.0.y, 0]) })
        l.transform.rotation = Property([0], keyframes: samples.map { Keyframe(time: $0.0, value: [$0.1.rotation]) })
        l.transform.scale = Property([100, 100, 100], keyframes: samples.map { Keyframe(time: $0.0, value: [$0.1.scale * 100, $0.1.scale * 100, 100]) })
        inner.layers = [l]
        var outer = Composition(name: "Main", width: 640, height: 360, fps: fps, duration: length)
        let shot = Layer(name: "Shot", content: .composition(inner.id), duration: length, transform: Transform(anchor: [320, 180, 0], position: [320, 180, 0]))
        outer.layers = [shot]
        var p = Project(name: "Track", composition: outer)
        p.compositions.append(inner); p.assets = [bench.photo]
        return (p, outer.id, shot.id)
    }

    /// Where a point of the first frame is later.
    private func place(_ p: Vec2, _ m: (Vec2, rotation: Double, scale: Double)) -> Vec2 {
        let a = m.rotation * .pi / 180, d = (p - Vec2(320, 180)) * m.scale
        return Vec2(320, 180) + m.0 + Vec2(d.x * cos(a) - d.y * sin(a), d.x * sin(a) + d.y * cos(a))
    }

    func testPointTracker() throws {
        let path = { (t: Double) in (Vec2(90 * sin(t * 2), 50 * (1 - cos(t * 4))), rotation: t * 6, scale: 1 + t * 0.12) }
        let (p, comp, layer) = moving(45, path), tracker = try MotionTracker(gpu: bench.gpu, project: p, mediaFolder: bench.folder, comp: comp, layer: layer)
        // Both eyes of the figure and its mouth.
        for (start, size) in [(Vec2(129, 183), 18.0), (Vec2(75, 183), 18), (Vec2(102, 234), 32)] {
            let r = try tracker.trackPoint(start, pattern: size, search: 30, from: 0, to: 44.0 / 30) { _, _ in true }
            let errors = r.map { simd_distance($0.position, place(start, path($0.time))) }
            metric("point tracker \(Int(start.x))", String(format: "%d of 45 frames, mean error %.2f px, worst %.2f px, %@", r.count, errors.reduce(0, +) / Double(errors.count), errors.max()!, "\(tracker.ending)"))
            XCTAssertEqual(r.count, 45)
            XCTAssertLessThan(errors.max()!, 1)
        }
        // Backwards works the same way.
        let back = try tracker.trackPoint(place(Vec2(129, 183), path(0.5)), pattern: 18, search: 30, from: 0.5, to: 0) { _, _ in true }
        XCTAssertEqual(back.count, 16, "\(tracker.ending)"); XCTAssertEqual(back.last!.time, 0, accuracy: 1e-9); XCTAssertLessThan(simd_distance(back.last!.position, Vec2(129, 183)), 1)
        // A spot that is carried out of the picture ends the track there, and says so.
        let (q, other, shot) = moving(30) { t in (Vec2(-200 * t, 0), rotation: 0, scale: 1) }, leaving = try MotionTracker(gpu: bench.gpu, project: q, mediaFolder: bench.folder, comp: other, layer: shot)
        let gone = try leaving.trackPoint(Vec2(102, 234), pattern: 32, search: 30, from: 0, to: 29.0 / 30) { _, _ in true }
        XCTAssertEqual(leaving.ending, .leftPicture); XCTAssertEqual(Double(gone.count), 102.0 / 200 * 30, accuracy: 2)
        // A spot without detail is refused with an explanation instead of drifting away.
        XCTAssertThrowsError(try tracker.trackPoint(Vec2(400, 40), pattern: 18, search: 30, from: 0, to: 0.5) { _, _ in true }) { XCTAssertTrue($0 is TrackingError) }
    }

    func testRegionTracker() throws {
        let path = { (t: Double) in (Vec2(70 * t, -40 * t), rotation: 14 * t, scale: 1 + 0.2 * t) }
        let (p, comp, layer) = moving(36, path), tracker = try MotionTracker(gpu: bench.gpu, project: p, mediaFolder: bench.folder, comp: comp, layer: layer), quad = [Vec2(180, 80), Vec2(420, 80), Vec2(420, 300), Vec2(180, 300)]
        for perspective in [false, true] {
            let r = try tracker.trackRegion(quad, perspective: perspective, from: 0, to: 35.0 / 30) { _, _ in true }
            let worst = quad.map { q in simd_distance(r.last!.apply(q), place(q, path(r.last!.time))) }.max()!
            metric("region tracker \(perspective ? "perspective" : "flat")", String(format: "%d of 36 frames, worst corner %.2f px at the end", r.count, worst))
            XCTAssertEqual(r.count, 36)
            XCTAssertLessThan(worst, perspective ? 4 : 2.5)
        }
    }

    func testStabilizerRemovesShake() throws {
        // A slow pan with hand shake on top.
        let shake = { (t: Double) in (Vec2(60 * t + 9 * sin(t * 31) + 5 * sin(t * 47 + 1), 8 * sin(t * 37 + 2) + 4 * cos(t * 53)), rotation: 0.9 * sin(t * 29), scale: 1.0) }
        var (p, comp, layer) = moving(60, shake)
        let tracker = try MotionTracker(gpu: bench.gpu, project: p, mediaFolder: bench.folder, comp: comp, layer: layer), start = Date()
        let motion = try tracker.cameraMotion(from: 0, to: 59.0 / 30) { _ in true }
        metric("camera solve", String(format: "%.1f ms per frame", Date().timeIntervalSince(start) * 1000 / 60))
        var total = Similarity.identity, worst = 0.0
        for m in motion { total = m.move.after(total); worst = max(worst, simd_distance(total.apply(Vec2(320, 180)), place(place(Vec2(320, 180), (-shake(0).0, 0, 1)), shake(m.time)) - Vec2(0, 0))) }
        metric("camera path", String(format: "worst error %.2f px", worst))

        var options = StabilizeOptions()
        options.smoothness = 0.5
        let frames = Stabilizer.solve(motion, size: Vec2(640, 360), fps: 30, options), l = p.composition(comp)!.layer(layer)!, e = try XCTUnwrap(Stabilizer.effect(frames, layer: l, size: Vec2(640, 360), options))
        func jitter(_ p: Project) throws -> Double {
            // The nested wrapper makes the finished layer trackable again.
            var q = p, outer = Composition(name: "Check", width: 640, height: 360, fps: 30, duration: 2)
            let top = Layer(name: "Result", content: .composition(comp), duration: 2, transform: Transform(anchor: [320, 180, 0], position: [320, 180, 0]))
            outer.layers = [top]; q.compositions.append(outer)
            let m = try MotionTracker(gpu: bench.gpu, project: q, mediaFolder: bench.folder, comp: outer.id, layer: top.id).cameraMotion(from: 0, to: 59.0 / 30) { _ in true }
            // Shake is how much the movement changes from frame to frame.
            let steps = m.dropFirst().map { $0.move.apply(Vec2(320, 180)) }
            return zip(steps, steps.dropFirst()).map { simd_distance($0, $1) }.reduce(0, +) / Double(steps.count - 1)
        }
        let before = try jitter(p)
        p.updateLayer(layer, in: comp) { $0.effects = [e] }
        let after = try jitter(p)
        metric("shake before and after", String(format: "%.2f px and %.2f px per frame, zoom %.1f%%", before, after, frames[0].scale * 100))
        XCTAssertLessThan(after, before * 0.2)
        // No empty edges may show.
        let r = Renderer(gpu: bench.gpu, project: p, mediaFolder: bench.folder)
        for t in [0.0, 0.7, 1.4, 1.9] { let i = Pixels(try r.image(comp, at: t, keepsAlpha: true)); for (x, y) in [(1, 1), (638, 1), (1, 358), (638, 358)] { XCTAssertGreaterThan(i[x, y].w, 250, "\(t) \(x),\(y)") } }
    }
}
