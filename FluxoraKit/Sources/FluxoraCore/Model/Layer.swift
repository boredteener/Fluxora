import Foundation

public enum BlendMode: Int, Codable, CaseIterable, Sendable {
    case normal, dissolve
    case darken, multiply, colorBurn, linearBurn, darkerColor
    case lighten, screen, colorDodge, add, lighterColor
    case overlay, softLight, hardLight, vividLight, linearLight, pinLight, hardMix
    case difference, exclusion, subtract, divide
    case hue, saturation, color, luminosity
    case stencilAlpha, stencilLuma, silhouetteAlpha, silhouetteLuma, alphaAdd

    public var title: String {
        switch self {
        case .normal: return "Normal"
        case .dissolve: return "Dissolve"
        case .darken: return "Darken"
        case .multiply: return "Multiply"
        case .colorBurn: return "Color Burn"
        case .linearBurn: return "Linear Burn"
        case .darkerColor: return "Darker Color"
        case .lighten: return "Lighten"
        case .screen: return "Screen"
        case .colorDodge: return "Color Dodge"
        case .add: return "Add"
        case .lighterColor: return "Lighter Color"
        case .overlay: return "Overlay"
        case .softLight: return "Soft Light"
        case .hardLight: return "Hard Light"
        case .vividLight: return "Vivid Light"
        case .linearLight: return "Linear Light"
        case .pinLight: return "Pin Light"
        case .hardMix: return "Hard Mix"
        case .difference: return "Difference"
        case .exclusion: return "Exclusion"
        case .subtract: return "Subtract"
        case .divide: return "Divide"
        case .hue: return "Hue"
        case .saturation: return "Saturation"
        case .color: return "Color"
        case .luminosity: return "Luminosity"
        case .stencilAlpha: return "Stencil Alpha"
        case .stencilLuma: return "Stencil Luma"
        case .silhouetteAlpha: return "Silhouette Alpha"
        case .silhouetteLuma: return "Silhouette Luma"
        case .alphaAdd: return "Alpha Add"
        }
    }

    public static let groups: [(String, [BlendMode])] = [
        ("Basic", [.normal, .dissolve]),
        ("Darken", [.darken, .multiply, .colorBurn, .linearBurn, .darkerColor]),
        ("Lighten", [.lighten, .screen, .colorDodge, .add, .lighterColor]),
        ("Contrast", [.overlay, .softLight, .hardLight, .vividLight, .linearLight, .pinLight, .hardMix]),
        ("Invert", [.difference, .exclusion, .subtract, .divide]),
        ("Component", [.hue, .saturation, .color, .luminosity]),
        ("Matte", [.stencilAlpha, .stencilLuma, .silhouetteAlpha, .silhouetteLuma, .alphaAdd]),
    ]
}

public enum MatteMode: Int, Codable, CaseIterable, Sendable {
    case alpha, alphaInverted, luma, lumaInverted
    public var title: String {
        switch self {
        case .alpha: return "Alpha"
        case .alphaInverted: return "Alpha Inverted"
        case .luma: return "Luma"
        case .lumaInverted: return "Luma Inverted"
        }
    }
}

public struct MatteLink: Codable, Hashable, Sendable {
    public var layerID: UUID
    public var mode: MatteMode
    public init(layerID: UUID, mode: MatteMode = .alpha) { self.layerID = layerID; self.mode = mode }
}

public enum MaskMode: Int, Codable, CaseIterable, Sendable {
    case add, subtract, intersect, difference, lighten, darken, none
    public var title: String {
        switch self {
        case .add: return "Add"
        case .subtract: return "Subtract"
        case .intersect: return "Intersect"
        case .difference: return "Difference"
        case .lighten: return "Lighten"
        case .darken: return "Darken"
        case .none: return "None"
        }
    }
}

public struct Mask: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var name: String
    public var path: AnimatedPath
    public var mode: MaskMode = .add
    public var isInverted = false
    /// Separate horizontal and vertical feather, in layer pixels.
    public var feather = Property([0, 0])
    public var expansion = Property(0)
    public var opacity = Property(100)
    public init(name: String, path: BezierPath) { self.name = name; self.path = AnimatedPath(path) }
}

public struct Transform: Codable, Hashable, Sendable {
    public var anchor: Property
    public var position: Property
    /// Used instead of `position` when each axis has its own keyframes.
    public var positionX: Property
    public var positionY: Property
    public var positionZ: Property
    public var separatesPosition = false
    public var scale = Property([100, 100, 100])
    public var orientation = Property([0, 0, 0])
    public var rotationX = Property(0)
    public var rotationY = Property(0)
    public var rotation = Property(0)
    public var opacity = Property(100)

    public init(anchor: [Double] = [0, 0, 0], position: [Double] = [0, 0, 0]) {
        self.anchor = Property(anchor)
        self.position = Property(position)
        positionX = Property(position[0]); positionY = Property(position[1]); positionZ = Property(position[2])
    }

    public mutating func setSeparatesPosition(_ separate: Bool, at time: Double) {
        guard separate != separatesPosition else { return }
        if separate {
            func axis(_ d: Int) -> Property {
                Property([position.base[d]], keyframes: position.keyframes.map { k in
                    Keyframe(time: k.time, value: [k.value[d]], incoming: k.incoming, outgoing: k.outgoing,
                             easeIn: [k.ease(in: d)], easeOut: [k.ease(out: d)], isContinuous: k.isContinuous)
                }, before: position.before, after: position.after)
            }
            // A curved path cannot be split by handles alone, so bake it to dense keyframes first.
            if position.usesMotionPath, position.keyframes.count > 1 { position = position.baked(step: 1.0 / 15) }
            positionX = axis(0); positionY = axis(1); positionZ = axis(2)
        } else {
            let times = Set((positionX.keyframes + positionY.keyframes + positionZ.keyframes).map(\.time)).sorted()
            var joined = Property([positionX.scalar(at: time), positionY.scalar(at: time), positionZ.scalar(at: time)])
            let axes = [positionX, positionY, positionZ]
            for t in times {
                let keys = axes.map { $0.keyframe(near: t) }
                let any = keys.compactMap { $0 }.first
                joined.replaceKeyframes(joined.keyframes + [Keyframe(
                    time: t, value: axes.map { $0.scalar(at: t) }, incoming: any?.incoming ?? .linear, outgoing: any?.outgoing ?? .linear,
                    easeIn: keys.map { $0?.ease(in: 0) ?? .easy }, easeOut: keys.map { $0?.ease(out: 0) ?? .easy })])
            }
            position = joined
        }
        separatesPosition = separate
    }
}

public extension Property {
    /// Replaces curves with evenly spaced keyframes that follow the same motion.
    func baked(step: Double) -> Property {
        guard let a = keyframes.first?.time, let b = keyframes.last?.time, b > a else { return self }
        let n = max(1, Int(((b - a) / step).rounded(.up)))
        var p = Property(base, keyframes: (0...n).map {
            let t = a + (b - a) * Double($0) / Double(n)
            return Keyframe(time: t, value: value(at: t))
        }, before: before, after: after)
        p.apply(.smooth, to: Set(p.keyframes.map(\.id)))
        return p
    }
}

/// How in-between source frames are made when a clip is retimed.
public enum FrameInterpolation: Int, Codable, CaseIterable, Sendable {
    case nearest, blend, flow, neuralFlow, systemML
    public var title: String {
        switch self {
        case .nearest: return "Off"
        case .blend: return "Frame Blend"
        case .flow: return "FlowMotion"
        case .neuralFlow: return "FlowMotion Neural"
        case .systemML: return "FlowMotion ML"
        }
    }
    public var explanation: String {
        switch self {
        case .nearest: return "Shows the closest real frame. Sharp, but slow motion looks stepped."
        case .blend: return "Cross-dissolves neighbouring frames. Cheap and soft."
        case .flow: return "Tracks motion on the GPU and builds new frames. Works on every supported iPhone."
        case .neuralFlow: return "Uses the Vision neural network to track motion. Slower, better on faces and limbs."
        case .systemML: return "Apple's machine learning interpolator. Needs iOS 26 and a supported iPhone."
        }
    }
}

public struct FlowSettings: Codable, Hashable, Sendable {
    /// 0 draft, 1 standard, 2 high, 3 best. Controls motion search resolution and refinement.
    public var quality = 1
    /// 0...100. How strongly neighbouring motion is encouraged to agree.
    public var smoothness = 50.0
    /// 0...100. Fades unreliable areas back to real pixels instead of stretching them.
    public var artifactReduction = 50.0
    /// 0...100. Frame difference that counts as a cut. Frames are never blended across a cut.
    public var sceneCutThreshold = 40.0
    public var detectsSceneCuts = true
    /// Keeps a detected person in front when motion overlaps.
    public var prioritizesSubject = false
    /// Skips repeated frames in the source, such as 24 fps footage stored at 60 fps.
    public var skipsDuplicateFrames = true
    public init() {}
}

public enum RetimeMode: Int, Codable, CaseIterable, Sendable {
    case off, speed, timeRemap
    public var title: String { ["Normal", "Velocity", "Time Remap"][rawValue] }
}

public struct Retime: Codable, Hashable, Sendable {
    public var mode: RetimeMode = .off
    /// Percent. 100 is normal, 0 is a freeze, negative plays backwards. Keyframe times are layer time.
    public var speed = Property(100)
    /// Source seconds at layer time 0 in velocity mode. Lets a trimmed or reversed clip start anywhere in its source.
    public var sourceOffset = 0.0
    /// Source seconds shown at each layer time.
    public var remap = Property(0)
    public var interpolation: FrameInterpolation = .flow
    public var flow = FlowSettings()
    /// Motion blur made from the footage's own movement, as shutter degrees. 0 turns it off.
    public var footageBlur = Property(0)
    public var preservesPitch = true
    public init() {}
}

public struct AudioSettings: Codable, Hashable, Sendable {
    /// Decibels.
    public var level = Property(0)
    /// -100 left, 100 right.
    public var pan = Property(0)
    public var fadeIn = 0.0
    public var fadeOut = 0.0
    public var isMuted = false
    public init() {}
}

public struct Marker: Codable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable { case note, beat }
    public var id = UUID()
    public var time: Double
    public var name: String
    public var kind: Kind
    public init(time: Double, name: String = "", kind: Kind = .note) { self.time = time; self.name = name; self.kind = kind }
}

public struct EffectInstance: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var typeID: String
    public var name: String
    public var isEnabled = true
    public var isExpanded = true
    public var params: [String: Property]
    /// Other layers used as inputs, such as displacement maps.
    public var layerRefs: [String: UUID] = [:]
    /// Imported files used as inputs, such as LUTs.
    public var assetRefs: [String: UUID] = [:]

    public init(typeID: String, name: String, params: [String: Property]) {
        self.typeID = typeID; self.name = name; self.params = params
    }
}

public struct SolidContent: Codable, Hashable, Sendable {
    public var width: Double
    public var height: Double
    public var color: Property
    public init(width: Double, height: Double, color: [Double] = [1, 1, 1, 1]) {
        self.width = width; self.height = height; self.color = Property(color)
    }
}

public struct CameraContent: Codable, Hashable, Sendable {
    /// Distance to the image plane in pixels. The default matches a 50 mm lens on 36 mm film.
    public var zoom: Property
    public var pointOfInterest: Property
    public var usesPointOfInterest = true
    public var depthOfField = false
    public var focusDistance: Property
    public var aperture = Property(25)
    public var blurLevel = Property(100)
    public init(width: Double, height: Double) {
        let z = width * 50 / 36
        zoom = Property(z)
        focusDistance = Property(z)
        pointOfInterest = Property([width / 2, height / 2, 0])
    }
}

public struct LightContent: Codable, Hashable, Sendable {
    public enum Kind: Int, Codable, CaseIterable, Sendable {
        case ambient, point, spot, parallel
        public var title: String { ["Ambient", "Point", "Spot", "Parallel"][rawValue] }
    }
    public var kind: Kind
    public var color = Property([1, 1, 1, 1])
    public var intensity = Property(100)
    public var coneAngle = Property(90)
    public var coneFeather = Property(50)
    public var falloffRadius = Property(0)
    public var pointOfInterest: Property
    public init(kind: Kind = .point, pointOfInterest: [Double] = [0, 0, 0]) { self.kind = kind; self.pointOfInterest = Property(pointOfInterest) }
}

public struct MaterialOptions: Codable, Hashable, Sendable {
    public var acceptsLights = true
    public var ambient = Property(100)
    public var diffuse = Property(50)
    public var specular = Property(50)
    public var shininess = Property(5)
    public var metal = Property(100)
    public init() {}
}

public enum LayerContent: Codable, Hashable, Sendable {
    case video(UUID)
    case image(UUID)
    case audio(UUID)
    case text(TextContent)
    case shape(ShapeContent)
    case solid(SolidContent)
    case adjustment
    case null
    case composition(UUID)
    case camera(CameraContent)
    case light(LightContent)
    case particles(ParticleContent)
    case text3D(Text3DContent)

    public var typeTitle: String {
        switch self {
        case .video: return "Video"
        case .image: return "Image"
        case .audio: return "Audio"
        case .text: return "Text"
        case .shape: return "Shape"
        case .solid: return "Solid"
        case .adjustment: return "Adjustment"
        case .null: return "Null"
        case .composition: return "Composition"
        case .camera: return "Camera"
        case .light: return "Light"
        case .particles: return "Particles"
        case .text3D: return "3D Text"
        }
    }

    public var symbol: String {
        switch self {
        case .video: return "film"
        case .image: return "photo"
        case .audio: return "waveform"
        case .text: return "textformat"
        case .shape: return "square.on.circle"
        case .solid: return "rectangle.fill"
        case .adjustment: return "circle.lefthalf.filled"
        case .null: return "plus.viewfinder"
        case .composition: return "square.stack.3d.up"
        case .camera: return "video"
        case .light: return "lightbulb"
        case .particles: return "sparkles"
        case .text3D: return "cube"
        }
    }

    public var assetID: UUID? {
        switch self {
        case .video(let id), .image(let id), .audio(let id): return id
        default: return nil
        }
    }

    /// Layers that put pixels in the frame by themselves.
    public var isVisual: Bool {
        switch self {
        case .audio, .null, .camera, .light, .adjustment: return false
        default: return true
        }
    }

    public var canRetime: Bool {
        switch self {
        case .video, .audio, .composition: return true
        default: return false
        }
    }
}

public struct Layer: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var name: String
    public var content: LayerContent
    /// Composition time of the layer's own zero. Keyframes are measured from here and move with it.
    public var startTime: Double
    /// Visible range in composition time.
    public var inPoint: Double
    public var outPoint: Double
    public var isVisible = true
    public var isSolo = false
    public var isLocked = false
    /// Drawn while editing but never exported.
    public var isGuide = false
    public var colorLabel = 0
    public var transform: Transform
    public var is3D = false
    public var autoOrients = false
    public var motionBlur = false
    public var material = MaterialOptions()
    public var parentID: UUID?
    public var groupID: UUID?
    public var matte: MatteLink?
    public var blendMode: BlendMode = .normal
    public var preservesTransparency = false
    public var masks: [Mask] = []
    public var effects: [EffectInstance] = []
    public var effectsEnabled = true
    /// Number of effects that run before the layer's transform. The rest run after it, in the composition's frame.
    /// Nil keeps every effect before the transform.
    public var transformStage: Int?
    public var audio = AudioSettings()
    public var retime = Retime()
    public var markers: [Marker] = []

    public init(name: String, content: LayerContent, startTime: Double = 0, duration: Double, transform: Transform = Transform()) {
        self.name = name; self.content = content
        self.startTime = startTime; inPoint = startTime; outPoint = startTime + duration
        self.transform = transform
    }

    public var duration: Double { outPoint - inPoint }

    /// Layers show from their in point up to, but not including, their out point.
    public func isActive(at time: Double) -> Bool { time >= inPoint - 1e-6 && time < outPoint - 1e-6 }
    public func localTime(_ compTime: Double) -> Double { compTime - startTime }

    public var effectsBeforeTransform: ArraySlice<EffectInstance> { effects.prefix(transformStage ?? effects.count) }
    public var effectsAfterTransform: ArraySlice<EffectInstance> { effects.dropFirst(transformStage ?? effects.count) }
}
