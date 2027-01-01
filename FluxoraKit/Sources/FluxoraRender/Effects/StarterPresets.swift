import Foundation
import FluxoraCore

/// Presets that come with the app. They are built from the same parts a user has, so each can be taken apart and changed.
public enum StarterPresets {
    public static let all: [Preset] = looks + shakes + transitions + styles + texts + velocities

    // MARK: Helpers

    /// An effect with some of its values set. Names are checked by a test, so a renamed control cannot go unnoticed.
    static func fx(_ id: String, _ values: [String: [Double]] = [:], _ moving: [String: Property] = [:]) -> EffectInstance {
        guard let spec = EffectCatalog.spec(id) else { return EffectInstance(typeID: id, name: id, params: [:]) }
        var e = spec.makeInstance()
        for (k, v) in values { e.params[k] = Property(v) }
        for (k, p) in moving { e.params[k] = p }
        return e
    }

    private static func make(_ name: String, _ kind: PresetKind, _ effects: [EffectInstance]) -> Preset {
        var p = Preset(name: name, kind: kind)
        p.effects = effects
        p.sourceDuration = 1
        return p
    }

    /// Moves from one value to another and settles gently.
    static func settle(_ from: [Double], _ to: [Double], from start: Double = 0, over length: Double, rush: Double = 2.4) -> Property {
        let speed = zip(from, to).map { ($1 - $0) / length * rush }
        return Property(to, keyframes: [
            Keyframe(time: start, value: from, incoming: .bezier, outgoing: .bezier, easeIn: from.map { _ in .easy }, easeOut: speed.map { Ease(speed: $0, influence: 0.25) }),
            Keyframe(time: start + length, value: to, incoming: .bezier, outgoing: .bezier, easeIn: to.map { _ in Ease(speed: 0, influence: 0.7) }, easeOut: to.map { _ in .easy }),
        ])
    }

    // MARK: Color

    private static let looks: [Preset] = [
        make("Blockbuster", .color, [fx("grade.tealorange"), fx("grade.filmic", ["contrast": [18], "toe": [8]]), fx("grade.vignette", ["amount": [35]])]),
        make("Warm Film", .color, [fx("grade.film", ["stock": [1], "warmth": [18], "fade": [14]]), fx("glow.halation", ["amount": [45]]), fx("grade.grain", ["amount": [35]])]),
        make("Night Drive", .color, [fx("grade.cyber"), fx("glow.bloom", ["intensity": [55], "radius": [70]]), fx("detail.clarity", ["amount": [30]])]),
        make("Faded Memory", .color, [fx("grade.vintage", ["fade": [70]]), fx("glow.diffusion"), fx("grade.grain", ["amount": [50], "size": [2.4]])]),
        make("Crisp Monochrome", .color, [fx("grade.noir", ["contrast": [45], "crush": [12]]), fx("detail.clarity", ["amount": [55]]), fx("grade.grain", ["amount": [25], "color": [0]])]),
        make("Clean Punch", .color, [fx("color.saturation", ["vibrance": [55]]), fx("grade.filmic", ["contrast": [22], "toe": [5]]), fx("detail.clarity", ["amount": [35]]), fx("detail.sharpen", ["amount": [30]])]),
        make("Golden Evening", .color, [fx("grade.golden"), fx("glow.halation", ["amount": [35], "warmth": [75]])]),
        make("Cold Morning", .color, [fx("grade.winter", ["frost": [40]]), fx("detail.dehaze"), fx("grade.vignette", ["amount": [25]])]),
    ]

    // MARK: Shake

    private static let shakes: [Preset] = [
        make("Bass Hit", .shake, [fx("shake.impact", ["strength": [150], "zoom": [16], "length": [0.55]]), fx("glitch.split", [:], ["amount": settle([46], [0], over: 0.45)])]),
        make("Heavy Landing", .shake, [fx("shake.impact", ["strength": [220], "angle": [0], "rotation": [1.5], "frequency": [9], "length": [0.9]]), fx("blur.directional", ["angle": [90]], ["length": settle([90], [0], over: 0.3)])]),
        make("Documentary", .shake, [fx("shake.handheld", ["amount": [75], "walk": [20]])]),
        make("Walking Camera", .shake, [fx("shake.handheld", ["amount": [110], "walk": [80], "pace": [1.8], "cover": [7]])]),
        make("Engine Rumble", .shake, [fx("shake.vibrate", ["x": [5], "y": [9], "rotation": [0.25]]), fx("shake.drift", ["x": [18], "y": [10], "period": [6]])]),
        make("Panic", .shake, [fx("shake.camera", ["x": [85], "y": [70], "rotation": [4], "frequency": [11], "rough": [45]]), fx("shake.channels", ["amount": [18]])]),
        make("Floating", .shake, [fx("shake.drift", ["x": [55], "y": [38], "period": [9], "rotation": [2]])]),
        make("Club Beat", .shake, [fx("shake.pulse", ["amount": [14]]), fx("shake.channels", ["amount": [10], "frequency": [4]])]),
    ]

    // MARK: Transitions

    private static func arrive(_ id: String, _ values: [String: [Double]] = [:], over length: Double = 0.55) -> EffectInstance {
        let signed = EffectCatalog.signedTransitions.contains(id)
        return fx(id, values, ["completion": settle([signed ? -100 : 100], [0], over: length)])
    }

    private static let transitions: [Preset] = [
        make("Zoom and Slide In", .transition, [arrive("transition.move", ["zoom": [2.6], "x": [-80]])]),
        make("Whip In with Color Split", .transition, [arrive("transition.slide", ["zoom": [15]], over: 0.45), fx("glitch.split", [:], ["amount": settle([60], [0], over: 0.5)])]),
        make("Spin In", .transition, [arrive("transition.spin", ["angle": [180], "zoom": [2]], over: 0.65)]),
        make("Lens Punch In", .transition, [arrive("transition.lens"), fx("glow.bloom", [:], ["intensity": settle([160], [0], over: 0.6)])]),
        make("Flash In", .transition, [arrive("transition.flash", ["bright": [180]], over: 0.4)]),
        make("Burn In", .transition, [arrive("transition.burn", [:], over: 0.9)]),
        make("Glitch In", .transition, [arrive("transition.glitch", [:], over: 0.45), fx("glitch.digital", [:], ["strength": settle([80], [0], over: 0.6)])]),
        make("Blur In", .transition, [arrive("transition.blurdissolve", [:], over: 0.8)]),
    ]

    // MARK: Styles

    private static let styles: [Preset] = [
        make("Dream Glow", .effects, [fx("glow.deep", ["exposure": [60], "radius": [420]]), fx("glow.diffusion")]),
        make("Old Tape", .effects, [fx("glitch.vhs"), fx("glitch.crt", ["curve": [25], "maskAmount": [25]]), fx("time.posterize", ["rate": [25]])]),
        make("Signal Trouble", .effects, [fx("glitch.digital", ["rate": [3]]), fx("glitch.split", ["amount": [10]]), fx("glitch.scanlines", ["dark": [30]])]),
        make("Cinema Bars", .effects, [fx("grade.filmic", ["contrast": [15]]), fx("utility.letterbox", ["ratio": [2.39]])]),
        make("Neon Outline", .effects, [fx("stylize.stroke", ["width": [5], "color": [0.35, 0.95, 1, 1]]), fx("glow.outer", ["color": [0.1, 0.7, 1, 1], "size": [60]])]),
        make("Sticker", .effects, [fx("stylize.stroke", ["width": [14]]), fx("stylize.shadow", ["distance": [14], "soft": [18], "opacity": [45]])]),
        make("Chrome Letters", .effects, [fx("generate.ramp"), fx("stylize.bevel", ["size": [10], "shine": [90]]), fx("glow.sweep", ["intensity": [140]], ["position": Property([0], keyframes: [Keyframe(time: 0, value: [0]), Keyframe(time: 1.4, value: [100])], after: .cycle)])]),
        make("Stop Motion", .effects, [fx("time.posterize", ["rate": [10]]), fx("shake.stopmotion")]),
        make("Ghost Trail", .effects, [fx("time.echo", ["count": [8], "decay": [70]]), fx("glow.bloom", ["intensity": [40]])]),
    ]

    // MARK: Text

    private static func text(_ name: String, unit: SelectorUnit = .characters, shape: SelectorShape = .rampUp, over length: Double = 1, random: Bool = false, _ change: (inout TextAnimator) -> Void) -> Preset {
        var a = TextAnimator(name: name)
        a.selector.unit = unit; a.selector.shape = shape; a.selector.randomizesOrder = random
        let ends = Ease(speed: 200 / length, influence: 0.3)
        a.selector.offset = Property([-100], keyframes: [
            Keyframe(time: 0, value: [-100], incoming: .bezier, outgoing: .bezier, easeIn: [.easy], easeOut: [ends]),
            Keyframe(time: length, value: [100], incoming: .bezier, outgoing: .bezier, easeIn: [Ease(speed: 0, influence: 0.6)], easeOut: [.easy]),
        ])
        change(&a)
        var p = Preset(name: name, kind: .text)
        p.animators = [a]; p.sourceDuration = length
        return p
    }

    private static let texts: [Preset] = [
        text("Typewriter", shape: .square, over: 1.4) { a in
            a.opacity = Property(0); a.selector.smoothness = Property(0); a.selector.offset = Property(0)
            a.selector.start = Property([0], keyframes: [Keyframe(time: 0, value: [0]), Keyframe(time: 1.4, value: [100])])
        },
        text("Fade by Letter") { $0.opacity = Property(0) },
        text("Rise by Word", unit: .words) { $0.opacity = Property(0); $0.position = Property([0, 110, 0]) },
        text("Drop In") { $0.opacity = Property(0); $0.position = Property([0, -180, 0]); $0.rotation = Property([0, 0, -25]) },
        text("Pop") { $0.scale = Property([0, 0]); $0.selector.easeLow = Property(60) },
        text("Word Slam", unit: .words, over: 0.9) { $0.scale = Property([420, 420]); $0.opacity = Property(0); $0.blur = Property(18) },
        text("Blur In", over: 1.3) { $0.blur = Property(40); $0.opacity = Property(0) },
        text("Spread Out", unit: .lines, over: 1.4) { $0.tracking = Property(420); $0.opacity = Property(0) },
        text("Flip Up") { $0.rotation = Property([90, 0, 0]); $0.opacity = Property(0) },
        text("Spin In") { $0.rotation = Property([0, 0, 220]); $0.scale = Property([0, 0]) },
        text("Decode", over: 1.6) { $0.characterOffset = Property(18); $0.fillHue = Property(90) },
        text("Random Fade", random: true) { $0.opacity = Property(0) },
        text("Line by Line", unit: .lines, over: 1.2) { $0.position = Property([-260, 0, 0]); $0.opacity = Property(0) },
        text("Nervous", shape: .square) { a in
            a.selector.kind = .wiggly; a.selector.offset = Property(0); a.selector.wigglesPerSecond = Property(9); a.selector.correlation = Property(10)
            a.position = Property([6, 8, 0]); a.rotation = Property([0, 0, 5])
        },
        text("Gentle Wave", shape: .square) { a in
            a.selector.kind = .wiggly; a.selector.offset = Property(0); a.selector.wigglesPerSecond = Property(0.9); a.selector.correlation = Property(75)
            a.position = Property([0, 26, 0])
        },
    ]

    // MARK: Velocity

    private static func velocity(_ name: String, _ points: [(Double, Double)], over length: Double) -> Preset {
        var r = Retime()
        r.mode = .speed
        let keys = points.map { Keyframe(time: $0.0 * length, value: [$0.1], incoming: .bezier, outgoing: .bezier) }
        r.speed = Property([100], keyframes: keys)
        var p = Preset(name: name, kind: .velocity)
        p.retime = r; p.sourceDuration = length
        return p
    }

    private static let velocities: [Preset] = [
        velocity("Snap to Slow", [(0, 600), (0.25, 18), (1, 18)], over: 2),
        velocity("Double Hit", [(0, 100), (0.12, 700), (0.28, 30), (0.5, 30), (0.62, 700), (0.78, 30), (1, 100)], over: 2.5),
        velocity("Breathe", [(0, 140), (0.5, 35), (1, 140)], over: 3),
        velocity("Rewind Snap", [(0, 100), (0.4, 0), (0.55, -500), (0.75, 0), (1, 200)], over: 2.5),
    ]
}
