import Foundation
import simd
import FluxoraCore

/// 0 shows the layer untouched. Positive leaves the screen, negative is still arriving, so one curve can run
/// through a cut without changing speed.
private let signed = ParamSpec.pct("completion", "Completion", 0, -100...100, help: "0 is in place, 100 has left, -100 has not arrived yet.")
private let progress = ParamSpec.pct("completion", "Completion", 0, help: "0 is fully visible, 100 is fully gone.")
private let motionTail: [ParamSpec] = [.pct("blur", "Motion Blur", 100, 0...400), .choice("edges", "Edges", ["Transparent", "Mirror", "Repeat Pixels", "Wrap"], 1)]

private func move(_ c: FXContext, pivot: SIMD2<Double> = [0.5, 0.5], _ f: @escaping (Double, FXValues) -> WarpSample) -> MotionPlan {
    // Keyframes are read again at every moment inside the shutter, so blur follows the real easing curve.
    MotionPlan(sample: { t in let v = c.valuesAt(t); return f(v.d("completion") / 100, v) }, shutter: c.values.d("blur") / 100, edges: EdgeFill(rawValue: c.values.int("edges")) ?? .mirror, pivot: pivot)
}

public extension EffectCatalog {
    /// Transitions whose completion runs from -100 to 100.
    static let signedTransitions: Set<String> = ["transition.zoom", "transition.slide", "transition.spin", "transition.move", "transition.flip", "transition.lens", "transition.stretch", "transition.swing"]
}

extension EffectCatalog {
    static let transition: [EffectProgram] = [
        fx("zoom", "Zoom Through", .transition, "Dives into or out of the picture.", ["zoom in", "zoom out", "punch"], [signed, .s("amount", "Zoom", 4, 1.05...20, "x"), .choice("direction", "Direction", ["In", "Out"]), .point("center", "Center"), .s("spin", "Spin", 0, -360...360, "°")] + motionTail,
           .motion { c in move(c, pivot: SIMD2<Double>(c.values.point("center"))) { d, v in WarpSample(scale: SIMD2(repeating: exp(log(v.d("amount")) * d * (v.int("direction") == 0 ? 1 : -1))), rotation: v.d("spin") * d) } }),
        fx("slide", "Whip Slide", .transition, "Fast camera pan in any direction.", ["whip pan", "swipe", "push"], [signed, .angle("angle", "Direction", 180), .pct("distance", "Distance", 100, 5...400), .pct("zoom", "Zoom Dip", 0, 0...80), .s("tilt", "Lean", 0, -45...45, "°")] + motionTail,
           .motion { c in move(c) { d, v in let a = v.d("angle") * .pi / 180, k = sin(min(abs(d), 1) * .pi); return WarpSample(offset: SIMD2(cos(a), sin(a)) * d * v.d("distance") / 100, scale: SIMD2(repeating: 1 - v.d("zoom") / 100 * k), rotation: v.d("tilt") * k) } }),
        fx("spin", "Spin", .transition, "Turns through the cut.", ["rotate", "roll"], [signed, .s("angle", "Angle", 120, -1080...1080, "°"), .s("zoom", "Zoom", 1.6, 1...8, "x"), .point("center", "Center")] + motionTail,
           .motion { c in move(c, pivot: SIMD2<Double>(c.values.point("center"))) { d, v in WarpSample(scale: SIMD2(repeating: exp(log(v.d("zoom")) * abs(d))), rotation: v.d("angle") * d) } }),
        fx("move", "Zoom + Slide", .transition, "Slide, zoom and rotation on one shared curve, so combined moves stay in step across a cut.", ["combo", "smooth", "seamless"], [signed, .pct("x", "Slide X", -60, -400...400), .pct("y", "Slide Y", 0, -400...400), .s("zoom", "Zoom", 2.2, 0.05...20, "x"), .s("rotation", "Rotation", 0, -720...720, "°"), .point("center", "Center")] + motionTail,
           // Zoom scales around the pivot in log space and the slide is applied after it, so neither shifts the other.
           .motion { c in move(c, pivot: SIMD2<Double>(c.values.point("center"))) { d, v in WarpSample(offset: SIMD2(v.d("x"), v.d("y")) / 100 * d, scale: SIMD2(repeating: exp(log(v.d("zoom")) * d)), rotation: v.d("rotation") * d) } }),
        fx("flip", "Card Flip", .transition, "Turns the layer over in 3D.", ["3d", "door", "cube"], [signed, .choice("axis", "Axis", ["Vertical", "Horizontal"]), .pct("hinge", "Hinge", 50), .pct("zoom", "Pull Back", 15)] + [.pct("blur", "Motion Blur", 100, 0...400), .choice("edges", "Edges", ["Transparent", "Mirror", "Repeat Pixels", "Wrap"])],
           .motion { c in let vertical = c.values.int("axis") == 0, h = c.values.d("hinge") / 100; return move(c, pivot: vertical ? [h, 0.5] : [0.5, h]) { d, v in
               let a = min(max(d, -1), 1) * 89.9; return WarpSample(scale: SIMD2(repeating: 1 - v.d("zoom") / 100 * sin(abs(d) * .pi / 2)), tilt: vertical ? SIMD2(0, a) : SIMD2(a, 0), opacity: abs(d) >= 0.999 ? 0 : 1) } }),
        fx("swing", "Swing Away", .transition, "Pivots from a corner like a hinged panel.", ["corner", "hinge"], [signed, .s("angle", "Angle", 95, -360...360, "°"), .point("pivot", "Pivot", 0, 1)] + [.pct("blur", "Motion Blur", 100, 0...400), .choice("edges", "Edges", ["Transparent", "Mirror", "Repeat Pixels", "Wrap"])],
           .motion { c in move(c, pivot: SIMD2<Double>(c.values.point("pivot"))) { d, v in WarpSample(rotation: v.d("angle") * d) } }),
        fx("lens", "Lens Warp", .transition, "Bulging wide-angle punch with color fringes.", ["warp", "fisheye", "bend"], [signed, .pct("warp", "Warp", 90, -100...300), .pct("zoom", "Zoom", 80, -300...300), .point("center", "Center"), .pct("split", "Color Fringe", 40)], .kernel("fxLensPunch")),
        fx("stretch", "Stretch", .transition, "Pulls one side of the picture like rubber.", ["elastic", "smear"], [signed, .angle("angle", "Direction"), .pct("amount", "Amount", 100, 0...300)], .kernel("fxStretchOut")),
        fx("linear", "Linear Wipe", .transition, "Straight edge moving across.", ["wipe"], [progress, .angle("angle", "Angle"), .pct("feather", "Feather", 5)], .kernel("fxLinearWipe")),
        fx("clock", "Clock Wipe", .transition, "Sweeps around a point. More blades make a fan.", ["radial wipe", "fan"], [progress, .angle("start", "Start Angle"), .pct("feather", "Feather", 2), .point("center", "Center"), .toggle("clockwise", "Clockwise", true), .int("blades", "Blades", 1, 1...24)], .kernel("fxRadialWipe")),
        fx("iris", "Iris", .transition, "Closes or opens through a shape.", ["circle", "heart", "star", "diamond"], [progress, .choice("shape", "Shape", ["Circle", "Square", "Diamond", "Star", "Heart"]), .pct("feather", "Feather", 2), .point("center", "Center"), .angle("rotation", "Rotation"), .toggle("invert", "From Inside", false)], .kernel("fxIrisWipe")),
        fx("blinds", "Blinds", .transition, "Many parallel wipes at once.", ["venetian"], [progress, .px("width", "Width", 90, 4...1000), .angle("angle", "Angle"), .pct("feather", "Feather", 5)], .kernel("fxBlinds")),
        fx("blocks", "Block Dissolve", .transition, "Disappears square by square.", ["checker", "mosaic"], [progress, .px("size", "Block Size", 90, 1...800), .pct("soft", "Softness", 5), .seed(), .choice("order", "Order", ["Random", "Sweep", "From Center", "Checkerboard"])], .kernel("fxBlockDissolve")),
        fx("gradient", "Luma Wipe", .transition, "Uses brightness, of this or another layer, to decide what goes first.", ["gradient wipe", "map"], [progress, .pct("soft", "Softness", 25), .toggle("invert", "Invert", false), .layer("map", "Wipe Map")], .custom { c in try c.run("fxGradientWipe", c.src, aux: try c.layerInput("map") ?? c.src) }),
        fx("flash", "Flash", .transition, "Burns out to a color with blooming highlights.", ["white flash", "camera"], [progress, .pct("bright", "Brightness", 100, 0...300), .color("color", "Color", 1, 1, 1), .pct("bloom", "Bloom", 60)],
           .custom { c in let s = 40 * c.scale * min(abs(c.f("completion")) / 40, 1); return try c.run("fxFlash", c.src, aux: try c.gaussian(c.src, s, s)) }),
        fx("burn", "Film Burn", .transition, "Hot orange light eats through the frame.", ["light leak", "projector"], [progress, .px("scale", "Scale", 520, 40...3000), .seed(), .pct("heat", "Heat", 30, 0...200), .toggle("through", "Burn Through", true)], .kernel("fxFilmBurn")),
        fx("displace", "Displacement Dissolve", .transition, "Melts apart along the picture's own shapes.", ["melt", "morph"], [progress, .px("amount", "Amount", 320, 0...2000), .px("scale", "Scale", 260, 10...2000), .seed(), .pct("luma", "Follow Brightness", 40)], .kernel("fxDisplaceDissolve")),
        fx("glitch", "Glitch Cut", .transition, "Breaks into shifting blocks before it goes.", ["digital"], [progress, .px("block", "Block Size", 48, 4...300), .pct("strength", "Strength", 100, 0...300), .seed(), .pct("split", "Color Split", 60, 0...300)], .kernel("fxGlitchCut")),
        fx("curl", "Page Curl", .transition, "Peels away like a sheet of paper.", ["page turn", "peel"], [progress, .angle("angle", "Direction", 20), .px("radius", "Curl Radius", 110, 10...600), .pct("back", "Paper Back", 65), .pct("shadow", "Shadow", 60)], .kernel("fxPageCurl")),
        fx("shatter", "Shatter", .transition, "Breaks into glass shards that fly apart.", ["glass", "explode", "pieces"], [progress, .int("pieces", "Pieces", 9, 2...30), .pct("spread", "Spread", 90, 0...400), .angle("spin", "Spin", 160), .pct("gravity", "Gravity", 60, -200...300), .seed(), .point("origin", "Impact Point")], .kernel("fxShatter")),
        fx("swirl", "Swirl Away", .transition, "Drains into a point.", ["vortex", "drain"], [progress, .s("turns", "Turns", 1.5, -10...10), .pct("zoom", "Shrink", 100), .point("center", "Center")], .kernel("fxSwirlOut")),
        fx("ink", "Ink Bleed", .transition, "Spreads like ink soaking into paper.", ["liquid", "watercolor"], [progress, .px("scale", "Scale", 240, 10...2000), .pct("soft", "Softness", 25), .seed(), .pct("edge", "Edge Darkness", 45), .point("origin", "Origin")], .kernel("fxInkBleed")),
        fx("pixelate", "Pixelate", .transition, "Dissolves into larger and larger squares.", ["8 bit"], [progress, .px("size", "Largest Pixel", 220, 8...1000), .toggle("fade", "Fade Out", true)], .kernel("fxPixelateOut")),
        fx("dip", "Dip to Color", .transition, "Fades through a solid color.", ["fade to black"], [progress, .color("color", "Color", 0, 0, 0)], .kernel("fxDip")),
        fx("ripple", "Ripple Dissolve", .transition, "Dissolves behind a spreading wave.", ["water"], [progress, .px("amount", "Amplitude", 45, 0...400), .s("waves", "Waves", 9, 1...40), .s("speed", "Speed", 3, 0...20), .point("center", "Center")], .kernel("fxRippleDissolve")),
        fx("blurdissolve", "Blur Dissolve", .transition, "Loses focus while it fades.", ["defocus"], [progress, .px("radius", "Blur", 160, 0...600), .pct("bright", "Brightness", 20)],
           .custom { c in let s = c.px("radius") / 2 * min(abs(c.f("completion")) / 100, 1); return try c.run("fxBlurDissolve", c.src, aux: try c.gaussian(c.src, s, s)) }),
        fx("sliceslide", "Slice Slide", .transition, "Cuts into strips that slide off in opposite directions.", ["strips"], [progress, .int("slices", "Slices", 8, 1...60), .angle("angle", "Direction"), .pct("stagger", "Stagger", 60, 0...300), .seed()], .kernel("fxSliceSlide")),
        fx("tiles", "Tile Flip", .transition, "A wall of tiles that turn away one after another.", ["mosaic", "split flap"], [progress, .int("columns", "Columns", 8, 1...40), .pct("stagger", "Stagger", 120, 0...400), .choice("order", "Order", ["Left to Right", "Top to Bottom", "Random"], 2), .seed()], .kernel("fxTileFlip")),
        fx("paper", "Paper Burn", .transition, "Chars and burns away with glowing edges.", ["fire", "ember"], [progress, .px("scale", "Scale", 280, 10...2000), .pct("width", "Ember Width", 45), .seed(), .color("ember", "Ember Color", 1, 0.42, 0.08)], .kernel("fxPaperBurn")),
        fx("noise", "Noise Dissolve", .transition, "Fades out through a cloudy pattern.", ["dissolve", "organic"], [progress, .px("scale", "Scale", 180, 2...2000), .pct("soft", "Softness", 20), .seed(), .int("detail", "Detail", 4, 1...7)], .kernel("fxNoiseDissolve")),
    ]
}
