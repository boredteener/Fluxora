import Foundation
import simd
import FluxoraCore

/// Smooth, repeatable noise between -1 and 1. Quintic fade gives continuous speed and acceleration.
func smoothNoise(_ x: Double, _ seed: Double) -> Double {
    func h(_ n: Double) -> Double { let v = sin(n * 127.1 + seed * 311.7 + 74.7) * 43758.5453123; return (v - v.rounded(.down)) * 2 - 1 }
    let i = x.rounded(.down), f = x - i, u = f * f * f * (f * (f * 6 - 15) + 10)
    return (h(i) + (h(i + 1) - h(i)) * u) * 1.15
}

func layeredNoise(_ x: Double, _ seed: Double, roughness: Double) -> Double {
    var sum = 0.0, a = 1.0, n = 0.0, f = 1.0
    for o in 0..<4 { sum += smoothNoise(x * f, seed + Double(o) * 19.19) * a; n += a; a *= roughness; f *= 2.13 }
    return sum / n.squareRoot()
}

func steppedRandom(_ n: Double, _ seed: Double) -> Double { let v = sin(n.rounded(.down) * 91.17 + seed * 57.31 + 3.3) * 24634.6345; return (v - v.rounded(.down)) * 2 - 1 }

extension FXContext {
    /// Average of the picture at several moments while the shutter is open.
    func motion(_ plan: MotionPlan) throws -> Surface {
        let frame = 1 / fps, open = max(plan.shutter, 0) * frame
        func forward(_ t: Double) -> (simd_double3x3, Double) {
            let s = plan.sample(t), pivot = plan.pivot * layerSize
            var m = tiltMatrix(x: s.tilt.x, y: s.tilt.y, z: s.rotation, perspective: 60, scale: 1, pivot: pivot)
            let k = simd_double3x3(columns: ([s.scale.x, 0, 0], [0, s.scale.y, 0], [pivot.x * (1 - s.scale.x), pivot.y * (1 - s.scale.y), 1]))
            m = simd_double3x3(columns: ([1, 0, 0], [0, 1, 0], [s.offset.x * layerSize.x, s.offset.y * layerSize.y, 1])) * m * k
            return (m, s.opacity)
        }
        // Sample count follows how far the corners travel, so slow movement stays cheap and fast movement stays smooth.
        let corners = [Vec2(0, 0), Vec2(layerSize.x, 0), layerSize, Vec2(0, layerSize.y)]
        func place(_ m: simd_double3x3, _ p: Vec2) -> Vec2 { let q = m * SIMD3(p.x, p.y, 1); return Vec2(q.x, q.y) / max(q.z, 1e-6) }
        var count = 1
        if open > 0 {
            var travel = 0.0, last = forward(time - open / 2).0
            for i in 1...4 {
                let m = forward(time - open / 2 + open * Double(i) / 4).0
                travel += corners.map { simd_distance(place(last, $0), place(m, $0)) }.max() ?? 0
                last = m
            }
            count = travel * image.scale < 0.6 ? 1 : min(isFinal ? 28 : 14, max(4, Int(travel * image.scale / (isFinal ? 3 : 7))))
        }
        var p: [Float] = [Float(count), Float(plan.edges.rawValue)]
        var isIdentity = true
        for i in 0..<count {
            let t = count == 1 ? time : time + open * ((Double(i) + 0.5) / Double(count) - 0.5)
            let (m, opacity) = forward(t), inv = m.inverse
            let d = m - matrix_identity_double3x3
            if max(simd_length(d.columns.0) * layerSize.x, simd_length(d.columns.1) * layerSize.y, simd_length(d.columns.2)) > 1e-4 || opacity != 1 { isIdentity = false }
            p += [inv.columns.0, inv.columns.1, inv.columns.2].flatMap { [Float($0.x), Float($0.y), Float($0.z)] } + [Float(opacity)]
        }
        // At rest the original pixels pass through untouched.
        return isIdentity ? src : try run("fxMotionSamples", params: p)
    }

    /// Fades movement in after the layer starts and out before it ends, reaching exactly zero.
    func envelope(_ t: Double, _ v: FXValues) -> Double {
        let since = sinceIn + (t - time), left = untilOut - (t - time)
        func ramp(_ x: Double, _ d: Double) -> Double { guard d > 0 else { return 1 }; let u = min(max(x / d, 0), 1); return u * u * u * (u * (u * 6 - 15) + 10) }
        return ramp(since, v.d("fadeIn")) * ramp(left, v.d("fadeOut"))
    }
}

private let shakeTail: [ParamSpec] = [
    .s("fadeIn", "Ease In", 0, 0...10, "s"), .s("fadeOut", "Ease Out", 0, 0...10, "s", help: "Settles to a complete stop before the layer ends."),
    .pct("blur", "Motion Blur", 50, 0...300), .choice("edges", "Edges", ["Transparent", "Mirror", "Repeat Pixels", "Wrap"], 1),
]

/// For movement that comes to rest by itself.
private let restTail = Array(shakeTail.suffix(2))
/// For movement in steps, which has nothing to blur.
private let stepTail = shakeTail.filter { $0.id != "blur" }

private func plan(_ c: FXContext, pivot: SIMD2<Double> = [0.5, 0.5], _ f: @escaping (Double, FXValues) -> WarpSample) -> MotionPlan {
    MotionPlan(sample: { t in f(t, c.valuesAt(t)) }, shutter: c.values.spec.params.contains { $0.id == "blur" } ? c.values.d("blur") / 100 : 0, edges: EdgeFill(rawValue: c.values.int("edges")) ?? .mirror, pivot: pivot)
}

extension EffectCatalog {
    static let shake: [EffectProgram] = [
        fx("camera", "Camera Shake", .shake, "Smooth random movement with separate control of every axis.", ["s_shake", "wiggle", "earthquake"], [
            .px("x", "Horizontal", 45, 0...1000), .px("y", "Vertical", 45, 0...1000), .s("rotation", "Rotation", 2, 0...180, "°"), .pct("zoom", "Zoom", 3), .s("tilt", "3D Tilt", 0, 0...60, "°"),
            .s("frequency", "Frequency", 6, 0.05...40, "/s"), .pct("rough", "Roughness", 25), .s("phase", "Phase", 0, -100...100), .seed()] + shakeTail,
           .motion { c in plan(c) { t, v in
               let k = c.envelope(t, v), x = t * v.d("frequency") + v.d("phase"), s = v.d("seed") * 7.3, r = v.d("rough") / 100
               return WarpSample(offset: SIMD2(layeredNoise(x, s, roughness: r) * v.d("x"), layeredNoise(x, s + 1, roughness: r) * v.d("y")) * k / c.layerSize,
                                 scale: SIMD2(repeating: 1 + layeredNoise(x * 0.8, s + 2, roughness: r) * v.d("zoom") / 100 * k), rotation: layeredNoise(x * 0.9, s + 3, roughness: r) * v.d("rotation") * k,
                                 tilt: SIMD2(layeredNoise(x * 0.7, s + 4, roughness: r), layeredNoise(x * 0.7, s + 5, roughness: r)) * v.d("tilt") * k)
           } }),

        fx("impact", "Impact Shake", .shake, "A hard hit that rings out and comes fully to rest.", ["hit", "explosion", "stomp", "bass drop"], [
            .s("start", "Hit Time", 0, 0...60, "s"), .s("length", "Duration", 0.7, 0.05...10, "s"), .px("strength", "Strength", 110, 0...1500), .angle("angle", "Direction", 80), .s("rotation", "Rotation", 3, 0...90, "°"),
            .pct("zoom", "Zoom Punch", 10), .s("frequency", "Frequency", 13, 1...60, "/s"), .s("decay", "Decay", 2.5, 0.5...8), .pct("random", "Randomness", 35), .s("every", "Repeat Every", 0, 0...20, "s"), .seed()] + shakeTail,
           .motion { c in plan(c) { t, v in
               var x = c.sinceIn + (t - c.time) - v.d("start"); let every = v.d("every"), d = v.d("length")
               let cycle = every > 0 && x > 0 ? (x / every).rounded(.down) : 0; x -= cycle * every
               guard x > 0, x < d else { return WarpSample() }
               // The decay curve ends at exactly zero with zero slope.
               let u = 1 - x / d, k = pow(u, v.d("decay")) * u * c.envelope(t, v), s = v.d("seed") * 3.7 + cycle * 5.1, ring = sin(x * v.d("frequency") * 2 * .pi), r = v.d("random") / 100
               let a = v.d("angle") * .pi / 180, main = SIMD2(cos(a), sin(a)) * ring, side = SIMD2(smoothNoise(x * v.d("frequency") * 1.7, s), smoothNoise(x * v.d("frequency") * 1.7, s + 1))
               return WarpSample(offset: (main * (1 - r) + side * r * 1.4) * v.d("strength") * k / c.layerSize, scale: SIMD2(repeating: 1 + v.d("zoom") / 100 * k * (0.6 + 0.4 * cos(x * v.d("frequency") * 2 * .pi))),
                                 rotation: (ring * 0.6 + smoothNoise(x * v.d("frequency"), s + 2) * 0.7) * v.d("rotation") * k)
           } }),

        fx("directional", "Directional Shake", .shake, "Back and forth along one line.", ["side", "vertical shake"], [
            .angle("angle", "Direction", 90), .px("amount", "Amplitude", 50, 0...1000), .s("frequency", "Frequency", 8, 0.1...40, "/s"), .choice("wave", "Wave", ["Sine", "Smooth Random", "Triangle", "Square"]), .pct("random", "Amplitude Variation", 30), .seed()] + shakeTail,
           .motion { c in plan(c) { t, v in
               let x = t * v.d("frequency"), s = v.d("seed") * 2.9, f = x - x.rounded(.down); let w: Double
               switch v.int("wave") { case 0: w = sin(x * 2 * .pi); case 1: w = smoothNoise(x * 2, s); case 2: w = 1 - 4 * abs(f - 0.5); default: w = f < 0.5 ? 1 : -1 }
               let k = v.d("amount") * c.envelope(t, v) * (1 - v.d("random") / 100 * (0.5 + 0.5 * smoothNoise(x * 0.7, s + 9))), a = v.d("angle") * .pi / 180
               return WarpSample(offset: SIMD2(cos(a), sin(a)) * w * k / c.layerSize)
           } }),

        fx("rotational", "Rotational Shake", .shake, "Rocks the picture around a pivot.", ["twist", "rock"], [
            .s("amount", "Angle", 6, 0...180, "°"), .s("frequency", "Frequency", 5, 0.05...40, "/s"), .pct("random", "Randomness", 50), .point("pivot", "Pivot"), .pct("zoom", "Cover Corners", 8), .seed()] + shakeTail,
           .motion { c in plan(c, pivot: SIMD2<Double>(c.values.point("pivot"))) { t, v in
               let x = t * v.d("frequency"), r = v.d("random") / 100, k = c.envelope(t, v)
               return WarpSample(scale: SIMD2(repeating: 1 + v.d("zoom") / 100 * k), rotation: (sin(x * 2 * .pi) * (1 - r) + smoothNoise(x * 1.6, v.d("seed") * 4.1) * r * 1.3) * v.d("amount") * k)
           } }),

        fx("handheld", "Handheld", .shake, "Breathing and small corrections of a camera operator, with optional footsteps.", ["documentary", "walk", "realistic"], [
            .pct("amount", "Amount", 60, 0...400), .pct("weight", "Camera Weight", 50), .pct("walk", "Footsteps", 0), .s("pace", "Steps per Second", 1.9, 0.5...4), .pct("breath", "Breathing", 50), .pct("cover", "Overscan", 4, 0...40), .seed()] + shakeTail,
           .motion { c in plan(c) { t, v in
               let a = v.d("amount") / 100 * c.envelope(t, v), s = v.d("seed") * 6.1, f = 1.5 - v.d("weight") / 100, w = v.d("walk") / 100, step = t * v.d("pace") * .pi
               let slow = SIMD2(smoothNoise(t * 0.55 * f, s), smoothNoise(t * 0.5 * f, s + 1)) * 0.016, fine = SIMD2(smoothNoise(t * 3.4 * f, s + 2), smoothNoise(t * 3.1 * f, s + 3)) * 0.0028 * f
               let walk = SIMD2(sin(step) * 0.008, -abs(sin(step)) * 0.016 + 0.008) * w, breath = SIMD2(0, sin(t * 1.55) * 0.0045) * v.d("breath") / 100
               return WarpSample(offset: (slow + fine + walk + breath) * a, scale: SIMD2(repeating: 1 + v.d("cover") / 100), rotation: (smoothNoise(t * 0.6 * f, s + 4) * 0.9 + sin(step) * w * 0.5) * a)
           } }),

        fx("vibrate", "Vibration", .shake, "A new random position every frame, for engines, speakers and buzzing.", ["buzz", "jitter", "rumble"], [
            .px("x", "Horizontal", 8, 0...300), .px("y", "Vertical", 8, 0...300), .s("rotation", "Rotation", 0.4, 0...45, "°"), .int("hold", "Hold Frames", 1, 1...30), .seed()] + shakeTail,
           .motion { c in plan(c) { t, v in
               let n = (t * c.fps / v.d("hold") + 1e-4).rounded(.down), s = v.d("seed"), k = c.envelope(t, v)
               return WarpSample(offset: SIMD2(steppedRandom(n, s) * v.d("x"), steppedRandom(n, s + 1) * v.d("y")) * k / c.layerSize, rotation: steppedRandom(n, s + 2) * v.d("rotation") * k)
           } }),

        fx("pulse", "Beat Pulse", .shake, "Zoom punches at a steady tempo.", ["bpm", "bounce", "heartbeat", "zoom"], [
            .s("bpm", "Tempo", 120, 20...300, "BPM"), .pct("amount", "Zoom", 12, -90...300), .s("attack", "Attack", 0.03, 0.005...0.5, "s"), .s("release", "Release", 0.28, 0.02...2, "s"), .s("offset", "Offset", 0, -2...2, "s"), .choice("pattern", "Pattern", ["Every Beat", "Every Second Beat", "Heartbeat"]), .s("rotation", "Rotation", 0, -45...45, "°"), .point("pivot", "Pivot")] + shakeTail,
           .motion { c in plan(c, pivot: SIMD2<Double>(c.values.point("pivot"))) { t, v in
               let beat = 60 / v.d("bpm") * (v.int("pattern") == 1 ? 2 : 1), x = t - v.d("offset"), local = x - (x / beat).rounded(.down) * beat
               func hit(_ y: Double) -> Double {
                   guard y >= 0 else { return 0 }
                   let a = v.d("attack"), r = v.d("release")
                   if y < a { let u = y / a; return u * u * (3 - 2 * u) }
                   let u = max(0, 1 - (y - a) / r); return u * u * u
               }
               var h = hit(local); if v.int("pattern") == 2 { h = max(h, hit(local - beat * 0.28) * 0.65) }
               h *= c.envelope(t, v)
               return WarpSample(scale: SIMD2(repeating: max(0.02, 1 + v.d("amount") / 100 * h)), rotation: v.d("rotation") * h)
           } }),

        fx("quake", "Earthquake", .shake, "Low rumble with sudden jolts.", ["disaster", "rumble"], [
            .pct("rumble", "Rumble", 60, 0...300), .pct("jolts", "Jolts", 70, 0...300), .s("rate", "Jolts per Second", 1.4, 0.1...8), .seed()] + shakeTail,
           .motion { c in plan(c) { t, v in
               let s = v.d("seed") * 8.3, r = v.d("rate"), n = (t * r).rounded(.down), u = t * r - n, at = 0.5 * (steppedRandom(n, s) + 1) * 0.5, y = u - at
               let jolt = y > 0 ? exp(-y * 7) * sin(y * 40) * (1 - u) * (0.5 + 0.5 * abs(steppedRandom(n, s + 1))) : 0, a = steppedRandom(n, s + 2) * .pi, k = c.envelope(t, v)
               let rumble = SIMD2(layeredNoise(t * 9, s + 3, roughness: 0.6), layeredNoise(t * 10, s + 4, roughness: 0.6)) * 0.012 * v.d("rumble") / 100
               return WarpSample(offset: (rumble + SIMD2(cos(a), sin(a)) * jolt * 0.09 * v.d("jolts") / 100) * k, rotation: (layeredNoise(t * 7, s + 5, roughness: 0.5) * 0.7 * v.d("rumble") / 100 + jolt * 5 * v.d("jolts") / 100) * k)
           } }),

        fx("swing", "Swing", .shake, "Hangs the layer from a point and lets it swing to rest.", ["pendulum", "sign", "hang"], [
            .s("angle", "Start Angle", 35, -180...180, "°"), .s("frequency", "Swings per Second", 0.9, 0.05...10), .pct("damping", "Damping", 35), .s("length", "Come to Rest After", 4, 0.1...60, "s"), .point("pivot", "Pivot", 0.5, 0)] + shakeTail,
           .motion { c in plan(c, pivot: SIMD2<Double>(c.values.point("pivot"))) { t, v in
               let x = max(c.sinceIn + (t - c.time), 0), d = v.d("length"), u = max(0, 1 - x / d), k = exp(-x * v.d("damping") / 100 * 3) * u * u * (3 - 2 * u)
               return WarpSample(rotation: v.d("angle") * cos(x * v.d("frequency") * 2 * .pi) * k * c.envelope(t, v))
           } }),

        fx("drop", "Drop Bounce", .shake, "Falls into place and bounces under gravity.", ["fall", "land"], [
            .pct("height", "Drop Height", 60, -300...300), .s("fall", "Fall Time", 0.35, 0.05...3, "s"), .int("bounces", "Bounces", 3, 0...8), .pct("energy", "Bounciness", 45, 0...95), .pct("squash", "Squash", 12), .s("tilt", "Tilt", 0, -45...45, "°")] + restTail,
           .motion { c in plan(c, pivot: [0.5, 1]) { t, v in
               var x = max(c.sinceIn + (t - c.time), 0); let f = v.d("fall"), e = v.d("energy") / 100
               var h = 0.0, hit = 0.0, turn = 1.0
               if x < f { h = 1 - (x / f) * (x / f) } else {
                   x -= f; var len = 2 * f * e, peak = e * e; turn = 0
                   for i in 0..<v.int("bounces") where len > 1e-4 { if x < len { let y = 2 * x / len - 1; h = peak * (1 - y * y); hit = i == 0 ? 1 : 0.5; hit *= max(0, 1 - x / (f * 0.25)); break }; x -= len; len *= e; peak *= e * e }
               }
               let sq = v.d("squash") / 100 * hit
               return WarpSample(offset: SIMD2(0, -h * v.d("height") / 100), scale: SIMD2(1 + sq, 1 - sq), rotation: v.d("tilt") * h * (turn == 1 ? 1 : 0.4))
           } }),

        fx("drift", "Slow Drift", .shake, "Floating movement on a smooth closed path. Loops perfectly.", ["float", "orbit", "ken burns", "parallax"], [
            .px("x", "Horizontal", 40, 0...1000), .px("y", "Vertical", 25, 0...1000), .s("period", "Loop Time", 8, 0.5...120, "s"), .s("rotation", "Rotation", 1.5, 0...90, "°"), .pct("zoom", "Breathing Zoom", 3), .angle("phase", "Phase")] + shakeTail,
           .motion { c in plan(c) { t, v in
               let a = t / v.d("period") * 2 * .pi + v.d("phase") * .pi / 180, k = c.envelope(t, v)
               return WarpSample(offset: SIMD2(sin(a) * v.d("x"), sin(a * 2 + 0.6) * v.d("y")) * k / c.layerSize, scale: SIMD2(repeating: 1 + (0.5 + 0.5 * cos(a)) * v.d("zoom") / 100 * k), rotation: sin(a + 1.1) * v.d("rotation") * k)
           } }),

        fx("stopmotion", "Stop Motion Jitter", .shake, "Holds a slightly wrong placement for a few frames, like hand moved artwork.", ["paper", "handmade", "wiggle hold"], [
            .int("hold", "Hold Frames", 3, 1...60), .px("position", "Position", 6, 0...300), .s("rotation", "Rotation", 0.8, 0...90, "°"), .pct("scale", "Scale", 1), .seed()] + stepTail,
           .motion { c in let hold = c.values.d("hold"), n = (c.time * c.fps / hold + 1e-4).rounded(.down); return plan(c) { t, v in
               let s = v.d("seed") * 1.7, k = c.envelope(t, v)
               return WarpSample(offset: SIMD2(steppedRandom(n, s), steppedRandom(n, s + 1)) * v.d("position") * k / c.layerSize, scale: SIMD2(repeating: 1 + steppedRandom(n, s + 2) * v.d("scale") / 100 * k), rotation: steppedRandom(n, s + 3) * v.d("rotation") * k)
           } }),

        fx("channels", "RGB Shake", .shake, "Red, green and blue each shake on their own.", ["chromatic", "color shake"], [
            .px("amount", "Amount", 26, 0...500), .s("frequency", "Frequency", 9, 0.1...40, "/s"), .pct("together", "Move Together", 0), .s("rotation", "Rotation", 0.6, 0...45, "°"), .seed()] + shakeTail,
           .custom { c in
               var out: Surface?
               for ch in 0..<3 {
                   let s = try c.motion(plan(c) { t, v in
                       let k = c.envelope(t, v), x = t * v.d("frequency"), base = v.d("seed") * 5.7, g = v.d("together") / 100, own = base + 20 * Double(ch + 1)
                       func n(_ o: Double) -> Double { smoothNoise(x, base + o) * g + smoothNoise(x, own + o) * (1 - g) }
                       return WarpSample(offset: SIMD2(n(0), n(1)) * v.d("amount") * k / c.layerSize, rotation: n(2) * v.d("rotation") * k)
                   })
                   out = try out.map { try c.run("fxTakeChannel", $0, aux: s, params: [Float(ch)]) } ?? s
               }
               return out!
           }),

        fx("spring", "Spring", .shake, "Starts out of place and springs into position.", ["elastic", "overshoot", "pop"], [
            .pct("x", "Offset X", 0, -200...200), .pct("y", "Offset Y", 25, -200...200), .pct("scale", "Start Scale", 100, 0...400), .s("rotation", "Start Rotation", 0, -360...360, "°"), .s("frequency", "Stiffness", 2.6, 0.2...15, "/s"), .pct("damping", "Damping", 30, 2...100), .s("delay", "Delay", 0, 0...10, "s"), .s("length", "Come to Rest After", 2, 0.1...20, "s"), .point("pivot", "Pivot")] + restTail,
           .motion { c in plan(c, pivot: SIMD2<Double>(c.values.point("pivot"))) { t, v in
               let x = max(c.sinceIn + (t - c.time) - v.d("delay"), 0), w = v.d("frequency") * 2 * .pi, z = min(v.d("damping") / 100, 0.999), wd = w * (1 - z * z).squareRoot(), u = max(0, 1 - x / v.d("length"))
               let k = exp(-z * w * x) * (cos(wd * x) + z * w / wd * sin(wd * x)) * u * u * (3 - 2 * u)
               return WarpSample(offset: SIMD2(v.d("x"), v.d("y")) / 100 * k, scale: SIMD2(repeating: max(0.001, 1 + (v.d("scale") / 100 - 1) * k)), rotation: v.d("rotation") * k)
           } }),

        fx("orbit3d", "3D Sway", .shake, "Tilts the layer around in space with real perspective.", ["parallax", "gimbal", "wobble"], [
            .s("x", "Up/Down Tilt", 8, 0...80, "°"), .s("y", "Left/Right Tilt", 14, 0...80, "°"), .s("speed", "Speed", 0.35, 0.01...10, "/s"), .choice("path", "Path", ["Circle", "Figure Eight", "Random"]), .pct("zoom", "Overscan", 12), .seed()] + shakeTail,
           .motion { c in plan(c) { t, v in
               let a = t * v.d("speed") * 2 * .pi, k = c.envelope(t, v), s = v.d("seed") * 9.1; let d: SIMD2<Double>
               switch v.int("path") { case 0: d = SIMD2(cos(a), sin(a)); case 1: d = SIMD2(sin(2 * a), sin(a)); default: d = SIMD2(smoothNoise(a * 0.6, s), smoothNoise(a * 0.6, s + 1)) }
               return WarpSample(scale: SIMD2(repeating: 1 + v.d("zoom") / 100 * k), tilt: d * SIMD2(v.d("x"), v.d("y")) * k)
           } }),

        fx("audio", "Audio Shake", .shake, "Shakes and zooms with the loudness of the music.", ["beat", "bass", "music", "reactive"], [
            .choice("band", "React To", ["Bass", "Middle", "Treble", "Everything"]), .pct("threshold", "Threshold", 35), .px("amount", "Shake", 60, 0...800), .pct("zoom", "Zoom", 10, 0...200), .s("rotation", "Rotation", 1.5, 0...45, "°"), .s("frequency", "Frequency", 14, 1...40, "/s"), .layer("source", "Audio Layer"), .seed()] + shakeTail,
           .motion { c in
               let bands = c.host.spectrum(at: c.compTime, bands: 24, layer: c.instance.layerRefs["source"]), b = c.values.int("band"), r = b == 0 ? 0..<4 : b == 1 ? 6..<14 : b == 2 ? 15..<24 : 0..<24
               let level = r.map { bands.indices.contains($0) ? Double(bands[$0]) : 0 }.max() ?? 0, th = c.values.d("threshold") / 100, hit = min(max((level - th) / max(1 - th, 0.05), 0), 1)
               return plan(c) { t, v in
                   let k = hit * c.envelope(t, v), x = t * v.d("frequency"), s = v.d("seed") * 4.7
                   return WarpSample(offset: SIMD2(smoothNoise(x, s), smoothNoise(x, s + 1)) * v.d("amount") * k / c.layerSize, scale: SIMD2(repeating: 1 + v.d("zoom") / 100 * k), rotation: smoothNoise(x, s + 2) * v.d("rotation") * k)
               }
           }),

        fx("twitch", "Twitch", .shake, "Random bursts of slide, zoom, blur, light and color, all at chaotic moments.", ["glitch", "video copilot", "chaos"], [
            .s("rate", "Bursts per Second", 3, 0.1...20), .s("length", "Burst Length", 0.16, 0.02...1, "s"), .pct("slide", "Slide", 45, 0...300), .pct("scale", "Scale", 30, 0...300), .pct("blur2", "Blur", 35, 0...300), .pct("light", "Light", 45, 0...300), .pct("color", "Color Split", 45, 0...300), .angle("angle", "Slide Direction", 0), .pct("spread", "Direction Spread", 30), .seed()] + shakeTail,
           .custom { c in
               // Each operator fires on its own schedule, so bursts overlap unpredictably but always repeat for the same seed.
               func burst(_ t: Double, _ v: FXValues, _ op: Double) -> (Double, Double) {
                   var best = 0.0, sign = 1.0
                   let rate = v.d("rate"), n = (t * rate).rounded(.down), s = v.d("seed") * 3.1 + op * 11.7
                   for i in [n - 1, n] {
                       let at = (i + 0.5 * (steppedRandom(i, s) + 1)) / rate, y = (t - at) / v.d("length")
                       guard y > 0, y < 1, steppedRandom(i, s + 1) > -0.25 else { continue }
                       let k = pow(sin(y * .pi), 1.5) * (0.4 + 0.6 * abs(steppedRandom(i, s + 2)))
                       if k > best { best = k; sign = steppedRandom(i, s + 3) }
                   }
                   return (best * c.envelope(t, v), sign)
               }
               let v = c.values
               var s = try c.motion(plan(c) { t, v in
                   let (m, r) = burst(t, v, 0), (z, zs) = burst(t, v, 1), a = (v.d("angle") + r * v.d("spread") / 100 * 180) * .pi / 180
                   return WarpSample(offset: SIMD2(cos(a), sin(a)) * m * (r < 0 ? -1 : 1) * v.d("slide") / 100 * 0.35, scale: SIMD2(repeating: exp(z * (zs < -0.3 ? -0.4 : 1) * v.d("scale") / 100 * 0.8)))
               })
               let (b, _) = burst(c.time, v, 2), (l, ls) = burst(c.time, v, 3), (k, ks) = burst(c.time, v, 4)
               let sigma = Float(b * v.d("blur2") / 100 * 40) * c.scale
               s = try c.gaussian(s, sigma, sigma)
               return k + l < 1e-4 ? s : try c.run("fxTwitchFinish", s, params: [Float(l * v.d("light") / 100 * (ls < -0.5 ? -1.2 : 2.6)), Float(k * v.d("color") / 100 * 0.05 * (ks < 0 ? -1 : 1))])
           }),
    ]
}
