import Foundation

public enum EffectCategory: String, Codable, CaseIterable, Sendable {
    case blur, glow, distort, color, grade, shake, transition, glitch, stylize, generate, time, matte, detail, utility

    public var title: String {
        switch self {
        case .blur: return "Blur & Motion"
        case .glow: return "Glow & Light"
        case .distort: return "Distort & Warp"
        case .color: return "Color Correction"
        case .grade: return "Looks & Grading"
        case .shake: return "Shake & Movement"
        case .transition: return "Transitions"
        case .glitch: return "Glitch & Retro"
        case .stylize: return "Stylize"
        case .generate: return "Generate"
        case .time: return "Time"
        case .matte: return "Keying & Matte"
        case .detail: return "Sharpen & Noise"
        case .utility: return "Utility"
        }
    }

    public var symbol: String {
        switch self {
        case .blur: return "drop"
        case .glow: return "sun.max"
        case .distort: return "tornado"
        case .color: return "slider.horizontal.3"
        case .grade: return "camera.filters"
        case .shake: return "waveform.path"
        case .transition: return "rectangle.on.rectangle.angled"
        case .glitch: return "tv"
        case .stylize: return "paintbrush"
        case .generate: return "wand.and.rays"
        case .time: return "clock.arrow.circlepath"
        case .matte: return "person.crop.rectangle"
        case .detail: return "triangle"
        case .utility: return "wrench.and.screwdriver"
        }
    }
}

public enum ParamKind: Hashable, Sendable {
    case slider(ClosedRange<Double>, unit: String)
    case integer(ClosedRange<Double>)
    /// Degrees, allowed to pass a full turn.
    case angle
    /// Fractions of the layer's frame, with 0.5, 0.5 at the centre.
    case point
    case color
    case toggle
    case choice([String])
    case seed
    /// Flat x, y pairs of a tone curve, with x and y in 0...1.
    case curve
    /// Three values around zero for a color wheel, then a master value.
    case wheel
    /// Another layer in the composition.
    case layer
    /// An imported file.
    case lut
}

public struct ParamSpec: Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let kind: ParamKind
    public let defaults: [Double]
    public let help: String?

    public init(_ id: String, _ name: String, _ kind: ParamKind, _ defaults: [Double], help: String? = nil) {
        self.id = id; self.name = name; self.kind = kind; self.defaults = defaults; self.help = help
    }

    /// Number of values sent to the renderer.
    public var width: Int {
        switch kind {
        case .layer, .lut, .curve: return 0
        default: return defaults.count
        }
    }

    public var canKeyframe: Bool {
        switch kind {
        case .layer, .lut: return false
        default: return true
        }
    }

    // Short builders keep the effect catalog readable.
    public static func s(_ id: String, _ name: String, _ value: Double, _ range: ClosedRange<Double>, _ unit: String = "", help: String? = nil) -> ParamSpec {
        ParamSpec(id, name, .slider(range, unit: unit), [value], help: help)
    }
    public static func pct(_ id: String, _ name: String, _ value: Double, _ range: ClosedRange<Double> = 0...100, help: String? = nil) -> ParamSpec { s(id, name, value, range, "%", help: help) }
    public static func px(_ id: String, _ name: String, _ value: Double, _ range: ClosedRange<Double>, help: String? = nil) -> ParamSpec { s(id, name, value, range, "px", help: help) }
    public static func int(_ id: String, _ name: String, _ value: Double, _ range: ClosedRange<Double>) -> ParamSpec { ParamSpec(id, name, .integer(range), [value]) }
    public static func angle(_ id: String, _ name: String, _ value: Double = 0) -> ParamSpec { ParamSpec(id, name, .angle, [value]) }
    public static func point(_ id: String, _ name: String, _ x: Double = 0.5, _ y: Double = 0.5) -> ParamSpec { ParamSpec(id, name, .point, [x, y]) }
    public static func color(_ id: String, _ name: String, _ r: Double, _ g: Double, _ b: Double) -> ParamSpec { ParamSpec(id, name, .color, [r, g, b, 1]) }
    public static func toggle(_ id: String, _ name: String, _ on: Bool, help: String? = nil) -> ParamSpec { ParamSpec(id, name, .toggle, [on ? 1 : 0], help: help) }
    public static func choice(_ id: String, _ name: String, _ options: [String], _ value: Int = 0) -> ParamSpec { ParamSpec(id, name, .choice(options), [Double(value)]) }
    public static func seed(_ id: String = "seed", _ value: Double = 1) -> ParamSpec { ParamSpec(id, "Random Seed", .seed, [value]) }
    public static func layer(_ id: String, _ name: String) -> ParamSpec { ParamSpec(id, name, .layer, []) }
    public static func curve(_ id: String, _ name: String) -> ParamSpec { ParamSpec(id, name, .curve, [0, 0, 1, 1]) }
    public static func wheel(_ id: String, _ name: String) -> ParamSpec { ParamSpec(id, name, .wheel, [0, 0, 0, 0]) }
}

/// What an effect is and which controls it has. How it draws lives in the renderer.
public struct EffectSpec: Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let category: EffectCategory
    public let summary: String
    public let keywords: [String]
    public let params: [ParamSpec]

    public init(id: String, name: String, category: EffectCategory, summary: String, keywords: [String] = [], params: [ParamSpec]) {
        self.id = id; self.name = name; self.category = category; self.summary = summary; self.keywords = keywords; self.params = params
    }

    public func makeInstance() -> EffectInstance {
        var values: [String: Property] = [:]
        for p in params where p.canKeyframe { values[p.id] = Property(p.defaults) }
        return EffectInstance(typeID: id, name: name, params: values)
    }

    /// Values in declaration order, exactly as the shader reads them.
    public func packed(_ evaluate: (ParamSpec) -> [Double]) -> [Float] {
        var out: [Float] = []
        for p in params where p.width > 0 {
            let v = evaluate(p)
            for i in 0..<p.width { out.append(Float(v.indices.contains(i) ? v[i] : p.defaults[i])) }
        }
        return out
    }

    public func matches(_ query: String) -> Bool {
        let words = query.lowercased().split(separator: " ")
        let text = ([name, category.title, summary] + keywords).joined(separator: " ").lowercased()
        return words.allSatisfy { text.contains($0) }
    }
}
