import Foundation
import simd
import FluxoraCore

extension FXContext {
    /// Sum of blurs that double in width, each weighted by its area. The result falls off with the square of
    /// distance, the way light really does, instead of the flat disc a single blur gives.
    func lightPyramid(_ light: Surface, radius: Float, falloff: Float) throws -> Surface {
        let depth = max(1, min(9, Int(log2(max(radius, 2)).rounded(.up))))
        var levels = [light]
        while levels.count <= depth, min(levels.last!.width, levels.last!.height) > 3 { levels.append(try half(levels.last!)) }
        // The last level fades in so animated radii change smoothly.
        let last = min(1, max(0, log2(max(radius, 2)) - Float(depth - 1)))
        var up = levels[levels.count - 1]
        for i in stride(from: levels.count - 2, through: 0, by: -1) {
            let weight = (i == levels.count - 2 ? last : 1) * falloff
            up = try run("fxGlowUp", up, aux: levels[i], params: [weight], size: (levels[i].width, levels[i].height))
        }
        return up
    }

    func brightPass(_ threshold: Float, _ softness: Float, fromAlpha: Bool = false, input: Surface? = nil) throws -> Surface {
        try run("fxBrightPass", input, params: [threshold / 100, softness / 100, fromAlpha ? 1 : 0])
    }

    /// Star shaped streaks from bright spots.
    func streaks(_ light: Surface, points: Int, length: Float, rotation: Float, chroma: Float) throws -> Surface {
        var total: Surface?
        let passes = 4, longest = pow(4, Float(passes)), unit = max(length / longest, 0.05)
        for i in 0..<points {
            let a = (rotation + 360 * Float(i) / Float(points)) * .pi / 180
            var s = light
            for n in 0..<passes {
                s = try run("fxStreakPass", s, params: [cos(a) * unit, sin(a) * unit, pow(4, Float(n)), 0.984, chroma])
            }
            total = try total.map { try run("fxAddImages", $0, aux: s, params: [1]) } ?? s
        }
        return total ?? light
    }
}

extension EffectCatalog {
    static let glow: [EffectProgram] = [
        fx("deep", "Deep Glow", .glow, "Physically based glow that falls off naturally over a very wide area.", ["bloom", "light", "neon"], [
            .px("radius", "Radius", 300, 1...1500), .pct("exposure", "Exposure", 45, 0...300), .pct("threshold", "Threshold", 45), .pct("soft", "Threshold Smooth", 40),
            .pct("falloff", "Spread", 78, 20...100), .color("tint", "Tint", 1, 0.75, 0.45), .pct("tintAmount", "Tint Amount", 0), .pct("chroma", "Chromatic Aberration", 0),
            .pct("saturation", "Saturation", 100, 0...200), .toggle("only", "Glow Only", false), .choice("blend", "Blend", ["Add", "Screen"], 1),
        ], .custom { c in
            // Glow is wide, so it is built from a half size copy.
            let base = try c.half(c.src)
            let light = try c.lightPyramid(try c.brightPass(c.f("threshold"), c.f("soft"), input: base), radius: c.px("radius") / 2, falloff: c.f("falloff") / 100)
            let k = c.values.color("tint")
            return try c.run("fxDeepGlowMix", c.src, aux: light, params: [c.f("exposure") / 100, k.x, k.y, k.z, 1, c.f("tintAmount"), c.f("chroma"), c.f("saturation"), c.f("only"), c.f("blend")])
        }, margin: { $0.d("radius") * 0.35 }),

        fx("bloom", "Bloom", .glow, "Single soft halo around the brightest areas.", ["glow", "highlight"], [
            .px("radius", "Radius", 60, 0...400), .pct("intensity", "Intensity", 70, 0...300), .pct("threshold", "Threshold", 65), .choice("mode", "Blend", ["Add", "Screen"], 1),
        ], .custom { c in
            let s = c.px("radius") / 2
            return try c.combineLight(c.src, try c.gaussian(try c.brightPass(c.f("threshold"), 20), s, s), amount: c.f("intensity") / 100, mode: c.values.int("mode"))
        }, margin: { $0.d("radius") }),

        fx("edge", "Edge Glow", .glow, "Lights up only the outlines found in the picture.", ["neon", "contour"], [
            .pct("threshold", "Edge Threshold", 20), .px("radius", "Radius", 26, 0...200), .color("color", "Color", 0.3, 0.75, 1), .toggle("source", "Use Picture Colors", false),
            .pct("intensity", "Intensity", 80, 0...300), .pct("darken", "Darken Picture", 0),
        ], .custom { c in
            let e = try c.run("fxEdgeDetect", params: [1, c.f("threshold") / 100]), s = c.px("radius") / 2
            let near = try c.gaussian(e, s * 0.25, s * 0.25), far = try c.gaussian(e, s, s)
            let k = c.values.color("color")
            return try c.run("fxEdgeGlowMix", c.src, aux: try c.run("fxAddImages", near, aux: far, params: [1.5]), params: [k.x, k.y, k.z, 1, c.f("source"), c.f("intensity"), c.f("darken")])
        }, margin: { $0.d("radius") }),

        fx("halation", "Halation", .glow, "Red fringe that film shows around strong highlights.", ["film", "analog", "red glow"], [
            .pct("amount", "Amount", 50), .px("radius", "Radius", 40, 0...250), .pct("warmth", "Redness", 55), .pct("threshold", "Threshold", 60),
        ], .custom { c in
            let s = c.px("radius") / 2
            return try c.run("fxHalationMix", c.src, aux: try c.gaussian(try c.brightPass(c.f("threshold"), 30), s, s), params: [c.f("amount"), c.f("warmth"), 0])
        }),

        fx("diffusion", "Diffusion Filter", .glow, "Soft filter in front of the lens: highlights bloom and contrast eases.", ["pro mist", "dreamy", "soft"], [
            .pct("amount", "Strength", 45), .px("radius", "Radius", 50, 0...300), .pct("highlights", "Favor Highlights", 60), .pct("contrast", "Keep Contrast", 20),
        ], .custom { c in
            let s = c.px("radius") / 2
            return try c.run("fxDiffusionMix", c.src, aux: try c.gaussian(c.src, s, s), params: [c.f("amount"), c.f("highlights"), c.f("contrast")])
        }),

        fx("rays", "Light Rays", .glow, "Beams streaming out of bright areas from a point.", ["god rays", "volumetric", "shine"], [
            .point("center", "Light Position", 0.5, 0.2), .pct("length", "Length", 60), .pct("intensity", "Intensity", 80, 0...300), .pct("threshold", "Threshold", 55),
            .pct("decay", "Decay", 40), .color("color", "Color", 1, 0.93, 0.8), .pct("shimmer", "Shimmer", 30), .toggle("only", "Rays Only", false),
        ], .kernel("fxLightRays"), margin: { $0.d("length") * 3 }),

        fx("glint", "Star Glint", .glow, "Star shaped streaks from highlights.", ["star filter", "cross", "glitter"], [
            .int("points", "Points", 4, 2...8), .px("length", "Length", 180, 10...1200), .angle("angle", "Rotation", 45), .pct("threshold", "Threshold", 78),
            .pct("intensity", "Intensity", 100, 0...400), .pct("chroma", "Rainbow", 25), .color("color", "Tint", 1, 1, 1),
        ], .custom { c in
            let s = try c.streaks(try c.brightPass(c.f("threshold"), 15), points: c.values.int("points"), length: c.px("length"), rotation: c.f("angle"), chroma: c.f("chroma") / 100)
            let k = c.values.color("color")
            return try c.run("fxTintedAdd", c.src, aux: s, params: [k.x, k.y, k.z, 1, c.f("intensity") / 100 * 2.2])
        }, margin: { $0.d("length") * 0.5 }),

        fx("anamorphic", "Anamorphic Streak", .glow, "Long horizontal streaks from an anamorphic lens.", ["blue", "flare", "cinema"], [
            .px("length", "Length", 700, 20...2500), .pct("threshold", "Threshold", 75), .pct("intensity", "Intensity", 100, 0...400), .color("color", "Color", 0.25, 0.5, 1), .angle("angle", "Angle"),
        ], .custom { c in
            // A squeezed copy makes the streak long and thin at little cost.
            let bright = try c.brightPass(c.f("threshold"), 15)
            let s = try c.streaks(bright, points: 2, length: c.px("length"), rotation: c.f("angle"), chroma: 0)
            let soft = try c.gaussian(s, 3 * c.scale, 1.2 * c.scale), k = c.values.color("color")
            return try c.run("fxTintedAdd", c.src, aux: soft, params: [k.x, k.y, k.z, 1, c.f("intensity") / 100 * 4])
        }),

        fx("flare", "Lens Flare", .glow, "Complete optical flare with core, streak, ghosts, halo and lens dirt.", ["optical flares", "sun"], [
            .point("source", "Light Position", 0.3, 0.3), .pct("intensity", "Brightness", 100, 0...400), .pct("scale", "Scale", 100, 10...400), .color("color", "Color", 1, 0.85, 0.65),
            .choice("style", "Lens", ["Spherical Zoom", "Anamorphic", "Vintage Prime"]), .pct("ghosts", "Ghosts", 70, 0...300), .pct("streak", "Streak", 50, 0...300), .pct("rays", "Rays", 60, 0...300),
            .pct("dirt", "Lens Dirt", 20, 0...300), .pct("flicker", "Flicker", 0), .seed(), .toggle("occlude", "Hide Behind Objects", false),
        ], .kernel("fxLensFlare"), fills: true),

        fx("leak", "Light Leak", .glow, "Drifting color that spills in from the edges of the frame.", ["film", "overlay"], [
            .pct("amount", "Intensity", 80, 0...300), .pct("speed", "Speed", 60, 0...400), .pct("scale", "Scale", 100, 20...400),
            .color("color1", "First Color", 1, 0.35, 0.08), .color("color2", "Second Color", 1, 0.1, 0.35), .seed(), .pct("reach", "Reach", 40),
        ], .kernel("fxLightLeak")),

        fx("flicker", "Light Flicker", .glow, "Unsteady exposure, from slow breathing to a failing bulb.", ["exposure", "candle"], [
            .pct("amount", "Amount", 40, 0...200), .s("speed", "Speed", 8, 0...60, "/s"), .pct("random", "Per Frame Randomness", 30), .pct("color", "Color Shift", 0), .seed(),
        ], .kernel("fxFlicker")),

        fx("strobe", "Strobe", .glow, "Regular flashes of color, inversion or nothing.", ["flash", "blink"], [
            .s("rate", "Flashes per Second", 6, 0.1...30), .pct("duty", "Flash Length", 40), .color("color", "Color", 1, 1, 1), .pct("opacity", "Opacity", 100),
            .choice("mode", "Mode", ["Color", "Invert", "Hide"]), .pct("skip", "Random Skips", 0), .seed(),
        ], .kernel("fxStrobe")),

        fx("sparkle", "Sparkle", .glow, "Twinkling stars that settle on bright spots.", ["glitter", "bling", "shine"], [
            .pct("threshold", "Threshold", 52), .pct("density", "Density", 60), .px("size", "Size", 64, 4...300), .pct("brightness", "Brightness", 130, 0...400),
            .color("color", "Color", 1, 0.96, 0.88), .pct("twinkle", "Twinkle", 80), .int("points", "Points", 4, 4...8), .seed(),
        ], .kernel("fxSparkle")),

        fx("spot", "Spotlight", .glow, "Lights the picture with an aimed cone and lets the rest fall dark.", ["stage", "relight"], [
            .point("position", "Light Position", 0.5, 0), .point("target", "Aim At", 0.5, 0.5), .s("cone", "Cone Angle", 40, 1...170, "°"), .pct("feather", "Feather", 60),
            .pct("intensity", "Intensity", 130, 0...500), .pct("ambient", "Ambient", 18), .color("color", "Color", 1, 0.96, 0.88), .pct("height", "Height", 45, 5...200),
        ], .kernel("fxSpotlight")),

        fx("rim", "Rim Light", .glow, "Edge light on a cut-out subject or text, from any direction.", ["backlight", "light wrap"], [
            .angle("angle", "Light Direction", -60), .px("width", "Width", 18, 0...150), .pct("intensity", "Intensity", 90, 0...400), .color("color", "Color", 1, 0.9, 0.75), .pct("wrap", "Wrap Around", 0),
        ], .custom { c in let s = c.px("width") / 2; return try c.run("fxRimLight", c.src, aux: try c.gaussian(c.src, s, s, clampEdges: false)) }),

        fx("outer", "Outer Glow", .glow, "Solid color glow around the layer's shape.", ["layer style", "text glow"], [
            .color("color", "Color", 0.4, 0.8, 1), .pct("opacity", "Opacity", 85), .px("size", "Size", 40, 0...400), .pct("spread", "Spread", 25),
        ], .custom { c in
            let s = c.px("size") / 2, k = c.values.color("color")
            return try c.run("fxAlphaGlow", c.src, aux: try c.gaussian(c.src, s, s, clampEdges: false), params: [k.x, k.y, k.z, 1, c.f("opacity"), c.f("spread"), 0])
        }, margin: { $0.d("size") * 1.5 }),

        fx("inner", "Inner Glow", .glow, "Color that creeps in from the edges of the layer's shape.", ["layer style"], [
            .color("color", "Color", 1, 0.9, 0.6), .pct("opacity", "Opacity", 85), .px("size", "Size", 30, 0...400), .pct("spread", "Spread", 20),
        ], .custom { c in
            let s = c.px("size") / 2, k = c.values.color("color")
            return try c.run("fxAlphaGlow", c.src, aux: try c.gaussian(c.src, s, s, clampEdges: false), params: [k.x, k.y, k.z, 1, c.f("opacity"), c.f("spread"), 1])
        }),

        fx("sweep", "Light Sweep", .glow, "A band of light that travels across text or a logo.", ["shine", "gleam", "cc light sweep"], [
            .pct("position", "Position", 50, 0...100), .angle("angle", "Direction", 25), .px("width", "Width", 120, 1...1000), .pct("intensity", "Intensity", 100, 0...400),
            .pct("soft", "Softness", 80), .color("color", "Color", 1, 1, 1), .pct("edge", "Edge Relief", 40),
        ], .kernel("fxLightSweep")),

        fx("caustics", "Water Caustics", .glow, "Moving web of light, as seen on the floor of a pool.", ["underwater", "ripples"], [
            .pct("amount", "Intensity", 90, 0...400), .px("scale", "Scale", 420, 50...3000), .pct("speed", "Speed", 50, 0...400), .pct("sharp", "Sharpness", 45),
            .color("color", "Color", 0.8, 0.97, 1), .px("refraction", "Refraction", 5, 0...60),
        ], .kernel("fxCaustics")),

        fx("aura", "Energy Outline", .glow, "Living, electric line that follows the outline of text or a cut-out.", ["saber", "neon", "fire", "electric"], [
            .color("color", "Color", 0.2, 0.55, 1), .px("core", "Core Size", 3, 0.5...30), .pct("glow", "Glow", 70, 0...300), .px("distort", "Distortion", 10, 0...120),
            .px("detail", "Distortion Scale", 60, 5...500), .pct("speed", "Speed", 100, 0...600), .pct("intensity", "Intensity", 100, 0...400), .toggle("keep", "Show Source", true),
        ], .custom { c in let s = max(8 * c.scale, 2); return try c.run("fxAura", c.src, aux: try c.gaussian(c.src, s, s, clampEdges: false)) }, margin: { 40 + $0.d("distort") }),
    ]
}
