import Foundation
import simd
import FluxoraCore

let edgeChoice = ParamSpec.choice("edges", "Edges", ["Transparent", "Mirror", "Repeat Pixels", "Wrap"], 1)

/// Projective map that sends the unit square to four points, in order top left, top right, bottom right, bottom left.
func squareToQuad(_ q: [Vec2]) -> simd_double3x3 {
    let d1 = q[1] - q[2], d2 = q[3] - q[2], s = q[0] - q[1] + q[2] - q[3]
    let det = d1.x * d2.y - d2.x * d1.y
    guard abs(det) > 1e-9 else { return matrix_identity_double3x3 }
    let g = (s.x * d2.y - d2.x * s.y) / det, h = (d1.x * s.y - s.x * d1.y) / det
    return simd_double3x3(columns: ([q[1].x - q[0].x + g * q[1].x, q[1].y - q[0].y + g * q[1].y, g],
                                    [q[3].x - q[0].x + h * q[3].x, q[3].y - q[0].y + h * q[3].y, h],
                                    [q[0].x, q[0].y, 1]))
}

extension FXContext {
    /// Draws the picture through a projective map given from input to output, in layer pixels.
    func homography(_ forward: simd_double3x3, edges: Int, light: Float = 0) throws -> Surface {
        guard abs(forward.determinant) > 1e-12 else { return try run("fxMix", src, aux: src, params: [0]) }
        var m = forward.inverse
        // Keep the sign that puts the visible side in front.
        let c = m * SIMD3(layerSize.x / 2, layerSize.y / 2, 1)
        if c.z < 0 { m = m * -1 }
        let v = [m.columns.0, m.columns.1, m.columns.2].flatMap { [Float($0.x), Float($0.y), Float($0.z)] }
        return try run("fxHomography", params: v + [Float(edges), light])
    }

    /// Plane rotated in space and seen by a camera. Angles in degrees.
    func tiltMatrix(x: Double, y: Double, z: Double, perspective: Double, scale: Double, pivot: Vec2) -> simd_double3x3 {
        let r = simd_double4x4.rotationX(x) * .rotationY(y) * .rotationZ(z) * .scale(scale, scale)
        let distance = max(layerSize.x, layerSize.y) * 120 / max(perspective, 1)
        // Points on the plane have z = 0, so the third column of the rotation drops out.
        let a = r.columns.0, b = r.columns.1
        let project = simd_double3x3(columns: ([a.x + pivot.x * a.z / distance, a.y + pivot.y * a.z / distance, a.z / distance],
                                               [b.x + pivot.x * b.z / distance, b.y + pivot.y * b.z / distance, b.z / distance],
                                               [pivot.x, pivot.y, 1]))
        let toPivot = simd_double3x3(columns: ([1, 0, 0], [0, 1, 0], [-pivot.x, -pivot.y, 1]))
        return project * toPivot
    }
}

/// How far a pinned corner lies outside the layer.
private func cornerReach(_ v: FXValues) -> Double {
    var far: Float = 0
    for id in ["tl", "tr", "br", "bl"] {
        let p = v.point(id)
        far = max(far, max(-p.x, -p.y), max(p.x - 1, p.y - 1))
    }
    return Double(far) * 1920
}

extension EffectCatalog {
    static let distort: [EffectProgram] = [
        fx("bulge", "Bulge", .distort, "Swells or pinches a round area.", ["pinch", "punch", "fat"], [
            .pct("amount", "Amount", 50, -100...100), .pct("radius", "Radius", 60, 1...200), .point("center", "Center"), edgeChoice], .kernel("fxBulge")),
        fx("twirl", "Twirl", .distort, "Rotates the picture around a point, strongest in the middle.", ["swirl", "whirl"], [
            .angle("angle", "Angle", 160), .pct("radius", "Radius", 80, 1...200), .point("center", "Center"), edgeChoice], .kernel("fxTwirl")),
        fx("fisheye", "Fisheye", .distort, "Bends straight lines like a wide or a narrow lens.", ["lens distortion", "barrel", "optics compensation", "gopro"], [
            .pct("amount", "Amount", 60, -100...100), .toggle("fit", "Fill Frame", true), .point("center", "Center"), edgeChoice], .kernel("fxFisheye")),
        fx("chromatic", "Chromatic Lens", .distort, "Lens distortion that splits light into its colors towards the edges.", ["aberration", "prism", "rgb"], [
            .pct("distort", "Distortion", 20, -100...100), .pct("spread", "Color Spread", 40, 0...200), .point("center", "Center")], .kernel("fxChromaticLens")),
        fx("ripple", "Ripple", .distort, "Rings spreading out from a point, like a stone in water.", ["water", "shockwave"], [
            .px("height", "Height", 14, 0...200), .px("length", "Wavelength", 90, 4...800), .s("speed", "Speed", 1, -10...10, "/s"), .point("center", "Center"), .pct("radius", "Radius", 100, 1...200), edgeChoice], .kernel("fxRipple")),
        fx("wave", "Wave Warp", .distort, "Travelling waves in seven shapes.", ["sine", "wobble"], [
            .choice("type", "Wave Shape", ["Sine", "Square", "Triangle", "Sawtooth", "Circle", "Smooth Noise", "Steps"]), .px("height", "Height", 20, 0...400), .px("width", "Width", 160, 2...2000),
            .angle("angle", "Direction", 90), .s("speed", "Speed", 1, -10...10, "/s"), .angle("phase", "Phase"), .toggle("pin", "Pin Edges", false), edgeChoice], .kernel("fxWave")),
        fx("turbulent", "Turbulent Displace", .distort, "Organic distortion from layered noise.", ["noise warp", "liquid"], [
            .choice("type", "Type", ["Turbulent", "Bulge", "Twist", "Vertical", "Horizontal"]), .px("amount", "Amount", 50, 0...600), .px("size", "Size", 220, 4...2000), .int("complexity", "Complexity", 2, 1...7),
            .angle("evolution", "Evolution"), .pct("speed", "Auto Evolve", 40, 0...500), .point("offset", "Offset", 0, 0), .seed(), .toggle("pin", "Pin Edges", false), edgeChoice], .kernel("fxTurbulent")),
        fx("displace", "Displacement Map", .distort, "Moves pixels by the brightness or color of another layer.", ["map"], [
            .layer("map", "Map Layer"), .px("horizontal", "Horizontal", 40, -800...800), .px("vertical", "Vertical", 40, -800...800), .choice("source", "Use", ["Luminance", "Red and Green", "Alpha"]), edgeChoice],
           .custom { c in try c.run("fxDisplace", c.src, aux: try c.layerInput("map") ?? c.src) }),
        fx("mesh", "Mesh Warp", .distort, "Nine handles that bend the picture smoothly.", ["grid", "puppet", "free transform"], [
            .point("p0", "Top Left", 0, 0), .point("p1", "Top", 0.5, 0), .point("p2", "Top Right", 1, 0), .point("p3", "Left", 0, 0.5), .point("p4", "Middle", 0.5, 0.5), .point("p5", "Right", 1, 0.5),
            .point("p6", "Bottom Left", 0, 1), .point("p7", "Bottom", 0.5, 1), .point("p8", "Bottom Right", 1, 1), .choice("edges", "Edges", ["Transparent", "Mirror", "Repeat Pixels", "Wrap"])], .kernel("fxMesh"), fills: true),
        fx("corner", "Corner Pin", .distort, "Places the four corners anywhere, with correct perspective.", ["perspective", "screen replacement"], [
            .point("tl", "Top Left", 0, 0), .point("tr", "Top Right", 1, 0), .point("br", "Bottom Right", 1, 1), .point("bl", "Bottom Left", 0, 1)],
           .custom { c in
               let q = ["tl", "tr", "br", "bl"].map { id in Vec2(c.values.point(id)) * c.layerSize }
               let norm = simd_double3x3(diagonal: [1 / c.layerSize.x, 1 / c.layerSize.y, 1])
               return try c.homography(squareToQuad(q) * norm, edges: 0)
           }, margin: cornerReach, fills: true),
        fx("tilt3d", "3D Tilt", .distort, "Turns the layer in space without making it a 3D layer.", ["perspective", "rotate 3d", "basic 3d"], [
            .angle("x", "Tilt Up/Down", 0), .angle("y", "Turn Left/Right", 35), .angle("z", "Spin"), .pct("perspective", "Perspective", 60, 0...200), .pct("scale", "Scale", 100, 1...400), .point("pivot", "Pivot"),
            .pct("light", "Shading", 30), .choice("edges", "Edges", ["Transparent", "Mirror", "Repeat Pixels", "Wrap"])],
           .custom { c in
               let v = c.values, m = c.tiltMatrix(x: v.d("x"), y: v.d("y"), z: v.d("z"), perspective: v.d("perspective"), scale: v.d("scale") / 100, pivot: Vec2(v.point("pivot")) * c.layerSize)
               let facing = cos(v.d("x") * .pi / 180) * cos(v.d("y") * .pi / 180)
               return try c.homography(m, edges: v.int("edges"), light: Float((facing - 1) * v.d("light") / 100))
           }, margin: { _ in 80 }),
        fx("polar", "Polar Coordinates", .distort, "Wraps the picture into a circle, or unrolls a circle into a strip.", ["tiny planet", "circle"], [
            .pct("amount", "Amount", 100), .choice("type", "Conversion", ["Wrap into Circle", "Unroll"]), .angle("rotation", "Rotation"), .pct("zoom", "Radius", 100, 10...400)], .kernel("fxPolar")),
        fx("sphere", "Sphere", .distort, "Maps the picture onto a lit ball that can spin.", ["globe", "planet", "cc sphere"], [
            .pct("radius", "Radius", 85, 1...200), .angle("rx", "Rotation X", 15), .angle("ry", "Rotation Y"), .angle("rz", "Rotation Z"), .angle("light", "Light Angle", -120), .pct("shade", "Shading", 70),
            .int("wrap", "Repeats", 2, 1...8), .toggle("back", "Show Back", false)], .kernel("fxSphere")),
        fx("cylinder", "Cylinder", .distort, "Wraps the picture around a turning tube.", ["cc cylinder", "carousel"], [
            .pct("radius", "Radius", 70, 5...150), .angle("rotation", "Rotation"), .angle("tilt", "Tilt", 12), .pct("shade", "Shading", 80)], .kernel("fxCylinder"), margin: { _ in 60 }),
        fx("push", "Liquify Push", .distort, "Drags part of the picture from one place to another like wet paint.", ["liquify", "smudge", "slim"], [
            .point("from", "From", 0.5, 0.5), .point("to", "To", 0.65, 0.5), .pct("radius", "Brush Radius", 35, 1...150), .pct("strength", "Strength", 100, 0...200), edgeChoice], .kernel("fxPush")),
        fx("warp", "Warp", .distort, "Bends the whole layer into a classic shape.", ["arc", "arch", "text warp", "bezier"], [
            .choice("style", "Shape", ["Arc", "Arch", "Bulge", "Flag", "Wave", "Fish", "Rise", "Inflate", "Squeeze", "Twist"]), .pct("bend", "Bend", 40, -100...100), .pct("horizontal", "Horizontal Taper", 0, -100...100),
            .pct("vertical", "Vertical Taper", 0, -100...100), .choice("axis", "Axis", ["Horizontal", "Vertical"]), .choice("edges", "Edges", ["Transparent", "Mirror", "Repeat Pixels", "Wrap"])], .kernel("fxWarp"), fills: true),
        fx("haze", "Heat Haze", .distort, "Rising shimmer from hot air.", ["mirage", "fire", "refraction"], [
            .px("amount", "Amount", 14, 0...150), .px("scale", "Scale", 90, 5...800), .pct("speed", "Speed", 100, 0...600), .pct("rise", "Fade Towards Top", 50), .px("blur", "Softness", 3, 0...40)], .kernel("fxHeatHaze")),
        fx("rain", "Rain on Glass", .distort, "Drops run down a fogged window and refract what is behind.", ["water drops", "wet lens"], [
            .pct("amount", "Amount", 65), .px("size", "Drop Size", 46, 8...250), .pct("speed", "Speed", 100, 0...500), .pct("refraction", "Refraction", 60, 0...200), .pct("fog", "Fogged Glass", 70), .seed()],
           .custom { c in let s = 7 * c.scale; return try c.run("fxRainGlass", c.src, aux: try c.gaussian(c.src, s, s)) }),
        fx("glass", "Glass Tiles", .distort, "Looks through square, hexagonal or ribbed glass.", ["refraction", "blocks", "reeded"], [
            .choice("shape", "Pattern", ["Squares", "Hexagons", "Ribbed"]), .px("size", "Size", 90, 4...800), .pct("refraction", "Refraction", 45, 0...200), .pct("bevel", "Bevel", 35), .px("blur", "Frost", 1, 0...40), .angle("angle", "Angle")], .kernel("fxGlassTiles")),
        fx("frosted", "Scatter", .distort, "Throws pixels around at random, like frosted glass.", ["frost", "grain", "disperse"], [
            .px("spread", "Spread", 18, 0...300), .px("grain", "Grain", 1, 0.5...40), .seed(), .toggle("animate", "New Pattern Every Frame", false), .pct("mix", "Keep Original", 0)], .kernel("fxFrosted")),
        fx("magnify", "Magnify", .distort, "Enlarges one area, like a loupe.", ["zoom", "loupe"], [
            .point("center", "Center"), .pct("size", "Size", 45, 1...200), .pct("zoom", "Zoom", 200, 20...1000), .choice("shape", "Shape", ["Circle", "Square"]), .pct("feather", "Feather", 0), .px("border", "Border", 4, 0...60), .color("color", "Border Color", 1, 1, 1)], .kernel("fxMagnify")),
        fx("stretch", "Pixel Stretch", .distort, "Holds one line of pixels and pulls it across the frame.", ["smear", "drag"], [
            .point("line", "Line Position", 0.6, 0.5), .angle("angle", "Direction"), .choice("mode", "Sides", ["One Side", "Both Sides"]), .pct("soft", "Ease", 0)], .kernel("fxPixelStretch")),
        fx("flow", "Fluid Warp", .distort, "Folds the picture along a swirling current, like marbled ink.", ["marble", "ink", "liquid", "curl"], [
            .px("amount", "Amount", 120, 0...1500), .px("scale", "Scale", 300, 20...2000), .int("steps", "Detail", 10, 1...24), .angle("evolution", "Evolution"), .pct("speed", "Auto Evolve", 15, 0...300), .seed()], .kernel("fxFlowWarp")),
        fx("flag", "Waving Cloth", .distort, "Moves and shades the layer like fabric in the wind.", ["flag", "banner"], [
            .pct("amplitude", "Amplitude", 50, 0...300), .s("waves", "Waves", 1.6, 0.1...10), .s("speed", "Speed", 1, 0...10), .pct("shade", "Shading", 60), .pct("pin", "Hold Left Edge", 100)], .kernel("fxFlag"), margin: { $0.d("amplitude") * 2 }),
        fx("tunnel", "Tunnel", .distort, "Endless flight through a tube lined with the picture.", ["infinite", "vortex"], [
            .pct("speed", "Speed", 40, -500...500), .angle("twist", "Twist"), .pct("depth", "Depth", 60, 5...400), .point("center", "Center"), .toggle("square", "Square Walls", false), .pct("fade", "Fade Distance", 70)], .kernel("fxTunnel")),
        fx("droste", "Infinite Spiral", .distort, "Nests the picture inside itself in a continuous spiral.", ["droste", "recursive"], [
            .pct("inner", "Copy Size", 30, 2...95), .int("arms", "Spiral Arms", 1, 0...4), .pct("zoom", "Zoom", 0, -1000...1000), .angle("rotation", "Rotation"), .point("center", "Center")], .kernel("fxDroste")),
        fx("split", "Split Open", .distort, "Tears the picture open between two points.", ["cc split", "rip"], [
            .point("a", "Start", 0.2, 0.5), .point("b", "End", 0.8, 0.5), .px("amount", "Opening", 60, 0...800)], .kernel("fxSplit")),
        fx("gravity", "Black Hole", .distort, "Bends light around a massive point, with an optional bright ring.", ["gravitational lens", "wormhole"], [
            .point("center", "Center"), .pct("size", "Size", 40, 1...150), .pct("ring", "Ring Brightness", 80, 0...300), .angle("twist", "Frame Drag", 20)], .kernel("fxGravity")),
        fx("slices", "Slice Offset", .distort, "Cuts the picture into strips and slides them apart.", ["strips", "shutter", "venetian"], [
            .px("width", "Strip Width", 70, 1...800), .px("amount", "Offset", 60, -2000...2000), .angle("angle", "Direction"), .choice("mode", "Pattern", ["Alternate", "Random", "Wave"]), .seed(), edgeChoice], .kernel("fxSlices")),
        fx("rings", "Ring Twist", .distort, "Cuts concentric rings and turns each one.", ["circles", "dial"], [
            .int("rings", "Rings", 8, 1...60), .angle("angle", "Angle", 45), .choice("mode", "Pattern", ["Alternate", "Progressive", "Random"]), .point("center", "Center")], .kernel("fxRings")),
        fx("reflection", "Water Reflection", .distort, "Mirrors the picture in rippling water below a horizon.", ["lake", "mirror", "floor"], [
            .pct("horizon", "Horizon", 60), .pct("opacity", "Opacity", 80), .px("ripple", "Ripple", 12, 0...150), .px("size", "Ripple Size", 60, 5...600), .pct("speed", "Speed", 60, 0...500), .pct("fade", "Fade", 50), .px("blur", "Blur", 10, 0...120)], .kernel("fxReflection"), fills: true),
    ]
}
