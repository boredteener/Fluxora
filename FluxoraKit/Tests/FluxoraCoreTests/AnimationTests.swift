import XCTest
import simd
@testable import FluxoraCore

final class AnimationTests: XCTestCase {

    private func eased(_ points: [(Double, Double)], speed: Double = 0, influence: Double = 0.5) -> Property {
        Property([0], keyframes: points.map {
            Keyframe(time: $0.0, value: [$0.1], incoming: .bezier, outgoing: .bezier,
                     easeIn: [Ease(speed: speed, influence: influence)], easeOut: [Ease(speed: speed, influence: influence)])
        })
    }

    func testLinearIsExactlyLinear() {
        let p = Property([0], keyframes: [Keyframe(time: 1, value: [10]), Keyframe(time: 3, value: [30])])
        for i in 0...100 {
            let t = 1 + 2 * Double(i) / 100
            XCTAssertEqual(p.scalar(at: t), 10 * t, accuracy: 1e-9)
        }
        XCTAssertEqual(p.scalar(at: 0), 10)
        XCTAssertEqual(p.scalar(at: 9), 30)
    }

    func testHoldKeepsValueUntilNextKeyframe() {
        let p = Property([0], keyframes: [Keyframe(time: 0, value: [1], outgoing: .hold), Keyframe(time: 1, value: [2])])
        XCTAssertEqual(p.scalar(at: 0.999), 1)
        XCTAssertEqual(p.scalar(at: 1), 2)
    }

    /// Reference values from the standard cubic-bezier(0.333, 0, 0.667, 1) curve, solved independently.
    func testEasyEaseMatchesReferenceBezier() {
        let p = eased([(0, 0), (1, 1)], influence: 1.0 / 3)
        for i in 1..<20 {
            let x = Double(i) / 20
            var lo = 0.0, hi = 1.0
            for _ in 0..<80 {
                let u = (lo + hi) / 2, w = 1 - u
                let bx = 3 * w * w * u / 3 + 3 * w * u * u * 2 / 3 + u * u * u
                if bx < x { lo = u } else { hi = u }
            }
            let u = lo
            XCTAssertEqual(p.scalar(at: x), 3 * (1 - u) * u * u + u * u * u, accuracy: 1e-7)
        }
    }

    /// No pauses, snaps or jumps: value steps must shrink with the time step even at extreme handles.
    func testExtremeHandlesStaySmooth() {
        let curve = GraphCurve(x1: 0.99, y1: 0.0, x2: 0.01, y2: 1.0)
        var previous = 0.0
        for i in 1...2000 {
            let v = curve.value(at: Double(i) / 2000)
            XCTAssertGreaterThanOrEqual(v, previous - 1e-9)
            XCTAssertLessThan(v - previous, 0.05)
            previous = v
        }
        XCTAssertEqual(previous, 1, accuracy: 1e-9)
    }

    func testSpeedMatchesNumericDerivative() {
        let p = eased([(0, 0), (1, 100), (2, -40), (3, 60)], influence: 0.6)
        for i in 1..<300 {
            let t = 3 * Double(i) / 300
            if [1.0, 2.0].contains(where: { abs($0 - t) < 0.01 }) { continue }
            let h = 1e-5
            let numeric = (p.scalar(at: t + h) - p.scalar(at: t - h)) / (2 * h)
            XCTAssertEqual(p.speedVector(at: t)[0], numeric, accuracy: max(0.02, abs(numeric) * 1e-3))
        }
    }

    func testSpeedAtKeyframeIsTheTypedSpeed() {
        var p = eased([(0, 0), (1, 100), (2, 200)])
        let id = p.keyframes[1].id
        p.setEase(id, side: .outgoing, dimension: 0, Ease(speed: 340, influence: 0.4))
        XCTAssertEqual(p.speedVector(at: 1)[0], 340, accuracy: 1e-6)
        XCTAssertEqual(p.speedVector(at: 1, fromLeft: true)[0], 340, accuracy: 1e-6, "Continuous keyframes keep both sides equal")
    }

    func testIntegralMatchesNumericIntegration() {
        let p = eased([(0, 320), (0.7, 25), (1.3, -150), (2, 320)], influence: 0.8)
        let n = 200_000, end = 2.5
        var sum = 0.0
        for i in 0..<n { sum += p.scalar(at: end * (Double(i) + 0.5) / Double(n)) }
        XCTAssertEqual(p.integral(from: 0, to: end), sum * end / Double(n), accuracy: 1e-4)
        XCTAssertEqual(p.integral(from: 0.4, to: 1.1) + p.integral(from: 1.1, to: 2.2), p.integral(from: 0.4, to: 2.2), accuracy: 1e-10)
    }

    func testAddingKeyframeKeepsCurveShape() {
        let original = eased([(0, 0), (2, 100)], influence: 0.85)
        var edited = original
        edited.addKeyframe(at: 0.63)
        edited.addKeyframe(at: 1.4)
        XCTAssertEqual(edited.keyframes.count, 4)
        for i in 0...200 {
            let t = 2 * Double(i) / 200
            XCTAssertEqual(edited.scalar(at: t), original.scalar(at: t), accuracy: 1e-6)
        }
    }

    func testHandleDragMovesHandleToFinger() {
        var p = eased([(0, 0), (1, 100)])
        let id = p.keyframes[0].id
        p.moveHandle(id, side: .outgoing, dimension: 0, toTime: 0.7, value: 140)
        let h = p.handle(id, side: .outgoing, dimension: 0)!
        XCTAssertEqual(h.time, 0.7, accuracy: 1e-9)
        XCTAssertEqual(h.value, 140, accuracy: 1e-9)
        XCTAssertGreaterThan(p.valueRange(dimension: 0, from: 0, to: 1).upperBound, 100, "Handles above the end value overshoot")
    }

    func testDraggingLinearHandleStartsFromLinearShape() {
        var p = Property([0], keyframes: [Keyframe(time: 0, value: [0]), Keyframe(time: 1, value: [90]), Keyframe(time: 2, value: [100])])
        let id = p.keyframes[1].id
        p.setEase(id, side: .outgoing, dimension: 0, Ease(speed: 10, influence: 1.0 / 3))
        // The far keyframe stays linear, so the untouched ends keep their linear slope.
        XCTAssertEqual(p.speedVector(at: 0.0001)[0], 90, accuracy: 1)
    }

    func testCurvesApplyToAnyRangeAndDirection() {
        var p = Property([0, 0], keyframes: [Keyframe(time: 1, value: [500, 10]), Keyframe(time: 3, value: [100, 30])])
        let curve = GraphCurve(x1: 0.7, y1: 0, x2: 0.2, y2: 1)
        curve.apply(to: &p, ids: Set(p.keyframes.map(\.id)))
        for i in 0...50 {
            let x = Double(i) / 50, v = p.value(at: 1 + 2 * x), e = curve.value(at: x)
            XCTAssertEqual(v[0], 500 - 400 * e, accuracy: 1e-6)
            XCTAssertEqual(v[1], 10 + 20 * e, accuracy: 1e-6)
        }
        let copied = GraphCurve(property: p, ids: Set(p.keyframes.map(\.id)))!
        for i in 0...50 { XCTAssertEqual(copied.value(at: Double(i) / 50), curve.value(at: Double(i) / 50), accuracy: 1e-6) }
    }

    func testBounceTouchesTargetWithoutPassingIt() {
        let b = GraphCurve.bounce(count: 3, restitution: 0.5)
        var peak = 0.0
        for i in 0...1000 { let v = b.value(at: Double(i) / 1000); XCTAssertLessThanOrEqual(v, 1 + 1e-6); peak = max(peak, v) }
        XCTAssertEqual(peak, 1, accuracy: 1e-3)
        XCTAssertEqual(b.value(at: 1), 1, accuracy: 1e-9)
    }

    func testOvershootSettles() {
        let o = GraphCurve.overshoot(amount: 0.3, oscillations: 3, damping: 0.5)
        let peak = (0...1000).map { o.value(at: Double($0) / 1000) }.max()!
        XCTAssertEqual(peak, 1.3, accuracy: 0.01)
        XCTAssertEqual(o.value(at: 1), 1, accuracy: 1e-9)
        XCTAssertEqual(o.asProperty().speedVector(at: 1, fromLeft: true)[0], 0, accuracy: 1e-3)
    }

    func testMotionPathMovesAtEvenSpeed() {
        var p = Property([0, 0, 0], keyframes: [
            Keyframe(time: 0, value: [0, 0, 0], tangentOut: [0, 500, 0]), Keyframe(time: 1, value: [800, 0, 0], tangentIn: [-50, 300, 0])])
        p.usesMotionPath = true
        var steps: [Double] = []
        for i in 0..<100 {
            let a = p.value(at: Double(i) / 100), b = p.value(at: Double(i + 1) / 100)
            steps.append(((a[0] - b[0]) * (a[0] - b[0]) + (a[1] - b[1]) * (a[1] - b[1])).squareRoot())
        }
        XCTAssertLessThan(steps.max()! / steps.min()!, 1.03)
    }

    func testExtrapolation() {
        var p = Property([0], keyframes: [Keyframe(time: 1, value: [0]), Keyframe(time: 2, value: [10])])
        p.after = .cycle; XCTAssertEqual(p.scalar(at: 2.25), 2.5, accuracy: 1e-9)
        p.after = .pingPong; XCTAssertEqual(p.scalar(at: 2.25), 7.5, accuracy: 1e-9)
        p.after = .offset; XCTAssertEqual(p.scalar(at: 3.5), 25, accuracy: 1e-9)
        p.after = .continueSpeed; XCTAssertEqual(p.scalar(at: 4), 30, accuracy: 1e-9)
        p.before = .cycle; XCTAssertEqual(p.scalar(at: 0.25), 2.5, accuracy: 1e-9)
    }

    func testReverseMirrorsTheCurve() {
        let original = eased([(0, 0), (0.4, 80), (1, 100)], speed: 30, influence: 0.6)
        var p = original
        p.reverseKeyframes(Set(p.keyframes.map(\.id)))
        for i in 0...100 { XCTAssertEqual(p.scalar(at: Double(i) / 100), original.scalar(at: 1 - Double(i) / 100), accuracy: 1e-7) }
    }

    func testMovingKeyframeOntoAnotherReplacesIt() {
        var p = Property([0], keyframes: [Keyframe(time: 0, value: [1]), Keyframe(time: 1, value: [2]), Keyframe(time: 2, value: [3])])
        p.moveKeyframes([p.keyframes[0].id], by: 1)
        XCTAssertEqual(p.keyframes.map(\.value), [[1], [3]])
    }

    // MARK: Retiming

    func testForwardReverseForwardEasesThroughZero() {
        var r = Retime()
        r.apply(.forwardReverseForward, from: 0, to: 3)
        r.sourceOffset = 5
        let map = RetimeMap(retime: r, sourceDuration: 30)
        XCTAssertEqual(map.rawSourceTime(0), 5)
        var directions: [Int] = [], previousRate = map.rate(0)
        for i in 0...3000 {
            let t = 3 * Double(i) / 3000, rate = map.rate(t)
            XCTAssertLessThan(abs(rate - previousRate), 0.05, "Velocity may not jump")
            previousRate = rate
            let d = rate > 1e-3 ? 1 : (rate < -1e-3 ? -1 : 0)
            if d != 0, directions.last != d { directions.append(d) }
            if i > 0 {
                let step = map.rawSourceTime(t) - map.rawSourceTime(t - 0.001)
                XCTAssertEqual(step / 0.001, map.rate(t - 0.0005), accuracy: 0.02, "Source time must follow the graph")
            }
        }
        XCTAssertEqual(directions, [1, -1, 1])
    }

    func testVelocityConvertsToTimeRemap() {
        var r = Retime()
        r.apply(.montage, from: 0, to: 2)
        let before = RetimeMap(retime: r, sourceDuration: 60)
        r.setMode(.timeRemap, layerDuration: 2, sourceDuration: 60)
        let after = RetimeMap(retime: r, sourceDuration: 60)
        for i in 0...40 { let t = Double(i) / 20; XCTAssertEqual(before.rawSourceTime(t), after.rawSourceTime(t), accuracy: 0.05) }
    }

    func testFreezeHoldsOneSourceMoment() {
        var r = Retime(); r.mode = .speed
        r.speed = Property([100], keyframes: [Keyframe(time: 1, value: [0], outgoing: .hold), Keyframe(time: 2, value: [100])])
        let map = RetimeMap(retime: r, sourceDuration: 10)
        XCTAssertEqual(map.rawSourceTime(1.2), map.rawSourceTime(1.9), accuracy: 1e-12)
    }

    // MARK: Speed changes on a layer

    private func clip(_ inPoint: Double, _ outPoint: Double, start: Double = 0) -> Layer {
        var l = Layer(name: "Clip", content: .video(UUID()), startTime: start, duration: 10)
        l.inPoint = inPoint; l.outPoint = outPoint
        return l
    }
    private func source(_ l: Layer, _ t: Double) -> Double { RetimeMap(retime: l.retime, sourceDuration: 10).sourceTime(l.localTime(t)) }

    func testConstantSpeedKeepsTheSamePartOfTheClip() {
        // A clip trimmed to seconds 2 to 6 of its source, placed at 3.
        var l = clip(3, 7, start: 1)
        l.setConstantSpeed(200, sourceDuration: 10, sourceFrame: 1.0 / 30)
        XCTAssertEqual(l.duration, 2, accuracy: 1e-9)
        XCTAssertEqual(l.inPoint, 3)
        XCTAssertEqual(source(l, 3), 2, accuracy: 1e-9); XCTAssertEqual(source(l, 5), 6, accuracy: 1e-9)
        l.setConstantSpeed(-100, sourceDuration: 10, sourceFrame: 1.0 / 30)
        XCTAssertEqual(l.duration, 4, accuracy: 1e-9)
        XCTAssertEqual(source(l, 3), 6 - 1.0 / 30, accuracy: 1e-9, "Reverse starts on the last frame")
        XCTAssertEqual(source(l, 5), 4 - 1.0 / 30, accuracy: 1e-9)
        l.setConstantSpeed(100, sourceDuration: 10)
        XCTAssertEqual(source(l, 3), 2, accuracy: 0.05)
    }

    func testVelocityShapesStayInsideTheClip() {
        for shape in Retime.VelocityShape.allCases {
            var l = clip(0, 3)
            l.applyVelocity(shape, sourceDuration: 10)
            let map = RetimeMap(retime: l.retime, sourceDuration: 10)
            for i in 0...300 {
                let s = map.rawSourceTime(Double(i) / 100)
                XCTAssertTrue(s > -1e-6 && s < 10 + 1e-6, "\(shape) leaves the clip at \(s)")
            }
        }
    }

    // MARK: Curved motion paths in the graph editor

    private func curved() -> Property {
        var a = Keyframe(time: 0, value: [0, 0, 0], incoming: .bezier, outgoing: .bezier), b = Keyframe(time: 1, value: [400, 0, 0], incoming: .bezier, outgoing: .bezier)
        a.easeIn = [.easy]; a.easeOut = [.easy]; b.easeIn = [.easy]; b.easeOut = [.easy]
        a.tangentOut = [100, -200, 0]; b.tangentIn = [-100, -200, 0]
        var p = Property([0, 0, 0], keyframes: [a, b])
        p.usesMotionPath = true
        return p
    }
    private func distance(_ a: [Double], _ b: [Double]) -> Double { zip(a, b).map { ($0 - $1) * ($0 - $1) }.reduce(0, +).squareRoot() }

    func testCurveSurvivesCopyingOnACurvedPath() throws {
        var p = curved()
        let ids = Set(p.keyframes.map(\.id)), fast = GraphCurve(x1: 0.1, y1: 0.8, x2: 0.4, y2: 1)
        fast.apply(to: &p, ids: ids)
        let copy = try XCTUnwrap(GraphCurve(property: p, ids: Set(p.keyframes.map(\.id))))
        for i in 0...20 { let x = Double(i) / 20; XCTAssertEqual(copy.value(at: x), fast.value(at: x), accuracy: 0.01) }
    }

    func testOvershootOnACurvedPathPassesTheEndAndComesBack() {
        var p = curved()
        let ids = Set(p.keyframes.map(\.id))
        GraphCurve(points: [.init(x: 0, y: 0, slopeOut: 3), .init(x: 0.6, y: 1.2), .init(x: 1, y: 1)]).apply(to: &p, ids: ids)
        XCTAssertLessThan(distance(p.value(at: 1), [400, 0, 0]), 1e-6)
        XCTAssertGreaterThan(distance(p.value(at: 0.6), [400, 0, 0]), 20, "It should swing past the end")
        var last = p.value(at: 0), longest = 0.0
        for i in 1...400 { let now = p.value(at: Double(i) / 400); longest = max(longest, distance(now, last)); last = now }
        XCTAssertLessThan(longest, 12, "Movement may not jump")
    }

    // MARK: Composition settings

    func testResizingScalesEverythingTogether() {
        var c = Composition(name: "C", width: 1080, height: 1920, fps: 30, duration: 5)
        var l = Layer(name: "A", content: .null, duration: 5, transform: Transform(position: [540, 480, 0]))
        l.transform.position = Property([540, 480, 0], keyframes: [Keyframe(time: 0, value: [540, 480, 0]), Keyframe(time: 1, value: [1080, 960, 0], easeIn: [Ease(speed: 540), Ease(speed: 480), Ease()])])
        c.insert(l)
        c.resize(width: 2160, height: 3840, mode: .scale)
        XCTAssertEqual(c.layers[0].transform.position.keyframes[0].value, [1080, 960, 0])
        XCTAssertEqual(c.layers[0].transform.position.keyframes[1].value, [2160, 1920, 0])
        XCTAssertEqual(c.layers[0].transform.position.keyframes[1].easeIn[0].speed, 1080)
        XCTAssertEqual(c.layers[0].transform.scale.base, [200, 200, 200])
        c.resize(width: 3840, height: 2160, mode: .center)
        XCTAssertEqual(c.layers[0].transform.position.keyframes[0].value, [1920, 120, 0])
        c.setFrameRate(24)
        for l in c.layers { XCTAssertEqual(l.outPoint * 24, (l.outPoint * 24).rounded(), accuracy: 1e-9) }
    }
}
