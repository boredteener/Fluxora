import Foundation
import Metal
import FluxoraCore

extension FXContext {
    /// A kernel with any number of inputs, followed by the output.
    func run(_ name: String, inputs: [Surface], params: [Float]? = nil, size: (Int, Int)? = nil, format: MTLPixelFormat = .rgba16Float) throws -> Surface {
        let out = try pass.surface(size?.0 ?? inputs[0].width, size?.1 ?? inputs[0].height, format)
        var u = uniforms(out.width, out.height), p = params ?? values.packed
        if p.isEmpty { p = [0] }
        try p.withUnsafeBytes { raw in
            try withUnsafeBytes(of: &u) { ub in
                try pass.dispatch(name, inputs.map(\.texture), to: out.texture, uniforms: [(ub.baseAddress!, ub.count), (raw.baseAddress!, raw.count)])
            }
        }
        try pass.flushIfNeeded()
        return out
    }
}

extension EffectCatalog {
    static let glitch: [EffectProgram] = [
        fx("split", "RGB Split", .glitch, "Separates red, green and blue.", ["chromatic aberration", "color split", "anaglyph"], [
            .px("amount", "Amount", 14, 0...400), .angle("angle", "Angle"), .choice("mode", "Mode", ["Straight", "From Center", "Triangle"]), .pct("soft", "Smear", 0)], .kernel("fxRGBSplit"), margin: { $0.d("amount") }),
        fx("digital", "Digital Glitch", .glitch, "Bursts of displaced blocks, torn lines and wrong colors.", ["corrupt", "broken"], [
            .pct("strength", "Strength", 60), .px("block", "Block Size", 42, 4...300), .s("rate", "Bursts per Second", 2, 0...20, help: "0 keeps the glitch on all the time."), .pct("color", "Color Corruption", 60), .seed(), .s("speed", "Refresh Rate", 15, 1...60, "fps")], .kernel("fxDigitalGlitch")),
        fx("vhs", "VHS Tape", .glitch, "Color bleed, tape noise, tracking errors and head switching.", ["retro", "80s", "90s", "camcorder", "analog"], [
            .px("bleed", "Color Bleed", 16, 0...100), .px("jitter", "Line Jitter", 3, 0...60), .pct("noise", "Tape Noise", 45), .pct("tracking", "Tracking Errors", 50), .pct("ringing", "Edge Ringing", 50), .pct("sat", "Saturation", 105, 0...200), .seed()], .kernel("fxVHS")),
        fx("crt", "CRT Screen", .glitch, "Curved tube with phosphor mask, beam scanlines and glow.", ["monitor", "tv", "arcade", "tube"], [
            .pct("curve", "Curvature", 40), .choice("mask", "Phosphor Mask", ["Aperture Grille", "Shadow Mask", "Slot Mask"]), .px("maskSize", "Mask Size", 6, 1...40), .pct("maskAmount", "Mask Strength", 45), .px("lines", "Line Spacing", 5, 1...40), .pct("lineAmount", "Scanline Strength", 60), .pct("glow", "Glow", 35), .pct("corner", "Corner Darkening", 45), .s("bright", "Brightness", 25, -100...100)],
           .custom { c in let s = 9 * c.scale; return try c.run("fxCRT", c.src, aux: try c.gaussian(c.src, s, s)) }),
        fx("scanlines", "Scanlines", .glitch, "Evenly spaced lines at any angle.", ["lines", "monitor"], [
            .px("spacing", "Spacing", 6, 1...200), .pct("thickness", "Thickness", 50), .pct("dark", "Opacity", 45), .angle("angle", "Angle"), .s("scroll", "Scroll", 0, -1000...1000, "px/s"), .pct("soft", "Softness", 20), .color("color", "Color", 0, 0, 0)], .kernel("fxScanlines")),
        fx("badtv", "Bad TV", .glitch, "Bends the picture like a weak antenna signal.", ["signal", "distortion", "antenna"], [
            .pct("thick", "Large Bend", 45, 0...300), .pct("fine", "Fine Bend", 40, 0...300), .s("speed", "Speed", 1.5, 0...10), .s("roll", "Vertical Roll", 0, -5...5, "/s"), .pct("static", "Static", 25), .seed()], .kernel("fxBadTV")),
        fx("datamosh", "Datamosh", .glitch, "Drops key frames so old pixels are dragged along by new motion.", ["mosh", "compression", "melt", "p-frame"], [
            .int("length", "Frames per Mosh", 24, 2...120), .px("block", "Block Size", 20, 4...120), .pct("drag", "Motion Drag", 100, 0...400), .pct("refresh", "Block Refresh", 8), .seed(), .toggle("moving", "Moving Parts Only", false)],
           .custom { c in
               let n = c.values.int("length"), back = Int((c.sinceIn * c.fps).rounded()) % n
               guard back > 0, let held = try c.inputAt(Double(-back)) else { return c.src }
               let flow = try c.host.opticalFlow(from: c.src, to: held, quality: c.isFinal ? 1 : 0, smoothness: 40, pass: c.pass)
               return try c.run("fxDatamosh", inputs: [held, flow, c.src], params: Array(c.values.packed.dropFirst()))
           }, temporal: true),
        fx("film", "Film Damage", .glitch, "Scratches, dust, hairs and gate weave of worn film.", ["old film", "dust", "scratches", "grindhouse"], [
            .pct("scratch", "Scratches", 45), .pct("dust", "Dust", 45), .pct("hair", "Hairs", 30), .pct("flicker", "Flicker", 30), .px("weave", "Gate Weave", 4, 0...60), .seed(), .pct("fade", "Color Fade", 30)], .kernel("fxFilmDamage")),
        fx("static", "TV Static", .glitch, "Broadcast snow over the picture.", ["snow", "noise", "no signal"], [
            .pct("amount", "Amount", 45), .px("size", "Grain Size", 3, 0.5...40), .pct("color", "Color Noise", 0), .pct("bars", "Rolling Bars", 40), .seed()], .kernel("fxStatic")),
        fx("bitcrush", "Bit Crush", .glitch, "Cuts color depth and shuffles the raw bits.", ["8 bit", "low bit", "quantize"], [
            .int("bits", "Bits per Channel", 2, 1...8), .px("pixel", "Pixel Size", 1, 1...80), .int("shift", "Bit Shift", 0, 0...7), .int("mask", "Bit Flip Mask", 0, 0...255)], .kernel("fxBitCrush")),
        fx("interlace", "Interlace", .glitch, "Weaves in lines from a different moment, like old broadcast video.", ["comb", "fields"], [
            .px("line", "Line Height", 3, 1...60), .px("offset", "Field Offset", 0, -200...200), .pct("soften", "Deinterlace", 0), .pct("dark", "Dim Second Field", 0), .int("delay", "Field Delay", 1, 0...30)],
           .custom { c in try c.run("fxInterlace", c.src, aux: try c.inputAt(-c.values.d("delay")) ?? c.src) }, temporal: true),
        fx("sort", "Pixel Sort", .glitch, "Sorts runs of pixels by brightness, hue or saturation into melting streaks.", ["melt", "streak", "drip"], [
            .pct("low", "From Brightness", 30), .pct("high", "To Brightness", 90), .px("length", "Longest Run", 500, 2...4000), .choice("axis", "Direction", ["Horizontal", "Vertical"], 1), .toggle("reverse", "Reverse", false), .choice("by", "Sort By", ["Brightness", "Hue", "Saturation"]), .pct("random", "Random Lengths", 50), .seed()],
           .custom { c in
               let v = c.values, vertical = v.int("axis") == 1, out = try c.pass.surface(like: c.src), lines = vertical ? c.src.width : c.src.height, n = vertical ? c.src.height : c.src.width
               let p: [Float] = [v["low"] / 100, v["high"] / 100, max(c.px("length"), 2), vertical ? 1 : 0, v["reverse"], v["by"], v["seed"], v["random"] / 100]
               guard let links = c.pass.gpu.device.makeBuffer(length: lines * n * 2, options: .storageModePrivate) else { throw RenderError.outOfMemory }
               try p.withUnsafeBytes { try c.pass.dispatch("pixelSort", [c.src.texture], to: out.texture, uniforms: [($0.baseAddress!, $0.count)], buffers: [links], grid: (lines, 1)) }
               return out
           }),
        fx("compress", "Compression", .glitch, "Real 8×8 block transform with heavy quantisation, like a file saved too many times.", ["jpeg", "deep fried", "low quality", "artifacts"], [
            .pct("strength", "Compression", 45), .pct("chroma", "Color Loss", 60), .pct("errors", "Broken Blocks", 0), .seed(), .px("block", "Block Size", 16, 8...160)],
           .custom { c in
               let v = c.values, k = min(1, 8 / max(c.px("block"), 8)), w = max(8, Int(Float(c.src.width) * k)), h = max(8, Int(Float(c.src.height) * k))
               var s = c.src
               while s.width > w * 2, s.height > h * 2 { s = try c.half(s) }
               if s.width != w || s.height != h { s = try c.run("fxUpscale", s, params: [0], size: (w, h)) }
               for stage in 0..<4 { s = try c.run("fxDCT", s, params: [Float(stage), v["strength"], v["chroma"], v["errors"], v["seed"]]) }
               return w == c.src.width && h == c.src.height ? s : try c.run("fxUpscale", s, params: [0], size: (c.src.width, c.src.height))
           }),
        fx("loss", "Signal Loss", .glitch, "Bands of the picture drop out and tear away.", ["dropout", "satellite", "transmission"], [
            .pct("strength", "Strength", 60), .int("bands", "Bands", 6, 1...16), .s("rate", "Changes per Second", 9, 0.5...60), .pct("blackout", "Full Dropouts", 25), .seed()], .kernel("fxSignalLoss")),
        fx("hologram", "Hologram", .glitch, "Projected light with interference lines and glowing edges.", ["sci-fi", "projection", "blue"], [
            .color("tint", "Tint", 0.3, 0.8, 1), .px("lines", "Line Spacing", 6, 1...60), .pct("flicker", "Flicker", 35), .px("jitter", "Jitter", 10, 0...120), .pct("edges", "Edge Light", 70, 0...300), .pct("clear", "Transparency", 60), .seed()],
           .custom { c in let s = 3 * c.scale; return try c.run("fxHologram", c.src, aux: try c.gaussian(c.src, s, s)) }),
        fx("console", "Handheld Console", .glitch, "Four shades, big pixels and ordered dithering.", ["retro game", "8 bit", "pixel art", "palette"], [
            .px("pixel", "Pixel Size", 9, 2...80), .choice("palette", "Palette", ["Pocket Green", "Gray", "Red LED", "Early PC", "Sunset"]), .pct("contrast", "Contrast", 125, 0...300), .pct("dither", "Dithering", 100), .pct("grid", "Pixel Grid", 60)], .kernel("fxHandheld")),
        fx("projector", "Home Movie", .glitch, "Small gauge film thrown by a warm projector lamp.", ["8mm", "super 8", "projector", "vintage"], [
            .px("weave", "Weave", 5, 0...60), .pct("flicker", "Flicker", 40), .pct("border", "Gate Border", 35), .pct("hot", "Lamp Falloff", 65), .pct("soft", "Softness", 55), .pct("warm", "Warmth", 60), .seed()],
           .custom { c in let s = 3.5 * c.scale; return try c.run("fxProjector", c.src, aux: try c.gaussian(c.src, s, s)) }),
        fx("slicergb", "Chromatic Slices", .glitch, "Horizontal bands whose colors slide apart.", ["rgb", "bands"], [
            .int("slices", "Slices", 18, 1...120), .px("amount", "Amount", 34, 0...400), .s("speed", "Changes per Second", 10, 0...60), .seed(), .pct("coverage", "Coverage", 45)], .kernel("fxChromaticSlices")),
        fx("sync", "Sync Roll", .glitch, "Lost vertical hold: the frame rolls with its blanking bar.", ["vertical hold", "tv"], [
            .s("roll", "Rolls per Second", 0.5, -10...10), .pct("bar", "Blanking Bar", 40), .pct("skew", "Skew", 0, -100...100), .px("tear", "Top Tear", 30, 0...300), .seed()], .kernel("fxSyncRoll")),
        fx("ntsc", "Composite Video", .glitch, "Encodes and decodes a real composite signal, with dot crawl and rainbow fringes.", ["ntsc", "analog", "dot crawl", "rainbow"], [
            .int("samples", "Signal Width", 640, 160...1600), .pct("artifacts", "Artifacts", 100), .pct("sharp", "Luma Sharpness", 60), .pct("sat", "Saturation", 100, 0...250), .pct("noise", "Noise", 10), .angle("hue", "Hue Error")], .kernel("fxNTSC")),
        fx("memory", "Memory Corruption", .glitch, "Tiles read from the wrong place, flipped bits and garbage data.", ["ram", "tiles", "rom", "corrupt"], [
            .pct("amount", "Amount", 45), .px("block", "Tile Size", 32, 4...200), .s("rate", "Changes per Second", 5, 0...60), .seed(), .toggle("wrap", "Shift Rows", true)], .kernel("fxMemory")),
    ]
}
