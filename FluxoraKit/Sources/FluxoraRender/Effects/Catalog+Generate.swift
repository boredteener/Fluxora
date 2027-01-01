import Foundation
import FluxoraCore

private func placed(_ mode: Int = 0) -> [ParamSpec] {
    [.choice("blend", "Blend", ["Over", "Add", "Screen", "Behind", "Inside Layer", "Multiply"], mode), .pct("opacity", "Opacity", 100)]
}

/// Bars and lines need more room than the parameter list, so levels follow the ordinary values.
private func levels(_ c: FXContext, _ values: [Float], style: Float) throws -> Surface {
    try c.run("fxSpectrum", c.src, params: Array(c.values.packed.prefix(21)) + [Float(values.count), style] + values)
}

extension EffectCatalog {
    static let generate: [EffectProgram] = [
        fx("noise", "Fractal Noise", .generate, "Layered noise for smoke, texture, maps and wipes.", ["perlin", "turbulence", "clouds", "texture"], [
            .choice("type", "Type", ["Soft", "Turbulent", "Ridged", "Blocks", "Wood Grain"]), .px("scale", "Scale", 180, 2...3000), .pct("stretch", "Stretch", 100, 5...2000), .angle("rotation", "Rotation"), .pct("contrast", "Contrast", 160, 0...1000), .pct("bright", "Brightness", 0, -100...100),
            .int("detail", "Detail", 6, 1...10), .pct("rough", "Roughness", 52), .angle("evolution", "Evolution"), .s("speed", "Auto Evolve", 0.2, 0...10), .point("offset", "Offset"), .toggle("invert", "Invert", false), .color("dark", "Dark", 0, 0, 0), .color("light", "Light", 1, 1, 1), .seed()] + placed(), .kernel("fxFractalNoise"), fills: true),
        fx("ramp", "Gradient", .generate, "Two color gradient in five shapes.", ["ramp", "linear", "radial", "conic"], [
            .choice("shape", "Shape", ["Linear", "Radial", "Angular", "Reflected", "Diamond"]), .point("start", "Start", 0.5, 0), .point("end", "End", 0.5, 1), .color("a", "Start Color", 0.05, 0.07, 0.16), .color("b", "End Color", 0.95, 0.45, 0.3), .pct("mid", "Midpoint", 50, 2...98), .int("repeat", "Repeat", 1, 1...40), .px("scatter", "Scatter", 0, 0...400)] + placed(), .kernel("fxRamp"), fills: true),
        fx("fourcolor", "Four Color Gradient", .generate, "Blends four movable colors, optionally drifting.", ["mesh gradient", "background"], [
            .point("p1", "Point 1", 0.15, 0.15), .point("p2", "Point 2", 0.85, 0.2), .point("p3", "Point 3", 0.2, 0.85), .point("p4", "Point 4", 0.85, 0.85), .color("c1", "Color 1", 0.98, 0.75, 0.3), .color("c2", "Color 2", 0.9, 0.25, 0.4), .color("c3", "Color 3", 0.15, 0.35, 0.8), .color("c4", "Color 4", 0.1, 0.7, 0.65), .pct("soft", "Blend", 60), .s("move", "Movement", 0, 0...5)] + placed(), .kernel("fxFourColor"), fills: true),
        fx("checker", "Checkerboard", .generate, "Two color squares at any angle.", ["pattern", "squares"], [
            .px("width", "Width", 80, 1...1000), .px("height", "Height", 80, 1...1000), .color("a", "Color A", 0.1, 0.1, 0.12), .color("b", "Color B", 0.9, 0.9, 0.9), .angle("angle", "Angle"), .pct("soft", "Softness", 0), .s("scroll", "Scroll", 0, -20...20, "/s")] + placed(), .kernel("fxChecker"), fills: true),
        fx("grid", "Grid", .generate, "Lines with optional heavier major divisions.", ["lines", "graph paper", "hud"], [
            .px("sx", "Spacing X", 60, 2...1000), .px("sy", "Spacing Y", 60, 2...1000), .px("line", "Line Width", 1.5, 0.2...100), .int("major", "Major Every", 4, 1...20), .px("majorWidth", "Major Width", 3, 0.2...100), .color("color", "Color", 1, 1, 1), .angle("angle", "Angle"), .s("scrollX", "Scroll X", 0, -1000...1000, "px/s"), .s("scrollY", "Scroll Y", 0, -1000...1000, "px/s"), .px("feather", "Feather", 0, 0...100)] + placed(), .kernel("fxGrid"), fills: true),
        fx("fill", "Fill", .generate, "Paints the layer's shape with one color.", ["color overlay", "solid"], [.color("color", "Color", 1, 0.25, 0.2), .pct("shade", "Keep Shading", 0), .pct("opacity", "Opacity", 100)], .kernel("fxFill")),
        fx("lightning", "Lightning", .generate, "Branching electric bolt between two points.", ["electric", "bolt", "energy", "storm"], [
            .point("start", "Start", 0.15, 0.2), .point("end", "End", 0.85, 0.8), .px("amplitude", "Amplitude", 90, 0...800), .px("segment", "Segment Length", 150, 10...1500), .int("detail", "Detail", 6, 1...8), .int("branches", "Branches", 5, 0...12), .px("core", "Core Width", 2.6, 0.3...40), .px("glow", "Glow Width", 20, 1...300), .color("inside", "Core Color", 1, 1, 1), .color("outside", "Glow Color", 0.35, 0.5, 1), .s("speed", "Strikes per Second", 12, 0...60), .pct("flicker", "Flicker", 35), .seed()] + placed(1), .kernel("fxLightning"), fills: true),
        fx("cells", "Cell Pattern", .generate, "Moving organic cells, membranes and plates.", ["worley", "voronoi", "bacteria", "scales"], [
            .choice("type", "Type", ["Bubbles", "Membranes", "Plates", "Crystals", "Pebbles"]), .px("size", "Size", 90, 4...1000), .pct("contrast", "Contrast", 140, 0...600), .angle("evolution", "Evolution"), .s("speed", "Speed", 0.6, 0...10), .color("dark", "Dark", 0.02, 0.05, 0.08), .color("light", "Light", 0.6, 0.95, 0.9), .seed()] + placed(), .kernel("fxCells"), fills: true),
        fx("clouds", "Sky & Clouds", .generate, "Drifting clouds with directional light and a sky gradient.", ["weather", "sky"], [
            .pct("cover", "Coverage", 50), .px("scale", "Scale", 380, 20...3000), .pct("soft", "Softness", 55), .s("wind", "Wind", 25, -1000...1000, "px/s"), .s("evolve", "Evolution", 0.4, 0...10), .angle("light", "Light Angle", 250), .color("top", "Sky Top", 0.12, 0.32, 0.68), .color("bottom", "Sky Horizon", 0.62, 0.8, 0.94), .color("cloud", "Cloud Color", 1, 1, 1), .pct("sky", "Sky Opacity", 100), .seed()] + placed(), .kernel("fxClouds"), fills: true),
        fx("stars", "Starfield", .generate, "Fly through layered stars.", ["space", "galaxy", "warp speed", "hyperspace"], [
            .pct("density", "Density", 40), .pct("size", "Star Size", 100, 10...600), .s("speed", "Speed", 0.6, -20...20), .pct("streak", "Streaks", 30, 0...400), .pct("twinkle", "Twinkle", 35), .pct("color", "Color Variation", 50), .point("center", "Center"), .color("tint", "Tint", 1, 1, 1), .seed()] + placed(1), .kernel("fxStarfield"), fills: true),
        fx("plasma", "Plasma", .generate, "Flowing bands of saturated color.", ["psychedelic", "demo", "lava"], [
            .px("scale", "Scale", 160, 5...2000), .s("speed", "Speed", 1, 0...20), .pct("warp", "Warp", 80, 0...500), .angle("hue", "Hue", 200), .pct("range", "Hue Range", 45, 0...300), .pct("sat", "Saturation", 75), .int("bands", "Hard Bands", 0, 0...20)] + placed(), .kernel("fxPlasma"), fills: true),
        fx("spectrum", "Audio Spectrum", .generate, "Bars that follow the frequencies in the music.", ["music", "equalizer", "visualizer", "bars"], [
            .choice("layout", "Layout", ["Line", "Circle", "Mirrored Circle"]), .point("start", "Start", 0.1, 0.8), .point("end", "End", 0.9, 0.8), .px("height", "Height", 260, 1...2000), .pct("width", "Bar Width", 62, 2...100), .choice("side", "Side", ["Up", "Down", "Both"]), .color("a", "Low Color", 0.25, 0.55, 1), .color("b", "High Color", 1, 0.35, 0.55), .px("radius", "Circle Radius", 200, 5...2000), .pct("round", "Rounded Ends", 100), .pct("glow", "Glow", 25)] + placed()
            + [.choice("style", "Style", ["Bars", "Curve", "Segments"]), .int("bands", "Bands", 48, 4...160), .pct("gain", "Gain", 100, 0...600), .layer("source", "Audio Layer")],
           .custom { c in try levels(c, c.host.spectrum(at: c.compTime, bands: c.values.int("bands"), layer: c.instance.layerRefs["source"]).map { min(max($0 * c.f("gain") / 100, 0), 1.5) }, style: c.f("style")) }, fills: true),
        fx("waveform", "Audio Waveform", .generate, "Oscilloscope line of the sound itself.", ["music", "oscilloscope", "sound"], [
            .choice("layout", "Layout", ["Line", "Circle", "Mirrored Circle"]), .point("start", "Start", 0.1, 0.5), .point("end", "End", 0.9, 0.5), .px("height", "Height", 200, 1...2000), .pct("width", "Line Width", 60, 2...600), .choice("side", "Flip", ["No", "Yes"]), .color("a", "Color", 0.4, 1, 0.75), .color("b", "Peak Color", 1, 1, 1), .px("radius", "Circle Radius", 200, 5...2000), .pct("round", "Smoothing", 0), .pct("glow", "Glow", 40)] + placed()
            + [.int("samples", "Points", 200, 16...800), .pct("gain", "Gain", 100, 0...1000), .layer("source", "Audio Layer")],
           .custom { c in
               let raw = c.host.waveform(at: c.compTime, count: c.values.int("samples"), layer: c.instance.layerRefs["source"]), reach = Int((c.f("round") / 100 * 12).rounded()), gain = c.f("gain") / 100
               return try levels(c, raw.indices.map { i in
                   let near = raw[max(i - reach, 0)...min(i + reach, raw.count - 1)]
                   return near.reduce(0, +) / Float(near.count) * gain
               }, style: 1)
           }, fills: true),
        fx("waves", "Radio Waves", .generate, "Rings, polygons or stars that travel outwards.", ["rings", "pulse", "sonar", "ripple"], [
            .int("sides", "Sides", 0, 0...12), .s("rate", "Waves per Second", 1.6, 0.05...20), .s("speed", "Expansion", 260, 0...4000, "px/s"), .s("life", "Lifespan", 2.4, 0.1...20, "s"), .px("width", "Width", 7, 0.5...200), .s("fadeIn", "Fade In", 0.1, 0...5, "s"), .s("fadeOut", "Fade Out", 1.2, 0...10, "s"), .angle("rotation", "Rotation"), .s("spin", "Spin", 0, -720...720, "°/s"), .point("center", "Center"), .color("color", "Color", 1, 1, 1), .pct("star", "Star Depth", 0)] + placed(), .kernel("fxRadioWaves"), fills: true),
        fx("beam", "Laser Beam", .generate, "Light beam that can travel from one point to another.", ["laser", "blaster", "line", "saber"], [
            .point("start", "Start", 0.1, 0.5), .point("end", "End", 0.9, 0.5), .pct("time", "Head Position", 50, help: "0 has not started, 100 has passed."), .pct("length", "Length", 100, 1...100), .px("startWidth", "Start Width", 14, 0...400), .px("endWidth", "End Width", 14, 0...400), .pct("soft", "Softness", 70), .color("inside", "Inside Color", 1, 1, 1), .color("outside", "Outside Color", 1, 0.15, 0.2)] + placed(1), .kernel("fxBeam"), fills: true),
        fx("shape", "Shape", .generate, "Circle, box, polygon or star, solid or outlined.", ["circle", "ring", "star", "polygon"], [
            .choice("shape", "Shape", ["Circle", "Square", "Polygon", "Star"]), .point("center", "Center"), .px("radius", "Radius", 220, 0...3000), .pct("ratio", "Width Ratio", 100, 1...1000), .px("line", "Outline Width", 0, 0...500, help: "0 fills the shape."), .px("feather", "Feather", 0, 0...500), .angle("rotation", "Rotation"), .int("sides", "Sides or Points", 5, 3...40), .color("color", "Color", 1, 1, 1)] + placed(), .kernel("fxShapeFill"), fills: true),
        fx("sunburst", "Sunburst", .generate, "Rotating rays from a center.", ["rays", "retro", "comic", "anime"], [
            .int("rays", "Rays", 16, 1...200), .pct("width", "Ray Width", 50), .s("spin", "Spin", 12, -720...720, "°/s"), .s("twist", "Twist", 0, -1080...1080, "°"), .pct("feather", "Feather", 0), .px("inner", "Inner Radius", 0, 0...2000), .point("center", "Center"), .color("a", "Ray Color", 1, 0.82, 0.3), .color("b", "Gap Color", 0.95, 0.5, 0.15), .pct("gap", "Gap Opacity", 100)] + placed(), .kernel("fxSunburst"), fills: true),
        fx("fire", "Fire", .generate, "Rising flames with sparks.", ["flame", "burn", "heat"], [
            .pct("height", "Height", 65, 1...200), .px("scale", "Scale", 130, 10...1500), .s("speed", "Speed", 1.2, 0...10), .pct("turbulence", "Turbulence", 70, 0...300), .color("core", "Core", 1, 0.93, 0.6), .color("mid", "Flame", 1, 0.45, 0.08), .color("tip", "Tips", 0.55, 0.05, 0.02), .pct("sparks", "Sparks", 50), .seed()] + placed(2), .kernel("fxFire"), fills: true),
        fx("snow", "Snow", .generate, "Falling flakes at several depths.", ["winter", "weather", "flakes"], [
            .pct("amount", "Amount", 45), .px("size", "Flake Size", 11, 1...150), .s("fall", "Fall Speed", 130, -2000...2000, "px/s"), .s("wind", "Wind", 25, -2000...2000, "px/s"), .px("sway", "Sway", 40, 0...400), .pct("depth", "Depth", 80), .pct("soft", "Softness", 60), .color("color", "Color", 1, 1, 1), .seed()] + placed(), .kernel("fxSnow"), fills: true),
        fx("rain", "Rain", .generate, "Fast streaks with splashes on the ground.", ["storm", "weather", "drops"], [
            .pct("amount", "Amount", 45), .px("length", "Streak Length", 90, 4...600), .px("width", "Streak Width", 2, 0.3...30), .s("speed", "Speed", 1500, 0...8000, "px/s"), .angle("angle", "Angle", 6), .pct("depth", "Depth", 75), .pct("splash", "Splashes", 40), .color("color", "Color", 0.78, 0.86, 0.95), .seed()] + placed(2), .kernel("fxRain"), fills: true),
        fx("fog", "Fog", .generate, "Slow rolling mist that can hug the ground.", ["mist", "smoke", "haze"], [
            .pct("density", "Density", 60, 0...200), .px("scale", "Scale", 420, 20...3000), .s("wind", "Wind", 30, -1000...1000, "px/s"), .s("evolve", "Evolution", 0.5, 0...10), .pct("height", "Height", 60), .color("color", "Color", 0.85, 0.88, 0.92), .seed()] + placed(), .kernel("fxFog"), fills: true),
        fx("dust", "Floating Dust", .generate, "Motes drifting in and out of focus.", ["particles", "motes", "ambient"], [
            .pct("amount", "Amount", 50), .px("size", "Size", 5, 0.5...80), .s("speed", "Speed", 1, 0...20), .pct("focus", "Depth of Field", 60, 0...300), .color("color", "Color", 1, 0.93, 0.8), .seed()] + placed(1), .kernel("fxDust"), fills: true),
        fx("speedlines", "Speed Lines", .generate, "Comic style lines rushing towards a point.", ["anime", "manga", "action", "focus lines"], [
            .int("lines", "Lines", 110, 4...600), .pct("length", "Length", 75), .pct("thickness", "Thickness", 55), .pct("clear", "Clear Area", 38), .s("rate", "Changes per Second", 12, 0...60), .pct("soft", "Softness", 20), .point("center", "Center"), .color("color", "Color", 1, 1, 1), .seed()] + placed(), .kernel("fxSpeedLines"), fills: true),
        fx("bokeh", "Bokeh Lights", .generate, "Drifting out of focus lights.", ["lights", "defocus", "background"], [
            .pct("amount", "Amount", 40), .px("size", "Size", 110, 5...900), .s("speed", "Speed", 1, 0...20), .pct("ring", "Edge Ring", 60, 0...300), .pct("vary", "Color Variation", 35), .color("color", "Color", 1, 0.72, 0.4), .int("sides", "Blades", 0, 0...10), .seed()] + placed(1), .kernel("fxBokeh"), fills: true),
        fx("confetti", "Confetti", .generate, "Tumbling paper pieces.", ["party", "celebration", "paper"], [
            .pct("amount", "Amount", 40), .px("size", "Size", 20, 2...200), .s("fall", "Fall Speed", 220, -3000...3000, "px/s"), .s("spin", "Tumble", 260, 0...2000, "°/s"), .px("sway", "Sway", 40, 0...400), .choice("mode", "Colors", ["Party Mix", "Single Color"]), .color("color", "Color", 1, 0.8, 0.3), .seed()] + placed(), .kernel("fxConfetti"), fills: true),
        fx("synthwave", "Retro Horizon", .generate, "Neon grid floor racing towards a striped sun.", ["80s", "synthwave", "outrun", "vaporwave"], [
            .pct("horizon", "Horizon", 58), .pct("spacing", "Grid Spacing", 100, 10...600), .s("speed", "Speed", 1.4, -20...20), .px("line", "Line Width", 2.4, 0.3...30), .pct("glow", "Glow", 60), .pct("sun", "Sun Size", 60), .color("lineColor", "Line Color", 0.95, 0.2, 0.85), .color("top", "Sky Top", 0.05, 0.02, 0.18), .color("bottom", "Sky Horizon", 0.5, 0.08, 0.45), .color("sunTop", "Sun Top", 1, 0.86, 0.3), .color("sunBottom", "Sun Bottom", 1, 0.2, 0.5)] + placed(), .kernel("fxSynthwave"), fills: true),
        fx("aurora", "Aurora", .generate, "Curtains of northern light.", ["northern lights", "sky", "magic"], [
            .pct("intensity", "Intensity", 60, 0...300), .pct("height", "Height", 45, 2...200), .s("speed", "Speed", 1, 0...20), .px("scale", "Scale", 320, 20...3000), .color("low", "Low Color", 0.25, 1, 0.55), .color("mid", "Middle Color", 0.15, 0.75, 0.85), .color("high", "High Color", 0.55, 0.2, 0.9), .seed()] + placed(1), .kernel("fxAurora"), fills: true),
    ]
}
