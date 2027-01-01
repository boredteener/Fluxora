import Foundation
import Metal
import FluxoraCore

private extension FXContext {
    /// Input picture `frames` away, or the current one where nothing exists there.
    func at(_ frames: Double) throws -> Surface { try inputAt(frames) ?? src }
    func blurred(_ id: String, _ factor: Float = 0.5) throws -> Surface { let s = px(id) * factor; return try gaussian(src, s, s) }

    /// Spreads time over the picture, showing `span` frames at once, chosen by a map.
    func timeSpread(span: Double, map: Surface, source: Float, angle: Float, invert: Float, contrast: Float) throws -> Surface {
        guard abs(span) >= 0.5 else { return src }
        let count = max(2, min(isFinal ? 24 : 10, Int(abs(span).rounded(.up)) + 1))
        var sum = src
        for i in 0..<count {
            sum = try run("fxTimeSlice", inputs: [sum, try at(-span * Double(i) / Double(count - 1)), map], params: [Float(i), Float(count), source, angle, invert, contrast])
            try pass.flush()
        }
        return sum
    }
}

extension EffectCatalog {
    static let time: [EffectProgram] = [
        fx("echo", "Echo", .time, "Repeats earlier or later moments of the layer.", ["trail", "ghost", "delay", "repeat"], [
            .int("count", "Echoes", 6, 1...30), .s("spacing", "Spacing", 2, -30...30, "frames"), .pct("decay", "Decay", 75), .choice("mode", "Mode", ["Behind", "In Front", "Add", "Brightest", "Screen", "Average"], 3)],
           .custom { c in
               let n = c.values.int("count"), k = c.f("decay") / 100, mode = c.values.int("mode"), step = c.values.d("spacing")
               if mode == 5 {
                   let total = (0...n).reduce(Float(0)) { $0 + powf(k, Float($1)) }
                   var s = try c.run("fxScaleColor", c.src, params: [1 / total])
                   for i in 1...n { s = try c.run("fxEchoStep", s, aux: try c.at(-step * Double(i)), params: [powf(k, Float(i)) / total, 5]); try c.pass.flush() }
                   return s
               }
               var s = c.src
               for i in 1...n { s = try c.run("fxEchoStep", s, aux: try c.at(-step * Double(i)), params: [powf(k, Float(i)), Float(mode)]); try c.pass.flush() }
               return s
           }, temporal: true),
        fx("posterize", "Posterize Time", .time, "Holds frames to imitate a lower frame rate, effects included.", ["stop motion", "low fps", "stutter", "choppy"], [.s("rate", "Frame Rate", 12, 1...60, "fps"), .pct("mix", "Blend Frames", 0)],
           .custom { c in
               let hold = c.fps / c.values.d("rate"), f = c.time * c.fps, start = (f / hold + 1e-4).rounded(.down) * hold
               let s = try c.at(start - f), m = c.f("mix") / 100
               return m <= 0 ? s : try c.mix(s, try c.at(start + hold - f), m * Float((f - start) / hold))
           }, temporal: true),
        fx("displace", "Time Displacement", .time, "Brightness of a layer decides which moment each pixel shows.", ["map", "delay"], [
            .layer("map", "Time Map"), .s("span", "Time Span", 14, -90...90, "frames"), .toggle("invert", "Invert", false), .pct("contrast", "Map Contrast", 100, 0...400)],
           .custom { c in try c.timeSpread(span: c.values.d("span"), map: try c.layerInput("map") ?? c.src, source: 0, angle: 0, invert: c.f("invert"), contrast: c.f("contrast")) }, temporal: true),
        fx("slitscan", "Slit Scan", .time, "Time runs across the frame, bending everything that moves.", ["scan", "stretch", "time warp"], [
            .s("span", "Time Span", 24, -120...120, "frames"), .choice("shape", "Shape", ["Straight", "Radial", "Clock"]), .angle("angle", "Direction", 90), .toggle("invert", "Reverse", false)],
           .custom { c in try c.timeSpread(span: c.values.d("span"), map: c.src, source: c.f("shape") + 1, angle: c.f("angle"), invert: c.f("invert"), contrast: 100) }, temporal: true),
        fx("difference", "Frame Difference", .time, "Shows only what changed since an earlier frame.", ["motion", "movement"], [
            .s("offset", "Compare With", -1, -60...60, "frames"), .pct("gain", "Gain", 300, 0...2000), .choice("mode", "Show", ["Difference", "Signed on Gray", "Moving Parts"]), .pct("threshold", "Threshold", 12)],
           .custom { c in try c.run("fxFrameDifference", c.src, aux: try c.at(c.values.d("offset")), params: [c.f("gain"), c.f("mode"), c.f("threshold")]) }, temporal: true),
        fx("trails", "Light Trails", .time, "Bright moving lights leave long exposure trails.", ["long exposure", "light painting", "streaks"], [
            .s("length", "Trail Length", 24, 1...90, "frames"), .pct("threshold", "Threshold", 60), .pct("fade", "Fade", 60), .pct("intensity", "Intensity", 100, 0...400), .color("tint", "Tint", 1, 0.6, 0.3), .pct("tintAmount", "Tint Amount", 0)],
           .custom { c in
               let length = c.values.d("length"), n = max(1, min(c.isFinal ? 40 : 14, Int(length.rounded(.up)))), fade = c.f("fade") / 100
               var s = c.src
               for i in 0...n {
                   let t = Float(i) / Float(n)
                   s = try c.run("fxTrailStep", s, aux: try c.at(-length * Double(t)), params: [powf(1 - t * 0.98, fade * 3), c.f("threshold"), i == 0 ? 1 : 0]); try c.pass.flush()
               }
               let k = c.values.color("tint")
               return try c.run("fxTrailMix", c.src, aux: s, params: [c.f("intensity"), k.x, k.y, k.z, 1, c.f("tintAmount")])
           }, temporal: true),
        fx("smear", "Motion Smear", .time, "Stretches moving parts along their path, like animation smear frames.", ["anime", "cartoon", "drag", "streak"], [
            .pct("length", "Length", 350, 0...2000), .pct("fade", "Fade", 40), .px("threshold", "Ignore Slower Than", 3, 0...60), .pct("streaks", "Uneven Streaks", 50)],
           .custom { c in try c.run("fxMotionSmear", c.src, aux: try c.host.opticalFlow(from: c.src, to: try c.at(-1), quality: c.isFinal ? 1 : 0, smoothness: 50, pass: c.pass)) }, temporal: true),
        fx("chroma", "RGB Delay", .time, "Shows red, green and blue from different moments.", ["color delay", "ghost", "rgb"], [
            .s("red", "Red", 0, -30...30, "frames"), .s("green", "Green", -2, -30...30, "frames"), .s("blue", "Blue", -4, -30...30, "frames")],
           .custom { c in try c.run("fxChromaDelay", inputs: [try c.at(c.values.d("red")), try c.at(c.values.d("green")), try c.at(c.values.d("blue"))]) }, temporal: true),
        fx("wide", "Frame Average", .time, "Blends neighbouring frames into one soft exposure.", ["wide time", "frame blend", "long exposure"], [.int("before", "Frames Before", 3, 0...20), .int("after", "Frames After", 3, 0...20)],
           .custom { c in
               let a = c.values.int("before"), b = c.values.int("after"), w = 1 / Float(a + b + 1)
               var s = try c.run("fxScaleColor", c.src, params: [w])
               for i in Array(-a..<0) + Array(stride(from: 1, through: b, by: 1)) { s = try c.run("fxEchoStep", s, aux: try c.at(Double(i)), params: [w, 5]); try c.pass.flush() }
               return s
           }, temporal: true),
        fx("stutter", "Stutter", .time, "Replays short pieces, in time with a beat.", ["repeat", "loop", "glitch", "scratch", "beat"], [
            .s("length", "Piece Length", 6, 1...120, "frames"), .int("repeats", "Repeats", 2, 1...12), .choice("mode", "Direction", ["Forward", "Back and Forth", "Backwards"])],
           .custom { c in
               let len = c.values.d("length"), reps = Double(c.values.int("repeats")), f = max(c.sinceIn, 0) * c.fps + 1e-4, piece = (f / (len * reps)).rounded(.down) * len * reps
               let inside = f - piece, loop = (inside / len).rounded(.down); var x = inside - loop * len
               if c.values.int("mode") == 2 || (c.values.int("mode") == 1 && Int(loop) % 2 == 1) { x = len - 1 - x }
               return try c.at((piece + max(x, 0) - f).rounded())
           }, temporal: true),
    ]

    static let matte: [EffectProgram] = [
        fx("chroma", "Chroma Key", .matte, "Removes a green, blue or any colored background, with spill cleanup.", ["green screen", "blue screen", "keylight", "ultra key"], [
            .color("key", "Key Color", 0.12, 0.72, 0.22), .pct("tolerance", "Tolerance", 38), .pct("soft", "Softness", 22), .pct("luma", "Brightness Influence", 10), .pct("spill", "Spill Removal", 90), .px("choke", "Shrink Edge", 0, -20...20), .px("feather", "Soften Edge", 0, 0...30)],
           .custom { c in
               var s = try c.run("fxChromaKey")
               if abs(c.f("choke")) > 0.01 || c.f("feather") > 0.01 { s = try c.run("fxChoke", s, aux: try c.distanceField(s, reach: abs(c.px("choke")) + c.px("feather") + 2), params: [-c.f("choke"), c.f("feather")]) }
               return s
           }),
        fx("luma", "Luma Key", .matte, "Keeps a range of brightness and makes the rest transparent.", ["brightness", "black background", "screen"], [
            .pct("low", "From", 25), .pct("high", "To", 100), .pct("lowSoft", "Dark Softness", 12), .pct("highSoft", "Bright Softness", 0), .toggle("invert", "Invert", false)], .kernel("fxLumaKey")),
        fx("difference", "Difference Matte", .matte, "Keeps only what differs from a clean background shot.", ["clean plate", "background"], [
            .layer("plate", "Clean Plate"), .pct("tolerance", "Tolerance", 10), .pct("soft", "Softness", 10), .px("blur", "Noise Smoothing", 2, 0...30)],
           .custom { c in
               guard let plate = try c.layerInput("plate") else { return c.src }
               let s = c.px("blur") / 2, matte = try c.run("fxDifferenceMatte", try c.gaussian(c.src, s, s), aux: try c.gaussian(plate, s, s), params: [c.f("tolerance"), c.f("soft")])
               return try c.run("fxSetMatte", c.src, aux: matte, params: [0, 0, 1])
           }),
        fx("range", "Color Range", .matte, "Selects by hue, saturation and brightness, to keep or remove.", ["hsv key", "select color"], [
            .angle("hue", "Hue", 120), .s("range", "Hue Range", 60, 0...360, "°"), .pct("satLow", "Saturation From", 25), .pct("satHigh", "Saturation To", 100), .pct("valLow", "Brightness From", 10), .pct("valHigh", "Brightness To", 100), .pct("soft", "Softness", 25), .toggle("keep", "Keep Selection", false)], .kernel("fxColorRange")),
        fx("spill", "Spill Suppressor", .matte, "Takes background color out of hair and edges.", ["despill", "green edges"], [.color("key", "Spill Color", 0.1, 0.8, 0.2), .pct("amount", "Amount", 100, 0...200), .toggle("keep", "Keep Brightness", true)], .kernel("fxSpill")),
        fx("choke", "Matte Choker", .matte, "Grows or shrinks the visible area by an exact distance.", ["erode", "expand", "edge"], [.px("grow", "Grow or Shrink", -3, -200...200), .px("soft", "Softness", 1, 0...100)],
           .custom { c in try c.run("fxChoke", c.src, aux: try c.distanceField(c.src, reach: abs(c.px("grow")) + c.px("soft") + 2)) }, margin: { max($0.d("grow"), 0) + $0.d("soft") + 2 }),
        fx("feather", "Feather Alpha", .matte, "Softens the outline only and leaves the picture sharp.", ["soft edge"], [.px("radius", "Radius", 16, 0...400), .pct("hard", "Hardness", 0), .toggle("inside", "Inside Only", true)],
           .custom { c in let s = c.px("radius") / 2; return try c.run("fxFeatherAlpha", c.src, aux: try c.gaussian(c.src, s, s, clampEdges: false)) }, margin: { $0.on("inside") ? 0 : $0.d("radius") * 1.5 }),
        fx("set", "Set Matte", .matte, "Uses a channel of another layer as transparency.", ["track matte", "alpha"], [
            .layer("source", "Matte Layer"), .choice("channel", "Channel", ["Alpha", "Brightness", "Red", "Green", "Blue"]), .toggle("invert", "Invert", false), .toggle("combine", "Keep Own Transparency", true)],
           .custom { c in try c.layerInput("source").map { try c.run("fxSetMatte", c.src, aux: $0) } ?? c.src }),
        fx("channel", "Channel to Alpha", .matte, "Turns brightness or a color channel into transparency.", ["extract", "unmult", "black to transparent"], [
            .choice("channel", "Channel", ["Brightness", "Red", "Green", "Blue", "Saturation", "Remove Black"], 5), .toggle("invert", "Invert", false), .toggle("white", "Fill White", false)], .kernel("fxChannelAlpha")),
        fx("invert", "Invert Alpha", .matte, "Swaps what is visible and what is not.", ["cutout", "hole"], [.color("color", "Fill Color", 0, 0, 0)], .kernel("fxInvertAlpha"), fills: true),
        fx("subject", "Subject Cutout", .matte, "Finds the person or main subject and separates it from the background, on the device.", ["roto", "rotoscope", "remove background", "ai", "person", "segmentation"], [
            .choice("kind", "Find", ["People", "Main Subject"]), .choice("quality", "Quality", ["Fast", "Balanced", "Best"], 1), .choice("mode", "Keep", ["Subject", "Background"]), .pct("contrast", "Edge Contrast", 40), .pct("grow", "Grow or Shrink", 0, -50...50), .px("feather", "Feather", 1, 0...60), .pct("clean", "Clean Edge Colors", 50)],
           .custom { c in
               guard var m = try c.host.subjectMask(c.src, kind: c.values.int("kind"), quality: c.values.int("quality"), key: "\(c.instance.id.uuidString)|\(Int((c.time * c.fps).rounded()))", pass: c.pass) else { return c.src }
               let s = c.px("feather") / 2 * Float(m.width) / Float(c.src.width)
               if s > 0.2 { m = try c.gaussian(m, s, s) }
               let cut = try c.run("fxApplyMask", c.src, aux: m, params: [c.f("mode"), 1 + c.f("contrast") / 12, c.f("grow") / 100])
               return c.f("clean") > 0 ? try c.run("fxDefringe", cut, params: [3, c.f("clean")]) : cut
           }),
        fx("defringe", "Defringe", .matte, "Replaces dirty edge colors with clean ones from inside the subject.", ["edge", "halo", "color decontaminate"], [.px("width", "Width", 4, 0.5...40), .pct("amount", "Amount", 100)], .kernel("fxDefringe")),
        fx("gradient", "Gradient Mask", .matte, "Fades the layer out along a line or circle.", ["fade", "linear mask", "radial mask"], [
            .choice("shape", "Shape", ["Linear", "Radial"]), .point("start", "Transparent At", 0.5, 1), .point("end", "Visible At", 0.5, 0.5), .toggle("invert", "Invert", false), .s("curve", "Curve", 1, 0.1...8)], .kernel("fxGradientMask")),
        fx("solid", "Solid Behind", .matte, "Puts a color behind the layer's transparent parts.", ["background", "solid composite"], [.color("color", "Color", 0, 0, 0), .pct("opacity", "Color Opacity", 100), .pct("source", "Layer Opacity", 100)], .kernel("fxSolidComposite"), fills: true),
    ]

    static let detail: [EffectProgram] = [
        fx("sharpen", "Sharpen", .detail, "Crisp edges at the finest scale, with a halo limiter.", ["crisp"], [.pct("amount", "Amount", 50, 0...400), .pct("limit", "Halo Limit", 40)], .kernel("fxSharpen")),
        fx("unsharp", "Unsharp Mask", .detail, "Sharpens at a chosen radius and leaves flat areas alone.", ["usm"], [.pct("amount", "Amount", 100, 0...600), .px("radius", "Radius", 3, 0.3...120), .pct("threshold", "Threshold", 2), .toggle("luma", "Brightness Only", true)],
           .custom { c in try c.run("fxUnsharp", c.src, aux: try c.blurred("radius")) }),
        fx("clarity", "Clarity", .detail, "Local contrast in the midtones.", ["structure", "punch", "local contrast"], [.pct("amount", "Amount", 60, -100...300), .pct("mid", "Midtone Focus", 70), .pct("sat", "Saturation", 0, -100...100), .px("radius", "Radius", 60, 5...400)],
           .custom { c in try c.run("fxClarity", c.src, aux: try c.blurred("radius")) }),
        fx("denoise", "Denoise", .detail, "Compares small patches to remove grain without smearing edges.", ["noise reduction", "nlm", "grain"], [.pct("luma", "Brightness Noise", 40), .pct("chroma", "Color Noise", 60), .px("search", "Search Size", 6, 3...30), .pct("detail", "Keep Detail", 15)], .kernel("fxDenoise")),
        fx("temporal", "Temporal Denoise", .detail, "Averages neighbouring frames along tracked motion, so detail stays.", ["noise reduction", "motion compensated"], [.pct("strength", "Strength", 45), .choice("quality", "Tracking Quality", ["Draft", "Standard", "High"], 1)],
           .custom { c in
               guard let a = try c.inputAt(-1), let b = try c.inputAt(1) else { return c.src }
               let q = c.values.int("quality"), fa = try c.host.opticalFlow(from: c.src, to: a, quality: q, smoothness: 60, pass: c.pass), fb = try c.host.opticalFlow(from: c.src, to: b, quality: q, smoothness: 60, pass: c.pass)
               return try c.run("fxTemporalDenoise", inputs: [c.src, a, b, fa, fb])
           }, temporal: true),
        fx("noise", "Add Noise", .detail, "Even digital noise, still or moving.", ["grain", "texture"], [
            .pct("amount", "Amount", 15, 0...200), .px("size", "Size", 1, 0.5...40), .pct("color", "Color", 0), .choice("type", "Distribution", ["Gaussian", "Uniform"]), .pct("bias", "Shadows to Highlights", 0, -100...100), .toggle("animate", "Animate", true), .seed()], .kernel("fxAddNoise")),
        fx("deband", "Deband", .detail, "Smooths visible steps in skies and gradients.", ["banding", "gradient"], [.px("range", "Range", 24, 2...120), .pct("threshold", "Threshold", 20), .pct("grain", "Grain", 25)], .kernel("fxDeband")),
        fx("dust", "Dust & Scratches", .detail, "Removes small specks and hot pixels only where they stand out.", ["repair", "restore", "dead pixel"], [.int("radius", "Radius", 2, 1...4), .pct("threshold", "Threshold", 12)],
           .custom { c in try c.run("fxDustMix", c.src, aux: try c.run("fxMedian", c.src, params: [c.f("radius"), 100])) }),
        fx("texture", "Texture", .detail, "Raises or lowers fine surface detail without touching noise or hard edges.", ["skin", "smooth", "detail"], [.pct("amount", "Amount", 80, -200...400), .px("size", "Detail Size", 5, 1...40)],
           .custom { c in try c.run("fxTextureBand", c.src, aux: try c.blurred("size", 1)) }),
        fx("highpass", "High Pass", .detail, "Isolates detail on gray, or overlays it back for controlled sharpening.", ["detail", "overlay"], [.px("radius", "Radius", 10, 0.3...300), .pct("contrast", "Contrast", 150, 0...800), .choice("mode", "Output", ["Detail on Gray", "Overlay on Picture"], 1), .pct("color", "Color", 0)],
           .custom { c in try c.run("fxHighPass", c.src, aux: try c.blurred("radius")) }),
        fx("dehaze", "Dehaze", .detail, "Estimates haze from the darkest channel and removes or adds it.", ["fog", "atmosphere", "clear"], [.pct("amount", "Amount", 45, -100...100), .color("haze", "Haze Color", 0.92, 0.95, 0.98), .pct("sat", "Saturation", 15, -100...200)],
           .custom { c in
               let w = max(16, c.src.width / 4), h = max(16, c.src.height / 4), dark = try c.run("fxDarkChannel", c.src, params: [0], size: (w, h))
               let s = max(2, Float(w) / 70)
               return try c.run("fxDehaze", c.src, aux: try c.gaussian(dark, s, s))
           }),
    ]

    static let utility: [EffectProgram] = [
        fx("transform", "Transform", .utility, "Moves, scales and rotates inside the effect stack, with its own motion blur.", ["position", "scale", "rotate", "second transform"], [
            .point("anchor", "Anchor"), .point("position", "Position"), .pct("scaleX", "Scale X", 100, -1000...1000), .pct("scaleY", "Scale Y", 100, -1000...1000), .angle("rotation", "Rotation"), .s("tiltX", "Tilt X", 0, -89...89, "°"), .s("tiltY", "Tilt Y", 0, -89...89, "°"), .pct("opacity", "Opacity", 100), .pct("blur", "Motion Blur", 0, 0...400), .choice("edges", "Edges", ["Transparent", "Mirror", "Repeat Pixels", "Wrap"])],
           .motion { c in MotionPlan(sample: { t in
               let v = c.valuesAt(t), a = SIMD2<Double>(c.values.point("anchor")), p = SIMD2<Double>(v.point("position"))
               func safe(_ x: Double) -> Double { abs(x) < 0.001 ? 0.001 : x }
               return WarpSample(offset: p - a, scale: SIMD2(safe(v.d("scaleX") / 100), safe(v.d("scaleY") / 100)), rotation: v.d("rotation"), tilt: SIMD2(v.d("tiltX"), v.d("tiltY")), opacity: v.d("opacity") / 100)
           }, shutter: c.values.d("blur") / 100, edges: EdgeFill(rawValue: c.values.int("edges")) ?? .transparent, pivot: SIMD2<Double>(c.values.point("anchor"))) }, fills: true),
        fx("crop", "Crop", .utility, "Trims each side, with optional feather or zoom to fill.", ["trim", "cut"], [.pct("left", "Left", 0), .pct("top", "Top", 0), .pct("right", "Right", 0), .pct("bottom", "Bottom", 0), .px("feather", "Feather", 0, 0...500), .toggle("fill", "Zoom to Fill", false)], .kernel("fxCrop")),
        fx("flip", "Flip", .utility, "Mirrors the whole layer.", ["mirror", "horizontal", "vertical"], [.toggle("x", "Horizontal", true), .toggle("y", "Vertical", false)], .kernel("fxFlip")),
        fx("offset", "Offset", .utility, "Slides the picture and wraps it around, for endless scrolling.", ["scroll", "wrap", "loop"], [.pct("x", "Shift X", 0, -2000...2000), .pct("y", "Shift Y", 0, -2000...2000), .pct("mix", "Blend with Original", 0), .px("seam", "Soften Seam", 0, 0...300)], .kernel("fxOffset")),
        fx("channels", "Set Channels", .utility, "Rebuilds red, green, blue and alpha from any channel.", ["swap", "shift channels"], [
            .choice("r", "Red From", channelNames, 0), .choice("g", "Green From", channelNames, 1), .choice("b", "Blue From", channelNames, 2), .choice("a", "Alpha From", channelNames, 3)], .kernel("fxSetChannels")),
        fx("corners", "Round Corners", .utility, "Rounded or smooth superellipse corners with an optional border.", ["radius", "rounded", "border"], [
            .px("radius", "Radius", 60, 0...2000), .pct("smooth", "Corner Smoothing", 40), .px("border", "Border", 0, 0...200), .color("color", "Border Color", 1, 1, 1), .choice("side", "Corners", ["All", "Top", "Bottom", "Left", "Right"]), .px("inset", "Inset", 0, 0...1000)], .kernel("fxRoundCorners")),
        fx("letterbox", "Letterbox", .utility, "Cinema bars at any ratio, ready to animate.", ["cinematic bars", "black bars", "aspect"], [
            .s("ratio", "Aspect Ratio", 2.39, 0.3...4), .pct("amount", "Amount", 100), .color("color", "Color", 0, 0, 0), .pct("opacity", "Opacity", 100), .pct("offset", "Offset", 0, -100...100), .px("feather", "Feather", 0, 0...200)], .kernel("fxLetterbox")),
        fx("guides", "Composition Guides", .utility, "Draws thirds, golden ratio, center, safe areas or diagonals.", ["thirds", "safe area", "grid", "overlay"], [
            .choice("kind", "Guide", ["Thirds", "Golden Ratio", "Center Mark", "Safe Areas", "Diagonals"]), .color("color", "Color", 1, 1, 1), .pct("opacity", "Opacity", 60), .px("line", "Line Width", 2, 0.5...40)], .kernel("fxGuides"), fills: true),
        fx("alphalevels", "Alpha Levels", .utility, "Levels for transparency.", ["matte", "opacity"], [.pct("black", "Transparent Below", 0), .pct("white", "Solid Above", 100), .s("gamma", "Gamma", 1, 0.1...8), .pct("opacity", "Opacity", 100)], .kernel("fxAlphaLevels")),
        fx("slider", "Slider Control", .utility, "A number that expressions on other properties can read.", ["expression", "control"], [.s("value", "Slider", 0, -10000...10000)], .control),
        fx("anglecontrol", "Angle Control", .utility, "An angle that expressions can read.", ["expression", "control"], [.angle("value", "Angle")], .control),
        fx("pointcontrol", "Point Control", .utility, "A position that expressions can read.", ["expression", "control"], [.point("value", "Point")], .control),
        fx("colorcontrol", "Color Control", .utility, "A color that expressions can read.", ["expression", "control"], [.color("value", "Color", 1, 0.2, 0.2)], .control),
        fx("checkbox", "Checkbox Control", .utility, "A switch that expressions can read.", ["expression", "control"], [.toggle("value", "Checkbox", false)], .control),
    ]

    private static let channelNames = ["Red", "Green", "Blue", "Alpha", "Brightness", "Hue", "Saturation", "Full On", "Full Off"]
}
