import Foundation
import Metal
import FluxoraCore

extension FXContext {
    /// Distance to the edge of the layer's shape in raster pixels, negative inside, exact up to `reach`.
    func distanceField(_ s: Surface, reach: Float) throws -> Surface {
        var f = try run("fxEdgeSeed", s, params: [0], format: .rg16Float)
        var step = 1
        while Float(step) < reach { step *= 2 }
        while step >= 1 { f = try run("fxEdgeFlood", f, params: [Float(step)], format: .rg16Float); step /= 2 }
        // One more short pass repairs the few pixels jump flooding can miss.
        f = try run("fxEdgeFlood", f, params: [1], format: .rg16Float)
        return try run("fxEdgeDistance", f, aux: s, params: [0], format: .r16Float)
    }

    /// Edge preserving smoothing used by the painting effects.
    func smoothed(_ radius: Float, _ threshold: Float, passes: Int) throws -> Surface {
        var s = src
        for _ in 0..<passes { s = try run("fxSurfaceBlur", s, params: [radius, threshold, 1]) }
        return s
    }
}

private func soft(_ id: String, _ kernel: String, factor: Float = 1) -> EffectRender {
    .custom { c in let s = c.px(id) * factor; return try c.run(kernel, c.src, aux: try c.gaussian(c.src, s, s)) }
}

extension EffectCatalog {
    static let stylize: [EffectProgram] = [
        fx("kaleidoscope", "Kaleidoscope", .stylize, "Mirrors a wedge of the picture around a point.", ["mirror", "symmetry", "mandala"], [
            .int("segments", "Segments", 6, 1...48), .angle("angle", "Rotation"), .point("center", "Center"), .pct("zoom", "Zoom", 100, 10...500), .angle("source", "Source Angle"), .px("offset", "Source Offset", 0, -2000...2000)], .kernel("fxKaleidoscope")),
        fx("prism", "Prism", .stylize, "Overlapping copies with rainbow dispersion, like glass held to the lens.", ["fractal", "glass", "crystal", "rainbow"], [
            .int("copies", "Copies", 5, 2...16), .px("distance", "Distance", 150, 0...1500), .angle("angle", "Angle"), .pct("opacity", "Opacity", 55), .pct("color", "Dispersion", 55), .toggle("facets", "Hard Facets", false), .point("center", "Clear Center")], .kernel("fxPrism")),
        fx("mirror", "Mirror", .stylize, "Reflects one side onto the other.", ["reflect", "symmetry"], [
            .angle("angle", "Angle"), .point("center", "Center"), .toggle("side", "Swap Side", false), .px("soft", "Blend Width", 0, 0...400)], .kernel("fxMirror")),
        fx("tile", "Motion Tile", .stylize, "Repeats the layer in every direction, with mirrored edges for seamless movement.", ["repeat", "mirror edges", "offset"], [
            .pct("width", "Tile Width", 100, 1...500), .pct("height", "Tile Height", 100, 1...500), .point("center", "Tile Center"), .toggle("mirror", "Mirror Edges", true), .pct("shift", "Row Shift", 0, -100...100), .pct("phase", "Slide", 0, -1000...1000), .angle("angle", "Angle"), .px("gap", "Gap", 0, 0...400)], .kernel("fxMotionTile"), fills: true),
        fx("wall", "Video Wall", .stylize, "Splits the picture over a grid of separate screens.", ["screens", "monitors", "grid"], [
            .int("columns", "Columns", 4, 1...20), .int("rows", "Rows", 3, 1...20), .px("bezel", "Bezel", 8, 0...80), .pct("curve", "Glass Curve", 50), .pct("vary", "Screen Variation", 35), .seed()], .kernel("fxVideoWall")),

        fx("mosaic", "Mosaic", .stylize, "Averages the picture into blocks.", ["pixelate", "censor", "pixel"], [
            .px("width", "Block Width", 32, 1...800), .px("height", "Block Height", 32, 1...800), .angle("angle", "Angle"), .pct("gap", "Soft Gap", 0)], .kernel("fxMosaic")),
        fx("crystal", "Crystallize", .stylize, "Irregular cells of flat color.", ["voronoi", "cells", "shards"], [
            .px("size", "Cell Size", 42, 4...500), .pct("irregular", "Irregularity", 100), .px("edge", "Edge Width", 0, 0...40), .color("edgeColor", "Edge Color", 0, 0, 0), .seed(), .s("motion", "Movement", 0, 0...10)], .kernel("fxCrystallize")),
        fx("hexagon", "Hexagons", .stylize, "Honeycomb tiles with a raised edge.", ["honeycomb", "hex", "tiles"], [
            .px("size", "Size", 44, 4...500), .pct("gap", "Gap", 5, 0...90), .pct("shine", "Edge Light", 50, 0...200), .angle("angle", "Angle")], .kernel("fxHexagon")),
        fx("lowpoly", "Low Poly", .stylize, "Flat shaded triangles.", ["triangle", "polygon", "geometric"], [
            .px("size", "Triangle Size", 60, 6...600), .pct("irregular", "Irregularity", 85), .pct("shade", "Shading", 25), .seed()], .kernel("fxLowPoly")),
        fx("led", "LED Panel", .stylize, "Glowing round diodes on a black board.", ["dots", "display", "stadium"], [
            .px("size", "Pixel Pitch", 14, 3...120), .pct("dot", "Diode Size", 72), .s("bright", "Brightness", 40, -100...200), .pct("off", "Unlit Diodes", 60), .toggle("square", "Square Diodes", false)], .kernel("fxLEDPanel")),
        fx("bricks", "Toy Bricks", .stylize, "Builds the picture from studded plastic plates.", ["blocks", "studs"], [
            .px("size", "Brick Size", 30, 6...300), .pct("relief", "Relief", 100, 0...200), .angle("light", "Light Angle", 50), .int("colors", "Color Steps", 6, 1...16)], .kernel("fxBricks")),
        fx("stitch", "Cross Stitch", .stylize, "Embroidered crosses on cloth.", ["embroidery", "thread", "fabric"], [
            .px("size", "Stitch Size", 18, 4...150), .pct("thread", "Thread Thickness", 80), .color("cloth", "Cloth", 0.93, 0.9, 0.83), .pct("weave", "Cloth Weave", 60)], .kernel("fxCrossStitch")),
        fx("ascii", "Text Mode", .stylize, "Redraws the picture with characters.", ["ascii", "matrix", "code", "terminal"], [
            .px("size", "Character Size", 18, 6...200), .choice("set", "Characters", ["By Brightness", "Binary", "Random Letters"]), .choice("mode", "Color", ["From Picture", "Single Color"]), .color("color", "Text Color", 0.3, 1, 0.45), .pct("back", "Background", 8), .pct("contrast", "Contrast", 120, 0...300), .pct("rain", "Falling Code", 0)], .kernel("fxASCII")),

        fx("posterize", "Posterize", .stylize, "Limits the number of tones.", ["levels", "flat"], [
            .int("levels", "Levels", 5, 2...32), .pct("smooth", "Smoothness", 0), .choice("mode", "Apply To", ["Each Channel", "Brightness Only"]), .s("gamma", "Gamma", 1.4, 0.3...4)], .kernel("fxPosterize")),
        fx("threshold", "Threshold", .stylize, "Two tones only, with an optional local level that keeps detail in uneven light.", ["black and white", "stencil"], [
            .pct("level", "Level", 50), .pct("soft", "Softness", 2), .color("light", "Light Color", 1, 1, 1), .color("dark", "Dark Color", 0, 0, 0), .pct("adaptive", "Adaptive", 0)],
           .custom { c in let s = 24 * c.scale; return try c.run("fxThreshold", c.src, aux: c.f("adaptive") > 0 ? try c.gaussian(c.src, s, s) : c.src) }),
        fx("cmyk", "Color Halftone", .stylize, "Four rotated ink screens, as in offset printing.", ["print", "magazine", "comic", "cmyk"], [
            .px("size", "Dot Size", 9, 2...100), .pct("soft", "Softness", 15), .pct("ink", "Ink Amount", 100, 0...200), .pct("black", "Black Ink", 70), .pct("paper", "Paper Tone", 60), .angle("angle", "Screen Angle")], .kernel("fxCMYK")),
        fx("halftone", "Halftone", .stylize, "One ink printed as dots, lines, diamonds or a cross grid.", ["dots", "newspaper", "lines"], [
            .px("size", "Size", 11, 2...150), .choice("shape", "Shape", ["Dots", "Lines", "Diamonds", "Grid"]), .angle("angle", "Angle", 45), .pct("contrast", "Contrast", 130, 0...400), .color("ink", "Ink", 0.05, 0.05, 0.08), .color("paper", "Paper", 0.97, 0.95, 0.9), .toggle("color", "Use Picture Colors", false)], .kernel("fxHalftone")),
        fx("dither", "Dither", .stylize, "Fakes in-between tones with fine patterns.", ["1-bit", "bayer", "retro", "pixel"], [
            .choice("pattern", "Pattern", ["Ordered", "Fine Weave", "Random", "Clustered Dots"]), .int("levels", "Levels", 2, 2...16), .px("size", "Pixel Size", 3, 0.5...60), .pct("strength", "Strength", 100, 0...200), .toggle("two", "Two Color", true), .color("dark", "Dark", 0.07, 0.07, 0.1), .color("light", "Light", 0.93, 0.93, 0.88)], .kernel("fxDither")),
        fx("engrave", "Engraving", .stylize, "Lines that swell with shadow, like a banknote.", ["etching", "money", "line art", "hatching"], [
            .px("spacing", "Line Spacing", 7, 2...80), .pct("contrast", "Contrast", 130, 0...400), .angle("angle", "Angle", 25), .pct("wave", "Follow Form", 110, 0...400), .color("ink", "Ink", 0.06, 0.13, 0.12), .color("paper", "Paper", 0.95, 0.94, 0.87), .toggle("cross", "Cross Hatching", true)], .kernel("fxEngrave")),

        fx("edges", "Find Edges", .stylize, "Shows only the outlines in the picture.", ["outline", "sobel", "contour"], [
            .px("width", "Thickness", 1.5, 0.5...20), .pct("strength", "Strength", 100, 0...400), .toggle("invert", "Dark Lines on White", true), .pct("mix", "Blend with Original", 0), .toggle("color", "Color Edges", false)], .kernel("fxFindEdges")),
        fx("sketch", "Pencil Sketch", .stylize, "Graphite lines with layered hatching on paper.", ["drawing", "pencil", "hand drawn"], [
            .pct("dark", "Darkness", 55), .pct("hatch", "Hatching", 60), .px("line", "Line Spacing", 6, 2...40), .pct("paper", "Paper Grain", 50), .pct("color", "Colored Pencil", 0), .seed(), .px("detail", "Line Width", 7, 1...60)], soft("detail", "fxSketch")),
        fx("cartoon", "Cartoon", .stylize, "Flat shading with inked outlines.", ["cel", "anime", "comic", "toon"], [
            .int("levels", "Shades", 5, 2...12), .px("edge", "Outline Width", 1.6, 0.5...12), .pct("ink", "Outline Strength", 90), .pct("threshold", "Outline Threshold", 35), .pct("sat", "Saturation", 130, 0...300), .pct("soft", "Shade Softness", 25), .px("smooth", "Smoothing", 9, 0...40)],
           .custom { c in try c.run("fxCartoon", c.src, aux: try c.smoothed(c.f("smooth"), 14, passes: 2)) }),
        fx("emboss", "Emboss", .stylize, "Presses the picture into relief.", ["relief", "stamp"], [
            .angle("angle", "Light Angle", 45), .px("height", "Height", 2, 0.2...40), .pct("strength", "Strength", 150, 0...600), .pct("gray", "Gray", 100)], .kernel("fxEmboss")),
        fx("oil", "Oil Paint", .stylize, "Thick strokes with clean edges.", ["painting", "kuwahara", "impasto"], [
            .px("radius", "Brush Size", 9, 1...60), .pct("sharp", "Edge Sharpness", 70), .pct("sat", "Saturation", 115, 0...300), .pct("relief", "Paint Relief", 35, 0...200)], .kernel("fxOilPaint")),
        fx("watercolor", "Watercolor", .stylize, "Pigment pools, dark edges and rough paper.", ["painting", "aquarelle", "wash"], [
            .pct("edges", "Edge Darkening", 60, 0...200), .pct("paper", "Paper Texture", 50, 0...200), .pct("pigment", "Pigment Variation", 50, 0...200), .px("wobble", "Wobble", 9, 0...100), .px("scale", "Wobble Scale", 40, 5...400), .seed(), .px("smooth", "Wash Size", 12, 1...50)],
           .custom { c in try c.run("fxWatercolor", c.src, aux: try c.smoothed(c.f("smooth"), 18, passes: 3)) }),
        fx("brush", "Brush Strokes", .stylize, "Overlapping dabs that follow the shapes in the picture.", ["painting", "impressionist", "van gogh"], [
            .px("length", "Stroke Length", 46, 4...300), .px("width", "Stroke Width", 13, 2...100), .pct("jitter", "Looseness", 70, 0...200), .choice("mode", "Direction", ["Follow Shapes", "Fixed Angle"]), .angle("angle", "Fixed Angle", 45), .seed(), .pct("relief", "Bristle Relief", 60, 0...200)], .kernel("fxBrushStrokes")),
        fx("papercut", "Paper Layers", .stylize, "Stacked sheets of cut paper with real shadows.", ["cutout", "layers", "craft", "depth"], [
            .int("layers", "Layers", 6, 2...16), .px("depth", "Shadow Length", 16, 0...150), .pct("shadow", "Shadow Strength", 75), .angle("angle", "Light Angle", 55), .pct("paper", "Paper Texture", 45), .color("dark", "Lowest Sheet", 0.09, 0.13, 0.29), .color("light", "Highest Sheet", 0.98, 0.86, 0.66), .toggle("own", "Use Picture Colors", false), .px("smooth", "Simplify", 14, 0...120)], soft("smooth", "fxPaperCut", factor: 0.5)),
        fx("stained", "Stained Glass", .stylize, "Backlit colored panes held by lead.", ["window", "church", "mosaic"], [
            .px("size", "Pane Size", 60, 8...500), .px("lead", "Lead Width", 6, 0...60), .pct("texture", "Glass Texture", 45, 0...200), .pct("light", "Back Light", 45, 0...200), .pct("sat", "Saturation", 150, 0...300), .seed()], .kernel("fxStainedGlass")),
        fx("blueprint", "Blueprint", .stylize, "Technical line drawing on gridded paper.", ["plan", "technical", "architect"], [
            .color("paper", "Paper", 0.07, 0.24, 0.55), .color("line", "Line", 0.9, 0.96, 1), .px("grid", "Grid Size", 32, 6...400), .pct("gridAmount", "Grid Strength", 45), .px("width", "Line Width", 1.3, 0.5...12), .pct("strength", "Line Strength", 100, 0...400)], .kernel("fxBlueprint")),
        fx("popart", "Pop Art Panels", .stylize, "Repeated screen prints in clashing colors.", ["warhol", "grid", "screen print"], [
            .int("columns", "Columns", 3, 1...10), .int("rows", "Rows", 2, 1...10), .pct("contrast", "Contrast", 140, 0...400), .int("style", "Color Set", 0, 0...50), .pct("dots", "Print Dots", 40)], .kernel("fxPopArt")),
        fx("texture", "Texturize", .stylize, "Presses canvas, paper, linen, cracked plaster or another layer into the surface.", ["canvas", "paper", "fabric", "bump"], [
            .pct("relief", "Relief", 60, 0...300), .pct("scale", "Scale", 200, 25...1500), .angle("light", "Light Angle", 45), .choice("kind", "Texture", ["Layer", "Canvas", "Rough Paper", "Linen", "Cracked Plaster"], 1), .layer("map", "Texture Layer")],
           .custom { c in try c.run("fxTexturize", c.src, aux: try c.layerInput("map") ?? c.src) }),

        fx("stroke", "Outline", .stylize, "Clean outline around the layer's shape, with an optional second line.", ["stroke", "border", "sticker"], [
            .px("width", "Width", 8, 0...200), .choice("position", "Position", ["Outside", "Inside", "Centered"]), .px("soft", "Softness", 0, 0...100), .color("color", "Color", 1, 1, 1), .pct("opacity", "Opacity", 100), .pct("fill", "Fill Opacity", 100), .px("width2", "Second Width", 0, 0...200), .color("color2", "Second Color", 0, 0, 0)],
           .custom { c in try c.run("fxStroke", c.src, aux: try c.distanceField(c.src, reach: c.px("width") + c.px("width2") + c.px("soft") * 2 + 2)) }, margin: { $0.d("width") + $0.d("width2") + $0.d("soft") * 2 + 2 }),
        fx("shadow", "Drop Shadow", .stylize, "Soft shadow behind the layer.", ["depth"], [
            .angle("angle", "Direction", 45), .px("distance", "Distance", 18, 0...1000), .px("soft", "Softness", 22, 0...400), .color("color", "Color", 0, 0, 0), .pct("opacity", "Opacity", 60), .px("spread", "Spread", 0, 0...150), .toggle("only", "Shadow Only", false)],
           .custom { c in
               let v = c.values, a = v.d("angle") * .pi / 180, d = v.d("distance"), k = v.color("color"), s = c.px("soft") / 2
               var shape = c.src
               if v.d("spread") > 0 { shape = try c.run("fxStroke", c.src, aux: try c.distanceField(c.src, reach: c.px("spread") + 2), params: [v["spread"], 0, 0, 1, 1, 1, 1, 100, 100, 0, 0, 0, 0, 0]) }
               shape = try c.gaussian(shape, s, s, clampEdges: false)
               return try c.run("fxDropShadowMix", c.src, aux: shape, params: [Float(cos(a) * d), Float(sin(a) * d), k.x, k.y, k.z, 1, v["opacity"], v["only"]])
           }, margin: { $0.d("distance") + $0.d("soft") * 1.5 + $0.d("spread") + 2 }),
        fx("inner", "Inner Shadow", .stylize, "Shadow falling inside the shape, as if cut out of the surface.", ["inset", "cutout"], [
            .angle("angle", "Direction", 45), .px("distance", "Distance", 12, 0...400), .px("soft", "Softness", 16, 0...300), .color("color", "Color", 0, 0, 0), .pct("opacity", "Opacity", 65), .pct("choke", "Choke", 0)],
           .custom { c in
               let v = c.values, a = v.f("angle") * .pi / 180, d = c.px("distance"), k = v.color("color"), s = c.px("soft") / 2
               return try c.run("fxInnerShadowMix", c.src, aux: try c.gaussian(c.src, s, s, clampEdges: false), params: [cos(a) * d, sin(a) * d, k.x, k.y, k.z, v["opacity"], v["choke"]])
           }),
        fx("longshadow", "Long Shadow", .stylize, "Flat shadow stretching away from the shape.", ["flat design", "retro"], [
            .angle("angle", "Direction", 45), .px("length", "Length", 260, 0...2000), .color("color", "Color", 0.05, 0.05, 0.1), .pct("opacity", "Opacity", 55), .toggle("fade", "Fade Out", true)],
           .custom { c in
               let v = c.values, a = v.f("angle") * .pi / 180, length = c.px("length"), fade: Float = v.on("fade") ? 1 / max(length, 1) : 0, k = v.color("color")
               var s = try c.run("fxAlphaOnly", c.src, params: [0], format: .r16Float), step: Float = 1, covered: Float = 0
               while covered < length { let d = min(step, length - covered); s = try c.run("fxSpread", s, params: [cos(a) * d, sin(a) * d, d * fade], format: .r16Float); covered += d; step *= 2 }
               return try c.run("fxLongShadowMix", c.src, aux: s, params: [k.x, k.y, k.z, 1, v["opacity"]])
           }, margin: { $0.d("length") }),
        fx("bevel", "Bevel", .stylize, "Rounds or chisels the edge and lights it.", ["emboss", "3d", "chisel", "metal"], [
            .px("size", "Size", 14, 0.5...200), .pct("depth", "Depth", 100, 0...400), .angle("light", "Light Angle", 225), .s("altitude", "Light Height", 35, 0...90, "°"), .pct("shine", "Shine", 40, 0...300), .px("soft", "Soften", 0, 0...60), .color("high", "Highlight", 1, 1, 1), .color("low", "Shadow", 0, 0, 0), .choice("contour", "Profile", ["Chisel", "Round", "Smooth", "Ridge"], 1)],
           .custom { c in
               var d = try c.distanceField(c.src, reach: c.px("size") + 2)
               let s = c.px("soft") / 2
               if s > 0.2 { d = try c.run("fxGaussian", d, params: [s, 1, 0, 1], format: .r16Float); d = try c.run("fxGaussian", d, params: [s, 0, 1, 1], format: .r16Float) }
               return try c.run("fxBevel", c.src, aux: d)
           }),
        fx("extrude", "Extrude", .stylize, "Gives flat layers a solid side.", ["3d", "block", "depth"], [
            .px("depth", "Depth", 40, 0...500), .angle("angle", "Direction", 60), .pct("shade", "Shading", 55), .pct("fade", "Fade", 0), .pct("tint", "Side Tint", 0), .color("color", "Side Color", 0.2, 0.1, 0.5), .pct("taper", "Taper", 0, -100...100)], .kernel("fxExtrude"), margin: { $0.d("depth") * 1.5 }),
    ]
}
