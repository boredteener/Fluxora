import Foundation
import Metal
import simd
import FluxoraCore

/// Smooth tone curve through points, without overshoot between them.
public struct ToneCurve {
    private let x: [Double], y: [Double], m: [Double]

    /// Flat list of x, y pairs.
    public init(_ flat: [Double]) {
        var pts = stride(from: 0, to: flat.count - 1, by: 2).map { (flat[$0], flat[$0 + 1]) }.sorted { $0.0 < $1.0 }
        if pts.isEmpty { pts = [(0, 0), (1, 1)] }
        var unique: [(Double, Double)] = []
        for p in pts { if let l = unique.last, p.0 - l.0 < 1e-4 { unique[unique.count - 1] = p } else { unique.append(p) } }
        x = unique.map(\.0); y = unique.map(\.1)
        let n = x.count
        guard n > 1 else { m = [0]; return }
        let d = (0..<(n - 1)).map { [y] i in (y[i + 1] - y[i]) / (unique[i + 1].0 - unique[i].0) }
        var t = [d[0]] + (1..<max(n - 1, 1)).filter { $0 < n - 1 }.map { d[$0 - 1] * d[$0] <= 0 ? 0 : (d[$0 - 1] + d[$0]) / 2 } + [d[n - 2]]
        for i in 0..<(n - 1) {
            if d[i] == 0 { t[i] = 0; t[i + 1] = 0; continue }
            let a = t[i] / d[i], b = t[i + 1] / d[i], s = a * a + b * b
            if s > 9 { let k = 3 / s.squareRoot(); t[i] = k * a * d[i]; t[i + 1] = k * b * d[i] }
        }
        m = t
    }

    public func value(_ v: Double) -> Double {
        guard x.count > 1, v > x[0] else { return y[0] }
        guard v < x[x.count - 1] else { return y[y.count - 1] }
        let i = (x.firstIndex { $0 > v } ?? 1) - 1, h = x[i + 1] - x[i], t = (v - x[i]) / h, t2 = t * t, t3 = t2 * t
        return (2 * t3 - 3 * t2 + 1) * y[i] + (t3 - 2 * t2 + t) * h * m[i] + (-2 * t3 + 3 * t2) * y[i + 1] + (t3 - t2) * h * m[i + 1]
    }
}

extension FXContext {
    /// Uploads a one line lookup texture.
    func table(_ values: [SIMD4<Float>]) throws -> Surface {
        let half = values.map { SIMD4<Float16>($0) }
        let out = try pass.surface(values.count, 1)
        guard let b = pass.gpu.device.makeBuffer(bytes: half, length: half.count * 8, options: .storageModeShared) else { throw RenderError.outOfMemory }
        pass.blit { $0.copy(from: b, sourceOffset: 0, sourceBytesPerRow: half.count * 8, sourceBytesPerImage: half.count * 8, sourceSize: MTLSize(width: values.count, height: 1, depth: 1),
                            to: out.texture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)) }
        return out
    }

    func curve(_ id: String) -> ToneCurve { ToneCurve(host.curveValue(self, id)) }
}

extension EffectHost {
    /// Curve parameters are lists of points, so they travel outside the packed values.
    func curveValue(_ c: FXContext, _ id: String) -> [Double] { c.instance.params[id]?.value(at: c.time) ?? [0, 0, 1, 1] }
}

private let bands = ["Red", "Orange", "Yellow", "Green", "Aqua", "Blue", "Purple", "Magenta"]
private func amount(_ v: Double = 100) -> ParamSpec { .pct("amount", "Amount", v) }

// Repeated controls are built step by step, because the compiler gives up on them inside one large literal.
private let bandParams: [ParamSpec] = {
    var out: [ParamSpec] = []
    for (i, n) in bands.enumerated() {
        out.append(.s("h\(i)", n + " Hue", i == 5 ? -30 : 0, -100...100))
        out.append(.s("s\(i)", n + " Saturation", i == 1 ? 25 : 0, -100...100))
        out.append(.s("l\(i)", n + " Lightness", 0, -100...100))
    }
    return out
}()
private let balanceParams: [ParamSpec] = {
    var out: [ParamSpec] = []
    for (k, n) in [("s", "Shadow"), ("m", "Midtone"), ("h", "Highlight")] {
        out.append(.s(k + "r", n + " Red", k == "h" ? 15 : 0, -100...100))
        out.append(.s(k + "g", n + " Green", 0, -100...100))
        out.append(.s(k + "b", n + " Blue", k == "s" ? 20 : 0, -100...100))
    }
    out.append(.toggle("keep", "Keep Brightness", true))
    return out
}()
private let mixerParams: [ParamSpec] = {
    var out: [ParamSpec] = []
    for (k, n) in [("r", "Red"), ("g", "Green"), ("b", "Blue")] {
        out.append(.pct(k + "r", n + " from Red", k == "b" ? 100 : 0, -200...200))
        out.append(.pct(k + "g", n + " from Green", k == "g" ? 100 : 0, -200...200))
        out.append(.pct(k + "b", n + " from Blue", k == "r" ? 100 : 0, -200...200))
        out.append(.pct(k + "c", n + " Constant", 0, -100...100))
    }
    out.append(.toggle("mono", "Monochrome", false))
    return out
}()

extension EffectCatalog {
    static let color: [EffectProgram] = [
        fx("exposure", "Exposure", .color, "Brightens in photographic stops.", ["brightness", "gain"], [
            .s("stops", "Exposure", 0.7, -10...10, "EV"), .pct("offset", "Offset", 0, -50...50), .s("gamma", "Gamma", 1, 0.1...5)], .kernel("fxExposure")),
        fx("contrast", "Brightness & Contrast", .color, "Simple brightness and contrast around an adjustable middle.", [], [
            .pct("brightness", "Brightness", 0, -100...100), .pct("contrast", "Contrast", 20, -100...100), .pct("pivot", "Middle", 50)], .kernel("fxBrightnessContrast")),
        fx("levels", "Levels", .color, "Sets black point, white point and gamma.", ["histogram"], [
            .choice("channel", "Channel", ["RGB", "Red", "Green", "Blue"]), .s("inBlack", "Input Black", 12, 0...255), .s("inWhite", "Input White", 240, 0...255), .s("gamma", "Gamma", 1.1, 0.1...10), .s("outBlack", "Output Black", 0, 0...255), .s("outWhite", "Output White", 255, 0...255)], .kernel("fxLevels")),
        fx("curves", "Curves", .color, "Free tone curves for the picture and for each color channel.", ["rgb curves", "tone"], [
            .curve("master", "RGB"), .curve("red", "Red"), .curve("green", "Green"), .curve("blue", "Blue"), .pct("mix", "Amount", 100)],
           .custom { c in
               let m = c.curve("master"), r = c.curve("red"), g = c.curve("green"), b = c.curve("blue")
               let t = try c.table((0..<1024).map { i in let v = m.value(Double(i) / 1023); return SIMD4(Float(r.value(v)), Float(g.value(v)), Float(b.value(v)), 1) })
               return try c.run("fxCurves", c.src, aux: t)
           }),
        fx("saturation", "Saturation & Vibrance", .color, "Vibrance lifts dull colors and protects skin; saturation changes everything.", [], [
            .pct("saturation", "Saturation", 100, 0...300), .pct("vibrance", "Vibrance", 40, -100...200), .pct("skin", "Protect Skin", 60)], .kernel("fxSaturation")),
        fx("hue", "Hue/Saturation", .color, "Rotates every hue and changes saturation and lightness.", ["hsl"], [
            .angle("hue", "Hue", 40), .pct("saturation", "Saturation", 0, -100...100), .pct("lightness", "Lightness", 0, -100...100)], .kernel("fxHueSaturation")),
        fx("bands", "HSL Mixer", .color, "Hue, saturation and lightness for eight color ranges.", ["hue vs hue", "color mixer"],
           bandParams, .kernel("fxHSLBands")),
        fx("secondary", "Color Range Correction", .color, "Picks one color and grades only that.", ["secondary", "colorista", "qualifier", "skin"], [
            .color("key", "Target Color", 0.85, 0.55, 0.4), .pct("range", "Range", 8), .pct("soft", "Softness", 10), .angle("hue", "Hue", 0), .pct("saturation", "Saturation", 30, -100...200), .pct("lightness", "Brightness", 0, -100...100), .toggle("mask", "Show Selection", false)], .kernel("fxSecondary")),
        fx("balance", "Color Balance", .color, "Pushes shadows, midtones and highlights towards any color.", [],
           balanceParams, .kernel("fxColorBalance")),
        fx("wheels", "Color Wheels", .color, "Lift, gamma, gain and offset wheels with contrast and saturation.", ["primary", "lift gamma gain", "colorista"], [
            .wheel("lift", "Lift"), .wheel("gamma", "Gamma"), .wheel("gain", "Gain"), .wheel("offset", "Offset"), .pct("contrast", "Contrast", 0, -100...200), .pct("pivot", "Contrast Pivot", 43), .pct("saturation", "Saturation", 110, 0...300)], .kernel("fxColorWheels")),
        fx("white", "White Balance", .color, "Corrects or changes the color of the light.", ["temperature", "tint", "warm", "cool"], [
            .s("temperature", "Temperature", 30, -100...100), .s("tint", "Tint", 0, -100...100), .toggle("keep", "Keep Brightness", true)], .kernel("fxWhiteBalance")),
        fx("mixer", "Channel Mixer", .color, "Builds each channel from the other channels.", ["swap"],
           mixerParams, .kernel("fxChannelMixer")),
        fx("bw", "Black & White", .color, "Monochrome with control over how bright each color becomes.", ["monochrome", "grayscale"], [
            .pct("reds", "Reds", 40, -200...300), .pct("yellows", "Yellows", 60, -200...300), .pct("greens", "Greens", 40, -200...300), .pct("cyans", "Cyans", 60, -200...300), .pct("blues", "Blues", 20, -200...300), .pct("magentas", "Magentas", 80, -200...300), .toggle("tinted", "Tint", false), .color("tint", "Tint Color", 0.62, 0.52, 0.4)], .kernel("fxBlackWhite")),
        fx("tint", "Tint", .color, "Maps black and white to two colors.", ["duotone"], [.color("black", "Map Black To", 0.08, 0.05, 0.25), .color("white", "Map White To", 1, 0.85, 0.6), amount()], .kernel("fxTint")),
        fx("tritone", "Tritone", .color, "Maps shadows, midtones and highlights to three colors.", [], [.color("shadows", "Shadows", 0.05, 0.02, 0.1), .color("mids", "Midtones", 0.75, 0.25, 0.3), .color("highs", "Highlights", 1, 0.95, 0.8), amount()], .kernel("fxTritone")),
        fx("gradientmap", "Gradient Map", .color, "Recolors the picture along a four color ramp.", ["colorama", "recolor"], [
            .color("c1", "Color 1", 0.03, 0.02, 0.18), .color("c2", "Color 2", 0.55, 0.08, 0.5), .color("c3", "Color 3", 1, 0.45, 0.2), .color("c4", "Color 4", 1, 0.95, 0.7), .pct("contrast", "Contrast", 0, -100...300), .toggle("smooth", "Smooth Steps", false), amount()], .kernel("fxGradientMap")),
        fx("photo", "Photo Filter", .color, "Colored glass in front of the lens.", ["warming", "cooling", "gel"], [.color("color", "Filter Color", 0.93, 0.54, 0), .pct("density", "Density", 35), .toggle("keep", "Keep Brightness", true)], .kernel("fxPhotoFilter")),
        fx("invert", "Invert", .color, "Negative of the picture, one channel, lightness or hue.", ["negative"], [.choice("channel", "Channel", ["RGB", "Red", "Green", "Blue", "Lightness", "Hue"]), amount()], .kernel("fxInvert")),
        fx("shadows", "Shadows & Highlights", .color, "Opens dark areas and recovers bright ones, following local detail.", ["recover", "fill light"], [
            .pct("shadows", "Shadows", 45, -100...150), .pct("highlights", "Highlights", 25, -100...150), .pct("mid", "Midtone Contrast", 0, -100...100), .pct("color", "Color Boost", 20, -100...100), .px("radius", "Radius", 40, 1...200)],
           .custom { c in let s = c.px("radius") / 2; return try c.run("fxShadowHighlight", c.src, aux: try c.gaussian(c.src, s, s)) }),
        fx("selective", "Selective Color", .color, "Adds or removes ink in one color family.", ["cmyk"], [
            .choice("range", "Colors", ["Reds", "Yellows", "Greens", "Cyans", "Blues", "Magentas", "Whites", "Neutrals", "Blacks"]), .pct("c", "Cyan", -40, -100...100), .pct("m", "Magenta", 20, -100...100), .pct("y", "Yellow", 0, -100...100), .pct("k", "Black", 0, -100...100), .toggle("relative", "Relative", false)], .kernel("fxSelectiveColor")),
        fx("leave", "Leave Color", .color, "Keeps one color and removes the rest.", ["color splash", "isolate"], [.color("key", "Color to Keep", 0.9, 0.15, 0.12), .pct("range", "Range", 12), .pct("soft", "Softness", 10), amount(), .pct("rest", "Rest Brightness", 100, 0...200)], .kernel("fxLeaveColor")),
        fx("change", "Change Color", .color, "Swaps one color for another and keeps the shading.", ["replace"], [.color("from", "From", 0.9, 0.15, 0.12), .color("to", "To", 0.1, 0.45, 0.95), .pct("range", "Range", 12), .pct("soft", "Softness", 10), .toggle("shade", "Keep Shading", true)], .kernel("fxChangeColor")),
        fx("colorize", "Colorize", .color, "One hue for the whole picture.", ["monotone"], [.angle("hue", "Hue", 210), .pct("saturation", "Saturation", 45), .pct("lightness", "Lightness", 0, -100...100), amount()], .kernel("fxColorize")),
        fx("toneeq", "Tone Equalizer", .color, "Raises or lowers five brightness zones like an audio equalizer.", ["zones", "dynamic range"], [
            .pct("blacks", "Blacks", 0, -100...100), .pct("shadows", "Shadows", 30, -100...100), .pct("mids", "Midtones", 0, -100...100), .pct("highs", "Highlights", -25, -100...100), .pct("whites", "Whites", 0, -100...100)], .kernel("fxToneEqualizer")),
        fx("log", "Log to Display", .color, "Converts flat log footage to normal contrast.", ["slog", "vlog", "logc", "apple log", "rec709"], [.choice("curve", "Camera Log", ["S-Log3", "V-Log", "LogC3", "C-Log3", "Apple Log"], 4), .s("stops", "Exposure", 0, -6...6, "EV"), .pct("saturation", "Saturation", 130, 0...300)], .kernel("fxLogConvert")),
        fx("lut", "LUT", .color, "Applies an imported .cube lookup table.", ["cube", "lookup"], [ParamSpec("file", "LUT File", .lut, []), amount()],
           .custom { c in
               guard let id = c.instance.assetRefs["file"], let t = try c.host.lookupTable(id) else { return c.src }
               let out = try c.pass.surface(like: c.src)
               var a = c.f("amount") / 100
               try c.pass.dispatch("fxLUT", [c.src.texture, t], to: out.texture, uniforms: [(withUnsafePointer(to: &a) { UnsafeRawPointer($0) }, 4)])
               return out
           }),
        fx("match", "Color Match", .color, "Gives this layer the color balance and contrast of another one.", ["shot match"], [.layer("reference", "Reference Layer"), amount(), .toggle("keep", "Keep Brightness", false)],
           .custom { c in
               guard let ref = try c.layerInput("reference") else { return c.src }
               func small(_ s: Surface) throws -> Surface { var s = s; while max(s.width, s.height) > 96 { s = try c.half(s) }; return s }
               let moments = try c.run("fxMoments", try small(c.src), aux: try small(ref), params: [0], size: (4, 1))
               return try c.run("fxColorMatch", c.src, aux: moments)
           }),
        fx("legal", "Video Limiter", .color, "Rolls off levels and saturation that would clip on air.", ["broadcast safe"], [.pct("low", "Minimum", 0, 0...30), .pct("high", "Maximum", 95, 50...110), .pct("saturation", "Saturation Limit", 60)], .kernel("fxLegalRange")),
    ]

    static let grade: [EffectProgram] = [
        fx("film", "Film Stock", .grade, "Print and negative looks built from dye crosstalk and per layer curves.", ["emulation", "looks", "kodak", "fuji", "cinematic"], [
            .choice("stock", "Stock", ["Cinema Print", "Portrait Negative", "Vivid Slide", "Cool Daylight", "Tungsten Night", "Silver Mono"]), amount(), .pct("fade", "Fade", 0), .pct("warmth", "Warmth", 0, -100...100), .pct("contrast", "Contrast", 0, -50...100)], .kernel("fxFilmStock")),
        fx("bleach", "Bleach Bypass", .grade, "Harsh, silvery contrast with muted color.", ["silver", "war"], [amount(80), .pct("contrast", "Contrast", 10, 0...100)], .kernel("fxBleachBypass")),
        fx("tealorange", "Teal & Orange", .grade, "Warm skin against cool surroundings.", ["blockbuster", "cinematic"], [amount(75), .pct("balance", "Balance", 0, -100...100), .pct("skin", "Protect Skin", 80)], .kernel("fxTealOrange")),
        fx("cross", "Cross Process", .grade, "Film developed in the wrong chemicals.", ["xpro"], [amount(85), .choice("type", "Chemistry", ["Slide in Negative", "Negative in Slide"])], .kernel("fxCrossProcess")),
        fx("night", "Day for Night", .grade, "Turns daylight into moonlight.", ["moon", "dark"], [amount(), .pct("moon", "Moonlight", 70), .pct("lights", "Keep Bright Lights", 35)], .kernel("fxDayForNight")),
        fx("vintage", "Faded Vintage", .grade, "Lifted blacks and gentle color, like an old print.", ["retro", "matte"], [amount(), .pct("fade", "Fade", 60), .pct("warmth", "Warmth", 55), .color("tint", "Shadow Tint", 0.35, 0.3, 0.75)], .kernel("fxVintageFade")),
        fx("technicolor", "Technicolor", .grade, "Two and three strip color processes from early cinema.", ["classic", "saturated"], [.choice("process", "Process", ["Two Strip", "Three Strip"], 1), amount()], .kernel("fxTechnicolor")),
        fx("infrared", "Infrared", .grade, "Turns foliage pink or white and darkens skies.", ["aerochrome", "false color"], [amount(), .color("foliage", "Foliage Color", 1, 0.25, 0.42), .pct("sky", "Darken Sky", 60)], .kernel("fxInfrared")),
        fx("vignette", "Vignette", .grade, "Darkens, lightens or tints the edges.", ["corners"], [
            .pct("amount", "Amount", 60, -100...100), .pct("size", "Size", 85, 10...200), .pct("round", "Roundness", 0), .pct("feather", "Feather", 55, 1...100), .point("center", "Center"), .color("color", "Color", 0, 0, 0), .pct("highlights", "Protect Highlights", 0)], .kernel("fxVignette")),
        fx("grain", "Film Grain", .grade, "Natural grain that changes with brightness.", ["noise", "iso", "texture"], [
            .pct("amount", "Amount", 45, 0...300), .px("size", "Size", 1.8, 0.5...12), .pct("color", "Color", 30), .pct("shadows", "Shadows", 100, 0...200), .pct("highs", "Highlights", 60, 0...200), .seed()], .kernel("fxFilmGrain")),
        fx("split", "Split Toning", .grade, "One color for shadows, another for highlights.", [], [.color("shadow", "Shadows", 0.1, 0.35, 0.55), .color("high", "Highlights", 1, 0.75, 0.4), .pct("balance", "Balance", 0, -100...100), .pct("amount", "Amount", 45, 0...200)], .kernel("fxSplitTone")),
        fx("filmic", "Filmic Contrast", .grade, "Contrast with a soft toe and shoulder, so nothing clips.", ["s curve", "punch"], [.pct("contrast", "Contrast", 25, -40...100), .pct("pivot", "Pivot", 42, 10...80), .pct("toe", "Lift Shadows", 15), .pct("shoulder", "Soften Highlights", 20), .pct("saturation", "Saturation", 100, 0...200)], .kernel("fxFilmicContrast")),
        fx("sepia", "Aged Sepia", .grade, "Brown toned photograph with uneven aging.", ["old", "antique"], [amount(), .pct("age", "Aging", 45), .seed()], .kernel("fxSepia")),
        fx("nightvision", "Night Vision", .grade, "Green image intensifier with noise and tube edges.", ["military", "goggles"], [.pct("gain", "Gain", 60, 0...300), .pct("noise", "Noise", 45), .pct("lines", "Lines", 40), .pct("tube", "Tube Edges", 80)], .kernel("fxNightVision")),
        fx("thermal", "Thermal Camera", .grade, "False color heat image.", ["predator", "infrared"], [.choice("palette", "Palette", ["Iron", "Rainbow", "Black Hot"]), .pct("contrast", "Contrast", 20, -50...200), .s("offset", "Offset", 0, -100...100)], .kernel("fxThermal")),
        fx("pastel", "Soft Pastel", .grade, "Light, milky colors.", ["dreamy", "kawaii"], [amount(85), .pct("brightness", "Lift", 40)], .kernel("fxPastel")),
        fx("noir", "Noir", .grade, "Deep black and white as if shot through a red filter.", ["dramatic", "monochrome"], [.pct("filter", "Red Filter", 55), .pct("contrast", "Contrast", 35), .pct("crush", "Crush Blacks", 20)], .kernel("fxNoir")),
        fx("hdr", "Detail Tone Map", .grade, "Evens out light and brings up local detail.", ["hdr", "clarity", "gritty"], [.pct("strength", "Compression", 55), .pct("detail", "Detail", 60, 0...200), .pct("saturation", "Saturation", 105, 0...200), .px("radius", "Radius", 45, 4...200)],
           .custom { c in let s = c.px("radius") / 2; return try c.run("fxLocalTone", c.src, aux: try c.gaussian(c.src, s, s)) }),
        fx("lomo", "Toy Camera", .grade, "Punchy color with heavy dark corners.", ["lomo", "holga"], [amount(90), .pct("vignette", "Vignette", 80)], .kernel("fxLomo")),
        fx("golden", "Golden Hour", .grade, "Low, warm sun with a glow from its direction.", ["sunset", "warm"], [amount(80), .point("sun", "Sun Position", 0.8, 0.3), .pct("glow", "Glow", 35, 0...150)], .kernel("fxGoldenHour")),
        fx("cyber", "Neon City", .grade, "Pushes everything towards magenta and cyan.", ["cyberpunk", "synthwave"], [amount(85), .s("balance", "Balance", 0, -100...100)], .kernel("fxCyberpunk")),
        fx("winter", "Winter", .grade, "Cold, pale light with frosted highlights.", ["cold", "snow", "blue"], [amount(85), .pct("frost", "Frost", 55)], .kernel("fxWinter")),
        fx("palette", "Limited Palette", .grade, "Snaps every hue to a few evenly spaced colors.", ["color crush", "posterize hue"], [.int("hues", "Hues", 5, 2...16), .pct("saturation", "Saturation", 120, 0...300), .pct("soft", "Softness", 25), .angle("shift", "Palette Shift")], .kernel("fxHueQuantize")),
    ]
}
