import Foundation
import FluxoraCore

private let edges = ParamSpec.toggle("edges", "Repeat Edge Pixels", true, help: "Fills past the border so blurred edges stay solid.")

/// Room for a blur that is allowed to spread past the layer.
private func spread(_ id: String, _ factor: Double) -> (FXValues) -> Double { { $0.on("edges") ? 0 : $0.d(id) * factor } }

extension EffectCatalog {
    static let blur: [EffectProgram] = [
        fx("gaussian", "Gaussian Blur", .blur, "Smooth, even softening.", ["soft"], [
            .px("radius", "Blurriness", 20, 0...400), .choice("axis", "Direction", ["Both", "Horizontal", "Vertical"]), edges,
        ], .custom { c in
            let s = c.px("radius") / 2, a = c.values.int("axis")
            return try c.gaussian(c.src, a == 2 ? 0 : s, a == 1 ? 0 : s, clampEdges: c.values.on("edges"))
        }, margin: spread("radius", 1.5)),

        fx("box", "Box Blur", .blur, "Flat averaging. One pass is hard edged, more passes get smoother.", ["fast blur"], [
            .px("radius", "Radius", 16, 0...150), .int("passes", "Iterations", 1, 1...5), edges,
        ], .custom { c in
            var s = c.src
            let r = c.px("radius"), e = c.f("edges")
            for _ in 0..<c.values.int("passes") {
                s = try c.run("fxBoxPass", s, params: [r, 1, 0, e])
                s = try c.run("fxBoxPass", s, params: [r, 0, 1, e])
            }
            return s
        }, margin: spread("radius", 2)),

        fx("directional", "Directional Blur", .blur, "Smears along one direction.", ["motion blur", "linear"], [
            .px("length", "Length", 60, 0...600), .angle("angle", "Direction"), .toggle("centered", "Centered", true), .pct("falloff", "Falloff", 0),
        ], .kernel("fxDirectionalBlur"), margin: { $0.d("length") / 2 }),

        fx("spin", "Radial Blur", .blur, "Blurs in circles around a point.", ["spin", "rotate", "cc radial"], [
            .s("amount", "Amount", 12, 0...180, "°"), .point("center", "Center"), .pct("falloff", "Keep Center Sharp", 0),
        ], .kernel("fxSpinBlur")),

        fx("zoom", "Zoom Blur", .blur, "Blurs towards or away from a point, like zooming during exposure.", ["radial fast", "cc radial fast blur"], [
            .pct("amount", "Amount", 30, 0...200), .point("center", "Center"), .choice("mode", "Mode", ["Both Ways", "Outwards", "Inwards"]), .px("protect", "Sharp Radius", 0, 0...1000),
        ], .kernel("fxZoomBlur")),

        fx("spiral", "Spiral Blur", .blur, "Combines zoom and spin into one curling smear.", ["swirl", "vortex"], [
            .pct("amount", "Zoom", 30, 0...200), .angle("twist", "Twist", 35), .point("center", "Center"),
        ], .kernel("fxSpiralBlur")),

        fx("drag", "Drag Shutter", .blur, "Pulls bright areas into fading streaks, like a long exposure.", ["light trail", "smear"], [
            .px("length", "Length", 220, 0...1200), .angle("angle", "Direction"), .pct("decay", "Decay", 35), .pct("threshold", "Threshold", 35),
        ], .kernel("fxDragBlur")),

        fx("lens", "Lens Blur", .blur, "Out of focus look with aperture shaped highlights.", ["bokeh", "camera", "defocus"], [
            .px("radius", "Radius", 24, 0...150), .int("blades", "Blades", 6, 3...12), .angle("rotation", "Blade Rotation"),
            .pct("highlight", "Highlight Gain", 40), .pct("threshold", "Highlight Threshold", 75), .pct("round", "Roundness", 30),
        ], .custom { c in
            var p = c.values.packed
            p[0] = c.px("radius")
            // Large discs run on a reduced image, then a light second pass hides the sample pattern.
            let small = p[0] > 40
            var s = c.src
            if small { s = try c.half(s); p[0] /= 2 }
            s = try c.run("fxLensBlur", s, params: p)
            var q = p
            q[0] = p[0] / 7; q[3] = 0
            s = try c.run("fxLensBlur", s, params: q)
            return small ? try c.run("fxUpscale", s, params: [0], size: (c.src.width, c.src.height)) : s
        }),

        fx("tilt", "Tilt-Shift", .blur, "Keeps a band or circle sharp and blurs the rest.", ["miniature", "focus", "iris blur"], [
            .point("center", "Focus Point"), .angle("angle", "Angle"), .pct("width", "Sharp Area", 30), .pct("feather", "Feather", 30),
            .choice("shape", "Shape", ["Band", "Circle"]), .px("radius", "Blur", 30, 0...150),
        ], .custom { c in
            let r = c.px("radius") / 2
            return try c.run("fxFocusMask", c.src, aux: try c.gaussian(c.src, r, r))
        }),

        fx("channel", "Channel Blur", .blur, "Blurs red, green, blue and alpha by different amounts.", ["rgb"], [
            .px("r", "Red", 30, 0...200), .px("g", "Green", 0, 0...200), .px("b", "Blue", 0, 0...200), .px("a", "Alpha", 0, 0...200),
        ], .custom { c in
            var out = c.src
            for (i, id) in ["r", "g", "b", "a"].enumerated() where c.px(id) > 0.3 {
                let s = c.px(id) / 2
                out = try c.run("fxTakeChannel", out, aux: try c.gaussian(c.src, s, s), params: [Float(i)])
            }
            return out
        }),

        fx("surface", "Surface Blur", .blur, "Smooths texture and skin but keeps edges crisp.", ["bilateral", "skin", "smart blur", "beauty"], [
            .px("radius", "Radius", 14, 0...80), .pct("threshold", "Edge Threshold", 10), .int("passes", "Passes", 2, 1...4),
        ], .custom { c in
            var s = c.src
            for _ in 0..<c.values.int("passes") { s = try c.run("fxSurfaceBlur", s) }
            return s
        }),

        fx("median", "Median", .blur, "Replaces each pixel with its neighbourhood's middle value. Removes specks without softening edges.", ["despeckle"], [
            .int("radius", "Radius", 2, 1...4), .pct("amount", "Amount", 100),
        ], .kernel("fxMedian")),

        fx("minimax", "Minimax", .blur, "Grows bright areas or dark areas using true minimum and maximum filtering.", ["dilate", "erode", "maximum", "minimum", "choke"], [
            .choice("operation", "Operation", ["Minimum", "Maximum", "Minimum, then Maximum", "Maximum, then Minimum"], 1), .px("radius", "Radius", 8, 0...100),
            .choice("channel", "Channel", ["Color and Alpha", "Color", "Alpha"]), .choice("axis", "Direction", ["Both", "Horizontal", "Vertical"]),
        ], .custom { c in
            let op = c.values.int("operation"), r = c.px("radius"), axis = c.values.int("axis"), ch = c.f("channel")
            let steps: [Float] = op == 0 ? [0] : op == 1 ? [1] : op == 2 ? [0, 1] : [1, 0]
            var s = c.src
            for isMax in steps {
                if axis != 2 { s = try c.run("fxMinimaxPass", s, params: [r, 1, 0, isMax, ch]) }
                if axis != 1 { s = try c.run("fxMinimaxPass", s, params: [r, 0, 1, isMax, ch]) }
            }
            return s
        }, margin: { $0.int("operation") == 0 ? 0 : $0.d("radius") }),

        fx("optical", "Optical Motion Blur", .blur, "Tracks movement between frames and blurs each part of the picture along its own path.",
           ["rsmb", "reelsmart", "motion vector", "flow"], [
            .pct("amount", "Blur Amount", 50, 0...300), .choice("quality", "Tracking Quality", ["Draft", "Standard", "High"], 1), .pct("smooth", "Motion Smoothness", 50),
        ], .custom { c in
            guard let before = try c.inputAt(-1), let after = try c.inputAt(1) else { return c.src }
            // Averaging motion from both sides centres the blur on the frame.
            let q = c.values.int("quality"), sm = c.values.d("smooth")
            let forward = try c.host.opticalFlow(from: c.src, to: after, quality: q, smoothness: sm, pass: c.pass)
            let backward = try c.host.opticalFlow(from: c.src, to: before, quality: q, smoothness: sm, pass: c.pass)
            let flow = try c.run("fxAverageFlow", forward, aux: backward, params: [0], format: .rg16Float)
            return try c.run("fxFlowBlur", c.src, aux: flow, params: [c.f("amount"), c.isFinal ? 48 : 20])
        }, temporal: true),

        fx("vector", "Vector Blur", .blur, "Smears pixels along the contours of another layer.", ["cc vector blur"], [
            .layer("map", "Map Layer"), .px("length", "Length", 50, 0...400), .angle("angle", "Angle Offset"),
        ], .custom { c in try c.run("fxVectorBlur", c.src, aux: try c.layerInput("map") ?? c.src) }),

        fx("compound", "Compound Blur", .blur, "Uses the brightness of another layer to control how much is blurred.", ["depth", "map"], [
            .layer("map", "Blur Map"), .px("radius", "Maximum Blur", 40, 0...200), .toggle("invert", "Invert Map", false),
        ], .custom { c in try c.run("fxCompoundBlur", c.src, aux: try c.layerInput("map") ?? c.src) }),
    ]
}
