import Foundation

// MARK: - Paint

public struct GradientStop: Codable, Hashable, Sendable {
    public var position: Double
    public var color: [Double]
    public init(_ position: Double, _ color: [Double]) { self.position = position; self.color = color }
}

public enum PaintKind: Int, Codable, CaseIterable, Sendable {
    case none, solid, linearGradient, radialGradient
    public var title: String { ["None", "Solid", "Linear", "Radial"][rawValue] }
}

public struct Paint: Codable, Hashable, Sendable {
    public var kind: PaintKind
    public var color: Property
    public var stops: [GradientStop]
    /// Gradient ends as fractions of the shape's bounds.
    public var start: Property
    public var end: Property
    public var opacity = Property(100)

    public init(kind: PaintKind = .solid, color: [Double] = [1, 1, 1, 1],
                stops: [GradientStop] = [GradientStop(0, [1, 1, 1, 1]), GradientStop(1, [0.35, 0.35, 0.4, 1])]) {
        self.kind = kind; self.color = Property(color); self.stops = stops
        start = Property([0.5, 0]); end = Property([0.5, 1])
    }
}

public struct Stroke: Codable, Hashable, Sendable {
    public enum Cap: Int, Codable, CaseIterable, Sendable { case butt, round, square; public var title: String { ["Butt", "Round", "Square"][rawValue] } }
    public enum Join: Int, Codable, CaseIterable, Sendable { case miter, round, bevel; public var title: String { ["Miter", "Round", "Bevel"][rawValue] } }
    public var paint: Paint
    public var width: Property
    public var cap: Cap = .round
    public var join: Join = .round
    /// Dash and gap lengths. A dash of 0 draws a solid line.
    public var dash = Property([0, 0])
    public var dashOffset = Property(0)
    /// Drawn behind the fill when true.
    public var isBehindFill = false
    public init(paint: Paint = Paint(), width: Double = 0) { self.paint = paint; self.width = Property(width) }
}

// MARK: - Text

public enum TextAlignment: Int, Codable, CaseIterable, Sendable { case leading, center, trailing, justified }

public enum SelectorUnit: Int, Codable, CaseIterable, Sendable {
    case characters, charactersExcludingSpaces, words, lines
    public var title: String { ["Characters", "Characters, no spaces", "Words", "Lines"][rawValue] }
}

public enum SelectorShape: Int, Codable, CaseIterable, Sendable {
    case square, rampUp, rampDown, triangle, round, smooth
    public var title: String { ["Square", "Ramp Up", "Ramp Down", "Triangle", "Round", "Smooth"][rawValue] }
}

/// Chooses which characters an animator affects, and by how much.
public struct TextSelector: Codable, Hashable, Sendable {
    public enum Kind: Int, Codable, CaseIterable, Sendable { case range, wiggly; public var title: String { ["Range", "Wiggly"][rawValue] } }
    public var kind: Kind = .range
    public var unit: SelectorUnit = .characters
    public var shape: SelectorShape = .square
    /// Percent of the text.
    public var start = Property(0)
    public var end = Property(100)
    public var offset = Property(0)
    public var amount = Property(100)
    public var easeHigh = Property(0)
    public var easeLow = Property(0)
    public var smoothness = Property(100)
    public var randomizesOrder = false
    public var seed = 1
    /// Wiggly only.
    public var wigglesPerSecond = Property(2)
    /// Wiggly only. 0 moves every character on its own, 100 moves them together.
    public var correlation = Property(50)
    public init() {}
}

/// Offsets applied to selected characters. Each starts neutral, so only changed values have an effect.
public struct TextAnimator: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var name: String
    public var selector = TextSelector()
    public var position = Property([0, 0, 0])
    public var anchor = Property([0, 0])
    public var scale = Property([100, 100])
    public var rotation = Property([0, 0, 0])
    public var skew = Property(0)
    public var opacity = Property(100)
    public var tracking = Property(0)
    public var baselineShift = Property(0)
    public var blur = Property(0)
    public var strokeWidth = Property(0)
    public var fillHue = Property(0)
    public var fillColor: Property?
    /// Shifts characters through the alphabet, for decode effects.
    public var characterOffset = Property(0)
    public init(name: String) { self.name = name }
}

public struct TextPathOptions: Codable, Hashable, Sendable {
    public var path: AnimatedPath
    public var firstMargin = Property(0)
    public var isPerpendicular = true
    public var isReversed = false
    public init(path: BezierPath) { self.path = AnimatedPath(path) }
}

public struct TextWarp: Codable, Hashable, Sendable {
    public enum Style: Int, Codable, CaseIterable, Sendable {
        case none, arc, arch, bulge, flag, wave, fish, rise, inflate, squeeze, twist
        public var title: String { ["None", "Arc", "Arch", "Bulge", "Flag", "Wave", "Fish", "Rise", "Inflate", "Squeeze", "Twist"][rawValue] }
    }
    public var style: Style = .none
    public var bend = Property(50)
    public var horizontal = Property(0)
    public var vertical = Property(0)
    public init() {}
}

public struct TextShadow: Codable, Hashable, Sendable {
    public var isEnabled = false
    public var color = Property([0, 0, 0, 1])
    public var opacity = Property(60)
    public var angle = Property(135)
    public var distance = Property(12)
    public var softness = Property(16)
    public init() {}
}

public struct TextContent: Codable, Hashable, Sendable {
    public struct TimedString: Codable, Hashable, Sendable {
        public var time: Double
        public var string: String
        public init(time: Double, string: String) { self.time = time; self.string = string }
    }

    public var string: String
    /// Source text changes, each held until the next.
    public var timedStrings: [TimedString] = []
    public var fontName: String
    public var fontAssetID: UUID?
    public var size: Property
    public var tracking = Property(0)
    /// Percent of the font size.
    public var lineSpacing = Property(120)
    public var alignment: TextAlignment = .center
    /// Text wraps to this width. 0 keeps it on one line per paragraph.
    public var boxWidth = Property(0)
    public var isAllCaps = false
    public var fill = Paint()
    public var strokes: [Stroke] = []
    public var shadow = TextShadow()
    public var animators: [TextAnimator] = []
    public var pathOptions: TextPathOptions?
    public var warp = TextWarp()

    public init(string: String, fontName: String = "HelveticaNeue-Bold", size: Double = 120) {
        self.string = string; self.fontName = fontName; self.size = Property(size)
    }

    public func string(at time: Double) -> String {
        let s = timedStrings.last { $0.time <= time + 1e-6 }?.string ?? string
        return isAllCaps ? s.uppercased() : s
    }
}

// MARK: - 3D text

public enum MaterialStyle: Int, Codable, CaseIterable, Sendable {
    case matte, plastic, chrome, gold, brushedSteel, glass, neon
    public var title: String { ["Matte", "Plastic", "Chrome", "Gold", "Brushed Steel", "Glass", "Neon"][rawValue] }
}

public struct Text3DContent: Codable, Hashable, Sendable {
    public var string: String
    public var fontName: String
    public var fontAssetID: UUID?
    public var size = Property(200)
    public var tracking = Property(0)
    public var depth = Property(60)
    public var bevelSize = Property(4)
    public var bevelSegments = 3
    public var frontMaterial: MaterialStyle = .chrome
    public var sideMaterial: MaterialStyle = .chrome
    public var frontColor = Property([1, 1, 1, 1])
    public var sideColor = Property([0.7, 0.7, 0.75, 1])
    public var roughness = Property(15)
    public var reflection = Property(100)
    /// Turns the reflected surroundings, which sweeps highlights across the letters.
    public var environmentRotation = Property(0)
    public var environmentAssetID: UUID?
    public init(string: String, fontName: String = "HelveticaNeue-Bold") { self.string = string; self.fontName = fontName }
}

// MARK: - Shapes

public enum ShapeGeometry: Codable, Hashable, Sendable {
    case rectangle(size: Property, radius: Property)
    case ellipse(size: Property)
    case polygon(sides: Property, radius: Property, roundness: Property)
    case star(points: Property, outer: Property, inner: Property, roundness: Property)
    case path(AnimatedPath)

    public var title: String {
        switch self {
        case .rectangle: return "Rectangle"
        case .ellipse: return "Ellipse"
        case .polygon: return "Polygon"
        case .star: return "Star"
        case .path: return "Path"
        }
    }
}

public struct TrimPath: Codable, Hashable, Sendable {
    public var isEnabled = false
    public var start = Property(0)
    public var end = Property(100)
    /// Degrees around the path.
    public var offset = Property(0)
    public init() {}
}

public struct Repeater: Codable, Hashable, Sendable {
    public var isEnabled = false
    public var copies = Property(3)
    public var offset = Property(0)
    public var position = Property([100, 0])
    public var scale = Property([100, 100])
    public var rotation = Property(0)
    public var startOpacity = Property(100)
    public var endOpacity = Property(100)
    public init() {}
}

public struct ShapeItem: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var name: String
    public var isVisible = true
    public var geometry: ShapeGeometry
    public var position = Property([0, 0])
    public var scale = Property([100, 100])
    public var rotation = Property(0)
    public var opacity = Property(100)
    public var fill: Paint
    public var stroke = Stroke()
    public var usesEvenOddFill = false
    public var trim = TrimPath()
    public var repeater = Repeater()
    public var roundCorners = Property(0)
    /// Positive grows the outline, negative shrinks it.
    public var offsetPath = Property(0)
    public var puckerBloat = Property(0)
    /// Size and detail per segment.
    public var zigZag = Property([0, 4])
    public var twist = Property(0)
    /// Size, detail and wiggles per second.
    public var wigglePath = Property([0, 4, 2])

    public init(name: String, geometry: ShapeGeometry, fill: Paint = Paint()) {
        self.name = name; self.geometry = geometry; self.fill = fill
    }
}

public struct ShapeContent: Codable, Hashable, Sendable {
    /// First item is drawn on top.
    public var items: [ShapeItem]
    public init(items: [ShapeItem]) { self.items = items }
}

// MARK: - Particles

public struct ParticleContent: Codable, Hashable, Sendable {
    public enum Emitter: Int, Codable, CaseIterable, Sendable {
        case point, line, box, sphere, disc, grid
        public var title: String { ["Point", "Line", "Box", "Sphere", "Disc", "Grid"][rawValue] }
    }
    public enum Sprite: Int, Codable, CaseIterable, Sendable {
        case dot, softGlow, star, streak, smoke, snowflake, square, ring, confetti
        public var title: String { ["Dot", "Soft Glow", "Star", "Streak", "Smoke", "Snowflake", "Square", "Ring", "Confetti"][rawValue] }
    }

    public var emitter: Emitter = .box
    public var sprite: Sprite = .softGlow
    public var seed = 1
    /// Seconds of motion already simulated at the first frame.
    public var preRoll = Property(3)
    public var rate = Property(120)
    public var life = Property(3)
    public var lifeRandom = Property(30)
    public var emitterPosition = Property([0, 0, 0])
    public var emitterSize = Property([600, 300, 300])
    public var speed = Property(60)
    public var speedRandom = Property(50)
    /// Direction in degrees around the screen. 0 points up.
    public var direction = Property(0)
    public var spread = Property(360)
    public var gravity = Property([0, 0, 0])
    public var wind = Property([0, 0, 0])
    public var drag = Property(0)
    public var turbulence = Property(20)
    public var turbulenceScale = Property(200)
    public var turbulenceSpeed = Property(50)
    public var size = Property(14)
    public var sizeRandom = Property(60)
    /// Size at birth, middle and death, as percent.
    public var sizeOverLife = Property([20, 100, 0])
    public var opacity = Property(100)
    /// Opacity at birth, middle and death, as percent.
    public var opacityOverLife = Property([0, 100, 0])
    public var twinkle = Property(0)
    public var spin = Property(0)
    public var startColor = Property([1, 1, 1, 1])
    public var endColor = Property([1, 0.8, 0.5, 1])
    public var isAdditive = true
    public init() {}
}

public extension ParticleContent {
    /// Starting points with physically different behaviour, all fully editable afterwards.
    static let presets: [(name: String, content: ParticleContent)] = [
        ("Dust", make { $0.sprite = .softGlow; $0.rate = p(55); $0.life = p(6); $0.size = p(22); $0.sizeRandom = p(75); $0.speed = p(12); $0.turbulence = p(60); $0.opacity = p(75); $0.emitterSize = Property([1200, 1200, 800]) }),
        ("Snow", make { $0.sprite = .snowflake; $0.emitter = .line; $0.rate = p(160); $0.life = p(8); $0.preRoll = p(8); $0.size = p(16); $0.speed = p(20); $0.gravity = Property([0, 34, 0]); $0.turbulence = p(70); $0.turbulenceScale = p(320); $0.spin = p(40); $0.emitterPosition = Property([0, -1000, 0]); $0.emitterSize = Property([1800, 0, 900]); $0.sizeOverLife = Property([100, 100, 100]); $0.isAdditive = false; $0.endColor = Property([1, 1, 1, 1]) }),
        ("Rain", make { $0.sprite = .streak; $0.emitter = .line; $0.rate = p(500); $0.life = p(1.1); $0.size = p(26); $0.speed = p(1900); $0.speedRandom = p(15); $0.direction = p(176); $0.spread = p(2); $0.turbulence = p(0); $0.opacity = p(40); $0.emitterPosition = Property([0, -1050, 0]); $0.emitterSize = Property([2000, 0, 1000]); $0.sizeOverLife = Property([100, 100, 100]); $0.startColor = Property([0.75, 0.85, 1, 1]); $0.endColor = Property([0.75, 0.85, 1, 1]) }),
        ("Smoke", make { $0.sprite = .smoke; $0.emitter = .point; $0.rate = p(28); $0.life = p(4.5); $0.size = p(260); $0.speed = p(120); $0.direction = p(0); $0.spread = p(28); $0.drag = p(35); $0.turbulence = p(60); $0.sizeOverLife = Property([20, 70, 130]); $0.opacity = p(22); $0.spin = p(20); $0.isAdditive = false; $0.startColor = Property([0.75, 0.75, 0.78, 1]); $0.endColor = Property([0.35, 0.35, 0.38, 1]) }),
        ("Embers", make { $0.sprite = .softGlow; $0.emitter = .line; $0.rate = p(110); $0.life = p(3.5); $0.size = p(24); $0.sizeRandom = p(75); $0.speed = p(240); $0.direction = p(0); $0.spread = p(50); $0.turbulence = p(140); $0.twinkle = p(50); $0.emitterPosition = Property([0, 900, 0]); $0.emitterSize = Property([1200, 0, 400]); $0.startColor = Property([1, 0.75, 0.3, 1]); $0.endColor = Property([1, 0.15, 0.02, 1]) }),
        ("Sparkles", make { $0.sprite = .star; $0.rate = p(60); $0.life = p(1.2); $0.size = p(70); $0.speed = p(8); $0.twinkle = p(80); $0.spin = p(50); $0.emitterSize = Property([900, 900, 0]) }),
        ("Burst", make { $0.sprite = .streak; $0.emitter = .point; $0.rate = Property([900], keyframes: [Keyframe(time: 0, value: [2400], outgoing: .hold), Keyframe(time: 0.1, value: [0])]); $0.preRoll = p(0); $0.life = p(1.4); $0.size = p(18); $0.speed = p(1100); $0.drag = p(75); $0.gravity = Property([0, 420, 0]); $0.turbulence = p(0); $0.startColor = Property([1, 0.95, 0.8, 1]); $0.endColor = Property([1, 0.4, 0.1, 1]) }),
        ("Confetti", make { $0.sprite = .confetti; $0.emitter = .line; $0.rate = p(110); $0.life = p(5); $0.size = p(24); $0.speed = p(80); $0.direction = p(180); $0.spread = p(70); $0.gravity = Property([0, 160, 0]); $0.drag = p(30); $0.turbulence = p(90); $0.spin = p(260); $0.sizeOverLife = Property([100, 100, 100]); $0.opacityOverLife = Property([100, 100, 100]); $0.emitterPosition = Property([0, -1000, 0]); $0.emitterSize = Property([1200, 0, 300]); $0.isAdditive = false }),
        ("Starfield", make { $0.sprite = .softGlow; $0.rate = p(300); $0.life = p(7); $0.preRoll = p(7); $0.size = p(20); $0.speed = p(0); $0.wind = Property([0, 0, -320]); $0.turbulence = p(0); $0.twinkle = p(35); $0.emitterPosition = Property([0, 0, 1800]); $0.emitterSize = Property([4200, 4200, 600]); $0.sizeOverLife = Property([60, 100, 100]) }),
    ]

    /// Presets are designed for a tall 1080 by 1920 frame. This moves emitters on the edges to the edges of another frame.
    func fitted(to size: Vec2) -> ParticleContent {
        var c = self
        let k = Vec2(size.x / 1080, size.y / 1920), unit = min(size.x, size.y) / 1080
        c.emitterPosition.mapValues { [$0[0] * k.x, $0[1] * k.y, $0[2] * unit] }
        c.emitterSize.mapValues { [$0[0] * k.x, $0[1] * k.y, $0[2] * unit] }
        for path in [\ParticleContent.size, \.speed, \.turbulence, \.turbulenceScale] { c[keyPath: path].mapValues { [$0[0] * unit] } }
        c.gravity.mapValues { $0.map { $0 * unit } }
        c.wind.mapValues { $0.map { $0 * unit } }
        return c
    }

    private static func p(_ v: Double) -> Property { Property(v) }
    private static func make(_ change: (inout ParticleContent) -> Void) -> ParticleContent { var c = ParticleContent(); change(&c); return c }
}
