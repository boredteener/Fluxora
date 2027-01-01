import Foundation
import FluxoraCore
import FluxoraRender

/// How a value is shown and edited.
enum PropStyle: Hashable {
    case slider(ClosedRange<Double>, unit: String)
    case integer(ClosedRange<Double>)
    /// Several numbers side by side.
    case fields([String], unit: String)
    case angle, point, color, toggle, seed, curve, wheel
    case choice([String])
    /// Shape keyframes of a mask or path. The curve controls how one shape turns into the next.
    case path

    var axes: [String] {
        switch self {
        case .fields(let names, _): return names
        case .point: return ["X", "Y"]
        case .color: return ["Red", "Green", "Blue", "Alpha"]
        case .wheel: return ["Red", "Green", "Blue", "Master"]
        default: return ["Value"]
        }
    }
    var unit: String {
        switch self {
        case .slider(_, let u), .fields(_, let u): return u
        case .angle: return "°"
        default: return ""
        }
    }
    /// Values between two choices have no meaning, so these keyframes always hold.
    var isStepped: Bool {
        switch self {
        case .toggle, .choice, .seed: return true
        default: return false
        }
    }
    /// Size of one step when dragging a number.
    var step: Double {
        switch self {
        case .slider(let r, _): let s = r.upperBound - r.lowerBound; return s <= 2 ? 0.01 : s <= 20 ? 0.05 : s <= 100 ? 0.2 : 1
        case .angle: return 0.5
        case .point: return 0.001
        case .color, .wheel, .curve: return 0.005
        case .fields(_, let u): return u == "%" || u == "°" ? 0.5 : 1
        default: return 1
        }
    }

    init(_ kind: ParamKind) {
        switch kind {
        case .slider(let r, let unit): self = .slider(r, unit: unit)
        case .integer(let r): self = .integer(r)
        case .angle: self = .angle
        case .point: self = .point
        case .color: self = .color
        case .toggle: self = .toggle
        case .choice(let o): self = .choice(o)
        case .seed: self = .seed
        case .curve: self = .curve
        case .wheel: self = .wheel
        case .layer, .lut: self = .integer(0...0)
        }
    }
}

/// Address of one animatable value inside a layer. The timeline, the inspector, the graph editor and keyframe copying
/// all use these, so whatever can be keyframed shows up in each of them.
/// Reaches the drawn shape behind a path property.
struct PathAccess {
    let get: (Layer) -> AnimatedPath?
    let set: (inout Layer, AnimatedPath) -> Void
}

struct PropRef: Identifiable, Hashable {
    let id: String
    let title: String
    let style: PropStyle
    let get: (Layer) -> Property?
    let set: (inout Layer, Property) -> Void
    var help: String?
    var defaults: [Double]?
    /// Only for paths, where keyframes also carry a shape.
    var path: PathAccess?

    static func == (a: PropRef, b: PropRef) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }

    init(_ id: String, _ title: String, _ style: PropStyle, help: String? = nil, defaults: [Double]? = nil, get: @escaping (Layer) -> Property?, set: @escaping (inout Layer, Property) -> Void) {
        self.id = id; self.title = title; self.style = style; self.help = help; self.defaults = defaults; self.get = get; self.set = set
    }
    /// A shape that can be keyframed. Its property is the curve that leads from one shape to the next.
    init(_ id: String, _ title: String, shape: PathAccess) {
        self.init(id, title, .path, get: { shape.get($0)?.timing }, set: { l, v in if var p = shape.get(l) { p.timing = v; shape.set(&l, p) } })
        path = shape
    }
    init(_ id: String, _ title: String, _ style: PropStyle, _ path: WritableKeyPath<Layer, Property>, help: String? = nil, defaults: [Double]? = nil) {
        self.init(id, title, style, help: help, defaults: defaults, get: { $0[keyPath: path] }, set: { $0[keyPath: path] = $1 })
    }

    static func effect(_ e: UUID, _ p: ParamSpec) -> PropRef {
        PropRef("effect.\(e).\(p.id)", p.name, PropStyle(p.kind), help: p.help, defaults: p.defaults,
                get: { $0.effects.first { $0.id == e }?.params[p.id] ?? ($0.effects.contains { $0.id == e } ? Property(p.defaults) : nil) },
                set: { l, v in if let i = l.effects.firstIndex(where: { $0.id == e }) { l.effects[i].params[p.id] = v } })
    }
    static func mask(_ m: UUID, _ key: String, _ title: String, _ style: PropStyle, _ path: WritableKeyPath<Mask, Property>, defaults: [Double]? = nil) -> PropRef {
        PropRef("mask.\(m).\(key)", title, style, defaults: defaults, get: { $0.masks.first { $0.id == m }?[keyPath: path] }, set: { l, v in if let i = l.masks.firstIndex(where: { $0.id == m }) { l.masks[i][keyPath: path] = v } })
    }
    static func shape(_ s: UUID, _ key: String, _ title: String, _ style: PropStyle, defaults: [Double]? = nil, _ path: WritableKeyPath<ShapeItem, Property>) -> PropRef {
        PropRef("shape.\(s).\(key)", title, style, defaults: defaults, get: { $0.shapes.items.first { $0.id == s }?[keyPath: path] }, set: { l, v in if let i = l.shapes.items.firstIndex(where: { $0.id == s }) { l.shapes.items[i][keyPath: path] = v } })
    }
    /// Sizes live inside the kind of shape, so they are read and written through it.
    static func geometry(_ s: UUID, _ key: String, _ title: String, _ style: PropStyle, get: @escaping (ShapeGeometry) -> Property?, set: @escaping (inout ShapeGeometry, Property) -> Void) -> PropRef {
        PropRef("shape.\(s).\(key)", title, style, get: { l in l.shapes.items.first { $0.id == s }.flatMap { get($0.geometry) } }, set: { l, v in if let i = l.shapes.items.firstIndex(where: { $0.id == s }) { set(&l.shapes.items[i].geometry, v) } })
    }
    static func animator(_ a: UUID, _ key: String, _ title: String, _ style: PropStyle, defaults: [Double]? = nil, _ path: WritableKeyPath<TextAnimator, Property>) -> PropRef {
        PropRef("animator.\(a).\(key)", title, style, defaults: defaults, get: { $0.text.animators.first { $0.id == a }?[keyPath: path] }, set: { l, v in if let i = l.text.animators.firstIndex(where: { $0.id == a }) { l.text.animators[i][keyPath: path] = v } })
    }
    static func stroke(_ i: Int, _ key: String, _ title: String, _ style: PropStyle, _ path: WritableKeyPath<Stroke, Property>) -> PropRef {
        PropRef("stroke.\(i).\(key)", title, style, get: { $0.text.strokes.indices.contains(i) ? $0.text.strokes[i][keyPath: path] : nil }, set: { l, v in if l.text.strokes.indices.contains(i) { l.text.strokes[i][keyPath: path] = v } })
    }
}

struct PropGroup: Identifiable {
    let id: String
    let title: String
    var refs: [PropRef]
}

/// Direct access to what a layer contains. Writing to the wrong kind does nothing.
extension Layer {
    var text: TextContent {
        get { if case .text(let c) = content { return c }; return TextContent(string: "") }
        set { if case .text = content { content = .text(newValue) } }
    }
    var shapes: ShapeContent {
        get { if case .shape(let c) = content { return c }; return ShapeContent(items: []) }
        set { if case .shape = content { content = .shape(newValue) } }
    }
    var solid: SolidContent {
        get { if case .solid(let c) = content { return c }; return SolidContent(width: 1, height: 1) }
        set { if case .solid = content { content = .solid(newValue) } }
    }
    var cameraContent: CameraContent {
        get { if case .camera(let c) = content { return c }; return CameraContent(width: 1, height: 1) }
        set { if case .camera = content { content = .camera(newValue) } }
    }
    var lightContent: LightContent {
        get { if case .light(let c) = content { return c }; return LightContent() }
        set { if case .light = content { content = .light(newValue) } }
    }
    var particles: ParticleContent {
        get { if case .particles(let c) = content { return c }; return ParticleContent() }
        set { if case .particles = content { content = .particles(newValue) } }
    }
    var text3D: Text3DContent {
        get { if case .text3D(let c) = content { return c }; return Text3DContent(string: "") }
        set { if case .text3D = content { content = .text3D(newValue) } }
    }
    var textPath: AnimatedPath {
        get { text.pathOptions?.path ?? AnimatedPath(BezierPath()) }
        set { if text.pathOptions != nil { text.pathOptions!.path = newValue } }
    }
    var animatorColor: [UUID: Property] { Dictionary(uniqueKeysWithValues: text.animators.compactMap { a in a.fillColor.map { (a.id, $0) } }) }

    var hasSound: Bool { switch content { case .audio, .video, .composition: return true; default: return false } }
    /// Cameras, lights and nulls have no picture to apply effects to.
    var takesEffects: Bool { switch content { case .audio, .null, .camera, .light: return false; default: return true } }
}

enum PropIndex {
    private static let wide = -100_000.0...100_000.0
    private static func num(_ r: ClosedRange<Double>, _ unit: String = "") -> PropStyle { .slider(r, unit: unit) }
    private static let pct = PropStyle.slider(0...100, unit: "%")

    static func transform(_ l: Layer) -> [PropRef] {
        if case .audio = l.content { return [] }
        let is3D = l.is3D || l.content.isCameraOrLight
        var out: [PropRef] = []
        if l.transform.separatesPosition {
            out += [PropRef("transform.positionX", "X Position", num(wide, "px"), \.transform.positionX), PropRef("transform.positionY", "Y Position", num(wide, "px"), \.transform.positionY)]
            if is3D { out.append(PropRef("transform.positionZ", "Z Position", num(wide, "px"), \.transform.positionZ)) }
        } else { out.append(PropRef("transform.position", "Position", .fields(is3D ? ["X", "Y", "Z"] : ["X", "Y"], unit: "px"), \.transform.position)) }
        if !l.content.isCameraOrLight {
            out.append(PropRef("transform.scale", "Scale", .fields(is3D ? ["X", "Y", "Z"] : ["X", "Y"], unit: "%"), \.transform.scale, defaults: [100, 100, 100]))
        }
        if is3D {
            out += [PropRef("transform.orientation", "Orientation", .fields(["X", "Y", "Z"], unit: "°"), \.transform.orientation, help: "Fixed direction. Animate the three rotations for spins.", defaults: [0, 0, 0]),
                    PropRef("transform.rotationX", "X Rotation", .angle, \.transform.rotationX, defaults: [0]), PropRef("transform.rotationY", "Y Rotation", .angle, \.transform.rotationY, defaults: [0])]
        }
        out.append(PropRef("transform.rotation", is3D ? "Z Rotation" : "Rotation", .angle, \.transform.rotation, defaults: [0]))
        if !l.content.isCameraOrLight {
            out.append(PropRef("transform.anchor", "Anchor Point", .fields(is3D ? ["X", "Y", "Z"] : ["X", "Y"], unit: "px"), \.transform.anchor, help: "The spot the layer scales and turns around."))
            out.append(PropRef("transform.opacity", "Opacity", pct, \.transform.opacity, defaults: [100]))
        }
        return out
    }

    static func maskPath(_ id: UUID) -> PropRef {
        PropRef("mask.\(id).path", "Mask Path", shape: PathAccess(get: { l in l.masks.first { $0.id == id }?.path }, set: { l, v in if let i = l.masks.firstIndex(where: { $0.id == id }) { l.masks[i].path = v } }))
    }
    static func shapePath(_ id: UUID) -> PropRef {
        PropRef("shape.\(id).path", "Path", shape: PathAccess(get: { l in if case .path(let p)? = l.shapes.items.first(where: { $0.id == id })?.geometry { return p }; return nil },
                                                              set: { l, v in if let i = l.shapes.items.firstIndex(where: { $0.id == id }) { l.shapes.items[i].geometry = .path(v) } }))
    }
    static let textPath = PropRef("text.path", "Text Path", shape: PathAccess(get: { $0.text.pathOptions?.path }, set: { l, v in l.text.pathOptions?.path = v }))

    static func mask(_ m: Mask) -> [PropRef] {
        [maskPath(m.id),
         .mask(m.id, "feather", "Feather", .fields(["X", "Y"], unit: "px"), \.feather, defaults: [0, 0]), .mask(m.id, "expansion", "Expansion", num(-500...500, "px"), \.expansion, defaults: [0]), .mask(m.id, "opacity", "Opacity", pct, \.opacity, defaults: [100])]
    }

    static func effect(_ e: EffectInstance) -> [PropRef] { (EffectCatalog.spec(e.typeID)?.params ?? []).filter(\.canKeyframe).map { .effect(e.id, $0) } }

    static func paint<Root>(_ base: WritableKeyPath<Root, Paint>, _ kind: PaintKind, _ make: (String, String, PropStyle, WritableKeyPath<Root, Property>) -> PropRef) -> [PropRef] {
        switch kind {
        case .none: return []
        case .solid: return [make("color", "Color", .color, base.appending(path: \.color)), make("opacity", "Opacity", pct, base.appending(path: \.opacity))]
        default: return [make("start", "Gradient Start", .point, base.appending(path: \.start)), make("end", "Gradient End", .point, base.appending(path: \.end)), make("opacity", "Opacity", pct, base.appending(path: \.opacity))]
        }
    }

    static func text(_ l: Layer) -> [PropGroup] {
        let t = l.text
        var main = [PropRef("text.size", "Size", num(1...1000, "px"), \.text.size), PropRef("text.tracking", "Tracking", num(-200...1000), \.text.tracking, defaults: [0]), PropRef("text.lineSpacing", "Line Spacing", num(0...400, "%"), \.text.lineSpacing, defaults: [120]),
                    PropRef("text.boxWidth", "Text Box Width", num(0...8000, "px"), \.text.boxWidth, help: "Text wraps to this width. 0 turns wrapping off.", defaults: [0])]
        if t.pathOptions != nil {
            main.append(textPath)
            main.append(PropRef("text.margin", "Path Offset", num(-4000...4000, "px"), get: { $0.text.pathOptions?.firstMargin }, set: { l, v in l.text.pathOptions?.firstMargin = v }))
        }
        var out = [PropGroup(id: "text", title: "Text", refs: main)]
        out.append(PropGroup(id: "text.fill", title: "Fill", refs: paint(\Layer.text.fill, t.fill.kind) { PropRef("text.fill." + $0, $1, $2, $3) }))
        for i in t.strokes.indices {
            var refs = [PropRef.stroke(i, "width", "Width", num(0...200, "px"), \.width)]
            refs += paint(\Stroke.paint, t.strokes[i].paint.kind) { .stroke(i, $0, $1, $2, $3) }
            out.append(PropGroup(id: "text.stroke\(i)", title: "Stroke \(i + 1)", refs: refs))
        }
        if t.shadow.isEnabled {
            out.append(PropGroup(id: "text.shadow", title: "Shadow", refs: [PropRef("text.shadow.color", "Color", .color, \.text.shadow.color), PropRef("text.shadow.opacity", "Opacity", pct, \.text.shadow.opacity, defaults: [60]), PropRef("text.shadow.angle", "Angle", .angle, \.text.shadow.angle, defaults: [135]),
                                                                            PropRef("text.shadow.distance", "Distance", num(0...400, "px"), \.text.shadow.distance, defaults: [12]), PropRef("text.shadow.softness", "Softness", num(0...200, "px"), \.text.shadow.softness, defaults: [16])]))
        }
        if t.warp.style != .none {
            let r = num(-100...100, "%")
            out.append(PropGroup(id: "text.warp", title: "Warp", refs: [PropRef("text.warp.bend", "Bend", r, \.text.warp.bend, defaults: [50]), PropRef("text.warp.horizontal", "Horizontal", r, \.text.warp.horizontal, defaults: [0]), PropRef("text.warp.vertical", "Vertical", r, \.text.warp.vertical, defaults: [0])]))
        }
        for a in t.animators { out.append(PropGroup(id: "animator.\(a.id)", title: a.name, refs: animator(a))) }
        return out
    }

    static func animator(_ a: TextAnimator) -> [PropRef] {
        let id = a.id, both = num(-100...100, "%")
        var refs: [PropRef] = a.selector.kind == .range
            ? [.animator(id, "start", "Range Start", pct, defaults: [0], \.selector.start), .animator(id, "end", "Range End", pct, defaults: [100], \.selector.end), .animator(id, "offset", "Range Offset", both, defaults: [0], \.selector.offset),
               .animator(id, "easeHigh", "Ease High", both, defaults: [0], \.selector.easeHigh), .animator(id, "easeLow", "Ease Low", both, defaults: [0], \.selector.easeLow), .animator(id, "smoothness", "Smoothness", pct, defaults: [100], \.selector.smoothness)]
            : [.animator(id, "wiggles", "Wiggles per Second", num(0...20), defaults: [2], \.selector.wigglesPerSecond), .animator(id, "correlation", "Together", pct, defaults: [50], \.selector.correlation)]
        refs += [.animator(id, "amount", "Amount", both, defaults: [100], \.selector.amount), .animator(id, "position", "Position", .fields(["X", "Y", "Z"], unit: "px"), defaults: [0, 0, 0], \.position), .animator(id, "anchor", "Anchor", .fields(["X", "Y"], unit: "%"), defaults: [0, 0], \.anchor),
                 .animator(id, "scale", "Scale", .fields(["X", "Y"], unit: "%"), defaults: [100, 100], \.scale), .animator(id, "rotation", "Rotation", .fields(["X", "Y", "Z"], unit: "°"), defaults: [0, 0, 0], \.rotation), .animator(id, "skew", "Skew", num(-80...80, "°"), defaults: [0], \.skew),
                 .animator(id, "opacity", "Opacity", pct, defaults: [100], \.opacity), .animator(id, "tracking", "Tracking", num(-200...1000), defaults: [0], \.tracking), .animator(id, "baseline", "Baseline Shift", num(-400...400, "px"), defaults: [0], \.baselineShift), .animator(id, "blur", "Blur", num(0...200, "px"), defaults: [0], \.blur),
                 .animator(id, "stroke", "Stroke Width", num(0...100, "px"), defaults: [0], \.strokeWidth), .animator(id, "hue", "Hue Shift", .angle, defaults: [0], \.fillHue), .animator(id, "characters", "Character Offset", num(-50...50), defaults: [0], \.characterOffset)]
        if a.fillColor != nil {
            refs.append(PropRef("animator.\(id).color", "Fill Color", .color, get: { $0.text.animators.first { $0.id == id }?.fillColor }, set: { l, v in if let i = l.text.animators.firstIndex(where: { $0.id == id }) { l.text.animators[i].fillColor = v } }))
        }
        return refs
    }

    static func geometry(_ s: ShapeItem) -> [PropRef] {
        let id = s.id
        switch s.geometry {
        case .rectangle:
            return [.geometry(id, "size", "Size", .fields(["Width", "Height"], unit: "px"), get: { if case .rectangle(let v, _) = $0 { return v }; return nil }, set: { g, v in if case .rectangle(_, let r) = g { g = .rectangle(size: v, radius: r) } }),
                    .geometry(id, "radius", "Corner Radius", num(0...1000, "px"), get: { if case .rectangle(_, let v) = $0 { return v }; return nil }, set: { g, v in if case .rectangle(let s, _) = g { g = .rectangle(size: s, radius: v) } })]
        case .ellipse:
            return [.geometry(id, "size", "Size", .fields(["Width", "Height"], unit: "px"), get: { if case .ellipse(let v) = $0 { return v }; return nil }, set: { g, v in if case .ellipse = g { g = .ellipse(size: v) } })]
        case .polygon:
            return [.geometry(id, "sides", "Sides", .integer(3...60), get: { if case .polygon(let v, _, _) = $0 { return v }; return nil }, set: { g, v in if case .polygon(_, let r, let o) = g { g = .polygon(sides: v, radius: r, roundness: o) } }),
                    .geometry(id, "radius", "Radius", num(0...4000, "px"), get: { if case .polygon(_, let v, _) = $0 { return v }; return nil }, set: { g, v in if case .polygon(let s, _, let o) = g { g = .polygon(sides: s, radius: v, roundness: o) } }),
                    .geometry(id, "roundness", "Roundness", num(-100...100, "%"), get: { if case .polygon(_, _, let v) = $0 { return v }; return nil }, set: { g, v in if case .polygon(let s, let r, _) = g { g = .polygon(sides: s, radius: r, roundness: v) } })]
        case .star:
            return [.geometry(id, "points", "Points", .integer(3...60), get: { if case .star(let v, _, _, _) = $0 { return v }; return nil }, set: { g, v in if case .star(_, let o, let i, let r) = g { g = .star(points: v, outer: o, inner: i, roundness: r) } }),
                    .geometry(id, "outer", "Outer Radius", num(0...4000, "px"), get: { if case .star(_, let v, _, _) = $0 { return v }; return nil }, set: { g, v in if case .star(let p, _, let i, let r) = g { g = .star(points: p, outer: v, inner: i, roundness: r) } }),
                    .geometry(id, "inner", "Inner Radius", num(0...4000, "px"), get: { if case .star(_, _, let v, _) = $0 { return v }; return nil }, set: { g, v in if case .star(let p, let o, _, let r) = g { g = .star(points: p, outer: o, inner: v, roundness: r) } }),
                    .geometry(id, "roundness", "Roundness", num(-100...100, "%"), get: { if case .star(_, _, _, let v) = $0 { return v }; return nil }, set: { g, v in if case .star(let p, let o, let i, _) = g { g = .star(points: p, outer: o, inner: i, roundness: v) } })]
        case .path:
            return [shapePath(id)]
        }
    }

    static func shape(_ s: ShapeItem) -> [PropRef] {
        let id = s.id
        var refs = geometry(s)
        refs += [.shape(id, "position", "Position", .fields(["X", "Y"], unit: "px"), defaults: [0, 0], \.position), .shape(id, "scale", "Scale", .fields(["X", "Y"], unit: "%"), defaults: [100, 100], \.scale), .shape(id, "rotation", "Rotation", .angle, defaults: [0], \.rotation), .shape(id, "opacity", "Opacity", pct, defaults: [100], \.opacity)]
        refs += paint(\ShapeItem.fill, s.fill.kind) { .shape(id, "fill." + $0, "Fill " + $1, $2, $3) }
        refs.append(.shape(id, "stroke.width", "Stroke Width", num(0...400, "px"), defaults: [0], \.stroke.width))
        refs += paint(\ShapeItem.stroke.paint, s.stroke.paint.kind) { .shape(id, "stroke." + $0, "Stroke " + $1, $2, $3) }
        refs += [.shape(id, "dash", "Dashes", .fields(["Dash", "Gap"], unit: "px"), defaults: [0, 0], \.stroke.dash), .shape(id, "dashOffset", "Dash Offset", num(-4000...4000, "px"), defaults: [0], \.stroke.dashOffset)]
        if s.trim.isEnabled { refs += [.shape(id, "trim.start", "Trim Start", pct, defaults: [0], \.trim.start), .shape(id, "trim.end", "Trim End", pct, defaults: [100], \.trim.end), .shape(id, "trim.offset", "Trim Offset", .angle, defaults: [0], \.trim.offset)] }
        if s.repeater.isEnabled {
            refs += [.shape(id, "repeat.copies", "Copies", num(0...200), defaults: [3], \.repeater.copies), .shape(id, "repeat.offset", "Copy Offset", num(-100...100), defaults: [0], \.repeater.offset), .shape(id, "repeat.position", "Copy Position", .fields(["X", "Y"], unit: "px"), defaults: [100, 0], \.repeater.position),
                     .shape(id, "repeat.scale", "Copy Scale", .fields(["X", "Y"], unit: "%"), defaults: [100, 100], \.repeater.scale), .shape(id, "repeat.rotation", "Copy Rotation", .angle, defaults: [0], \.repeater.rotation), .shape(id, "repeat.start", "First Opacity", pct, defaults: [100], \.repeater.startOpacity), .shape(id, "repeat.end", "Last Opacity", pct, defaults: [100], \.repeater.endOpacity)]
        }
        refs += [.shape(id, "round", "Round Corners", num(0...1000, "px"), defaults: [0], \.roundCorners), .shape(id, "offset", "Offset Path", num(-400...400, "px"), defaults: [0], \.offsetPath), .shape(id, "pucker", "Pucker and Bloat", num(-100...100, "%"), defaults: [0], \.puckerBloat),
                 .shape(id, "zigzag", "Zig Zag", .fields(["Size", "Ridges"], unit: ""), defaults: [0, 4], \.zigZag), .shape(id, "twist", "Twist", num(-720...720, "°"), defaults: [0], \.twist), .shape(id, "wiggle", "Wiggle Path", .fields(["Size", "Detail", "Per Second"], unit: ""), defaults: [0, 4, 2], \.wigglePath)]
        return refs
    }

    static func velocity(_ l: Layer) -> [PropRef] {
        switch l.retime.mode {
        case .off: return []
        case .speed: return [PropRef("retime.speed", "Velocity", num(-1000...1000, "%"), \.retime.speed, help: "Playback speed. 0 freezes the picture and negative values play backwards.", defaults: [100])]
        case .timeRemap: return [PropRef("retime.remap", "Source Time", num(0...86400, "s"), \.retime.remap, help: "Which moment of the clip shows at this time.")]
        }
    }

    static func groups(_ l: Layer) -> [PropGroup] {
        var out: [PropGroup] = [], v = velocity(l)
        if case .video = l.content { v.append(PropRef("retime.blur", "Footage Motion Blur", num(0...720, "°"), \.retime.footageBlur, defaults: [0])) }
        if !v.isEmpty { out.append(PropGroup(id: "retime", title: "FlowMotion", refs: v)) }
        let t = transform(l)
        if !t.isEmpty { out.append(PropGroup(id: "transform", title: "Transform", refs: t)) }
        switch l.content {
        case .text: out += text(l)
        case .shape(let s): out += s.items.map { PropGroup(id: "shape.\($0.id)", title: $0.name, refs: shape($0)) }
        case .solid: out.append(PropGroup(id: "solid", title: "Solid", refs: [PropRef("solid.color", "Color", .color, \.solid.color)]))
        case .camera: out.append(PropGroup(id: "camera", title: "Camera", refs: camera(l)))
        case .light: out.append(PropGroup(id: "light", title: "Light", refs: light(l)))
        case .particles: out += particles()
        case .text3D: out.append(PropGroup(id: "text3D", title: "3D Text", refs: text3D()))
        default: break
        }
        out += l.masks.map { PropGroup(id: "mask.\($0.id)", title: $0.name, refs: mask($0)) }
        out += l.effects.map { PropGroup(id: "effect.\($0.id)", title: $0.name, refs: effect($0)) }
        if l.is3D, l.content.isVisual { out.append(PropGroup(id: "material", title: "Material", refs: material())) }
        if l.hasSound { out.append(PropGroup(id: "audio", title: "Audio", refs: audio())) }
        return out.filter { !$0.refs.isEmpty }
    }

    static func audio() -> [PropRef] { [PropRef("audio.level", "Level", num(-60...12, "dB"), \.audio.level, defaults: [0]), PropRef("audio.pan", "Pan", num(-100...100), \.audio.pan, defaults: [0])] }
    static func material() -> [PropRef] {
        [PropRef("material.ambient", "Ambient", pct, \.material.ambient, defaults: [100]), PropRef("material.diffuse", "Diffuse", pct, \.material.diffuse, defaults: [50]), PropRef("material.specular", "Highlight", pct, \.material.specular, defaults: [50]),
         PropRef("material.shininess", "Shininess", pct, \.material.shininess, defaults: [5]), PropRef("material.metal", "Metal", pct, \.material.metal, defaults: [100])]
    }
    static func camera(_ l: Layer) -> [PropRef] {
        var out = [PropRef("camera.zoom", "Zoom", num(50...20000, "px"), \.cameraContent.zoom, help: "Distance at which a layer appears at its own size. Larger values look more like a telephoto lens.")]
        if l.cameraContent.usesPointOfInterest { out.append(PropRef("camera.target", "Point of Interest", .fields(["X", "Y", "Z"], unit: "px"), \.cameraContent.pointOfInterest)) }
        if l.cameraContent.depthOfField { out += [PropRef("camera.focus", "Focus Distance", num(1...20000, "px"), \.cameraContent.focusDistance), PropRef("camera.aperture", "Aperture", num(0...1000, "px"), \.cameraContent.aperture, defaults: [25]), PropRef("camera.blur", "Blur Level", num(0...400, "%"), \.cameraContent.blurLevel, defaults: [100])] }
        return out
    }
    static func light(_ l: Layer) -> [PropRef] {
        let kind = l.lightContent.kind
        var out = [PropRef("light.color", "Color", .color, \.lightContent.color), PropRef("light.intensity", "Intensity", num(-200...600, "%"), \.lightContent.intensity, defaults: [100])]
        if kind == .spot { out += [PropRef("light.cone", "Cone Angle", num(1...180, "°"), \.lightContent.coneAngle, defaults: [90]), PropRef("light.feather", "Cone Feather", pct, \.lightContent.coneFeather, defaults: [50])] }
        if kind == .spot || kind == .parallel { out.append(PropRef("light.target", "Point of Interest", .fields(["X", "Y", "Z"], unit: "px"), \.lightContent.pointOfInterest)) }
        if kind == .spot || kind == .point { out.append(PropRef("light.falloff", "Falloff Radius", num(0...10000, "px"), \.lightContent.falloffRadius, help: "0 keeps the light equally bright at any distance.", defaults: [0])) }
        return out
    }
    static func text3D() -> [PropRef] {
        [PropRef("text3D.size", "Size", num(1...1000, "px"), \.text3D.size), PropRef("text3D.tracking", "Tracking", num(-200...1000), \.text3D.tracking, defaults: [0]), PropRef("text3D.depth", "Extrusion Depth", num(0...1000, "px"), \.text3D.depth), PropRef("text3D.bevel", "Bevel Size", num(0...60, "px"), \.text3D.bevelSize),
         PropRef("text3D.front", "Front Color", .color, \.text3D.frontColor), PropRef("text3D.side", "Side Color", .color, \.text3D.sideColor), PropRef("text3D.roughness", "Roughness", pct, \.text3D.roughness, defaults: [15]), PropRef("text3D.reflection", "Reflection", num(0...200, "%"), \.text3D.reflection, defaults: [100]),
         PropRef("text3D.turn", "Shine Rotation", .angle, \.text3D.environmentRotation, help: "Turns the reflected surroundings, which sweeps highlights over the letters.", defaults: [0])]
    }
    static func particles() -> [PropGroup] {
        let xyz = PropStyle.fields(["X", "Y", "Z"], unit: "px")
        return [
            PropGroup(id: "particles.emit", title: "Emitter", refs: [PropRef("particles.rate", "Per Second", num(0...2000), \.particles.rate), PropRef("particles.life", "Lifetime", num(0.05...20, "s"), \.particles.life), PropRef("particles.lifeRandom", "Lifetime Random", pct, \.particles.lifeRandom), PropRef("particles.position", "Position", xyz, \.particles.emitterPosition),
                                                                     PropRef("particles.box", "Size", xyz, \.particles.emitterSize), PropRef("particles.preRoll", "Pre-roll", num(0...20, "s"), \.particles.preRoll, help: "Time already simulated when the layer starts.")]),
            PropGroup(id: "particles.motion", title: "Motion", refs: [PropRef("particles.speed", "Speed", num(0...3000, "px/s"), \.particles.speed), PropRef("particles.speedRandom", "Speed Random", pct, \.particles.speedRandom), PropRef("particles.direction", "Direction", .angle, \.particles.direction), PropRef("particles.spread", "Spread", num(0...360, "°"), \.particles.spread),
                                                                      PropRef("particles.gravity", "Gravity", xyz, \.particles.gravity), PropRef("particles.wind", "Wind", xyz, \.particles.wind), PropRef("particles.drag", "Air Drag", num(0...100, "%"), \.particles.drag), PropRef("particles.turbulence", "Turbulence", num(0...500, "px"), \.particles.turbulence),
                                                                      PropRef("particles.turbulenceScale", "Turbulence Scale", num(10...2000, "px"), \.particles.turbulenceScale), PropRef("particles.turbulenceSpeed", "Turbulence Speed", num(0...400, "%"), \.particles.turbulenceSpeed), PropRef("particles.spin", "Spin", num(-1440...1440, "°/s"), \.particles.spin)]),
            PropGroup(id: "particles.look", title: "Appearance", refs: [PropRef("particles.size", "Size", num(0.5...600, "px"), \.particles.size), PropRef("particles.sizeRandom", "Size Random", pct, \.particles.sizeRandom), PropRef("particles.sizeLife", "Size over Life", .fields(["Birth", "Middle", "Death"], unit: "%"), \.particles.sizeOverLife),
                                                                        PropRef("particles.opacity", "Opacity", pct, \.particles.opacity), PropRef("particles.opacityLife", "Opacity over Life", .fields(["Birth", "Middle", "Death"], unit: "%"), \.particles.opacityOverLife), PropRef("particles.twinkle", "Twinkle", pct, \.particles.twinkle),
                                                                        PropRef("particles.startColor", "Color at Birth", .color, \.particles.startColor), PropRef("particles.endColor", "Color at Death", .color, \.particles.endColor)]),
        ]
    }

    static func find(_ id: String, in l: Layer) -> PropRef? { for g in groups(l) { if let r = g.refs.first(where: { $0.id == id }) { return r } }; return nil }

    /// Everything with keyframes or an expression, for the opened rows of the timeline.
    static func animated(_ l: Layer) -> [PropGroup] {
        groups(l).compactMap { g in
            let refs = g.refs.filter { r in r.get(l).map { $0.isAnimated || $0.hasActiveExpression } ?? false }
            return refs.isEmpty ? nil : PropGroup(id: g.id, title: g.title, refs: refs)
        }
    }
}

extension LayerContent {
    var isCameraOrLight: Bool { switch self { case .camera, .light: return true; default: return false } }
}
