import Foundation

public struct MotionBlurSettings: Codable, Hashable, Sendable {
    public var isEnabled = true
    /// Degrees. 180 is a natural film look, 360 is fully open.
    public var shutterAngle = 180.0
    /// Degrees. -90 centres a 180 degree shutter on the frame.
    public var shutterPhase = -90.0
    /// Most samples used for a fast moving layer.
    public var samples = 32
    public init() {}
}

public struct LayerGroup: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var name: String
    public var colorLabel: Int
    public var isCollapsed = false
    public init(name: String, colorLabel: Int = 0) { self.name = name; self.colorLabel = colorLabel }
}

public struct Composition: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var name: String
    public var width: Int
    public var height: Int
    public var fps: Double
    public var duration: Double
    public var background: [Double] = [0, 0, 0, 1]
    /// First layer is on top.
    public var layers: [Layer] = []
    public var groups: [LayerGroup] = []
    public var markers: [Marker] = []
    public var workArea: ClosedRange<Double>?
    public var motionBlur = MotionBlurSettings()
    /// Blends in linear light, which keeps glows and soft edges bright.
    public var blendsInLinearLight = false

    public init(name: String, width: Int, height: Int, fps: Double, duration: Double) {
        self.name = name; self.width = width; self.height = height; self.fps = fps; self.duration = duration
    }

    public var frameDuration: Double { 1 / fps }
    public var frameCount: Int { max(1, Int((duration * fps).rounded())) }
    public var size: Vec2 { Vec2(Double(width), Double(height)) }
    public func frame(at time: Double) -> Int { Int((time * fps + 1e-4).rounded(.down)) }
    public func time(ofFrame frame: Int) -> Double { Double(frame) / fps }
    public func snapped(_ time: Double) -> Double { (time * fps).rounded() / fps }
    public var playRange: ClosedRange<Double> { workArea ?? 0...duration }

    public func layer(_ id: UUID?) -> Layer? { id.flatMap { id in layers.first { $0.id == id } } }
    public func index(of id: UUID) -> Int? { layers.firstIndex { $0.id == id } }

    /// Minutes:seconds:frames at the composition's own rate.
    public func timecode(_ time: Double) -> String {
        let total = Int((max(0, time) * fps).rounded()), rate = max(1, Int(fps.rounded()))
        let seconds = total / rate
        return String(format: "%02d:%02d:%02d", seconds / 60, seconds % 60, total % rate)
    }
}

public enum AssetKind: String, Codable, Sendable { case video, image, audio, lut, font }

public struct Asset: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var name: String
    public var kind: AssetKind
    /// File name inside the project's Media folder.
    public var fileName: String
    public var duration: Double = 0
    public var width: Int = 0
    public var height: Int = 0
    public var fps: Double = 0
    public var hasAudio = false
    public var isHDR = false
    /// Smaller copy used only while editing.
    public var proxyFileName: String?

    public init(name: String, kind: AssetKind, fileName: String) { self.name = name; self.kind = kind; self.fileName = fileName }
    public var frameDuration: Double { fps > 0 ? 1 / fps : 1.0 / 30 }
}

public struct Project: Codable, Hashable, Identifiable, Sendable {
    public static let currentFormat = 1

    public var format = Project.currentFormat
    public var id = UUID()
    public var name: String
    public var created = Date()
    public var modified = Date()
    public var compositions: [Composition]
    public var mainCompositionID: UUID
    public var assets: [Asset] = []

    public init(name: String, composition: Composition) {
        self.name = name; compositions = [composition]; mainCompositionID = composition.id
    }

    public func composition(_ id: UUID) -> Composition? { compositions.first { $0.id == id } }
    public func asset(_ id: UUID?) -> Asset? { id.flatMap { id in assets.first { $0.id == id } } }
    public var mainComposition: Composition { composition(mainCompositionID) ?? compositions[0] }

    public mutating func update(_ id: UUID, _ change: (inout Composition) -> Void) {
        guard let i = compositions.firstIndex(where: { $0.id == id }) else { return }
        change(&compositions[i])
    }

    public mutating func updateLayer(_ layerID: UUID, in compID: UUID, _ change: (inout Layer) -> Void) {
        update(compID) { comp in
            guard let i = comp.index(of: layerID) else { return }
            change(&comp.layers[i])
        }
    }

    /// True when nesting `child` inside `parent` would make a composition contain itself.
    public func wouldCreateCycle(nesting child: UUID, in parent: UUID) -> Bool {
        if child == parent { return true }
        var visited = Set<UUID>(), stack = [child]
        while let id = stack.popLast() {
            guard visited.insert(id).inserted, let comp = composition(id) else { continue }
            for layer in comp.layers {
                if case .composition(let next) = layer.content {
                    if next == parent { return true }
                    stack.append(next)
                }
            }
        }
        return false
    }

    /// Pixel size of a layer's own frame.
    public func size(of layer: Layer, in comp: Composition) -> Vec2 {
        switch layer.content {
        case .video(let id), .image(let id):
            guard let a = asset(id), a.width > 0 else { return comp.size }
            return Vec2(Double(a.width), Double(a.height))
        case .composition(let id): return composition(id)?.size ?? comp.size
        case .solid(let s): return Vec2(s.width, s.height)
        case .null: return Vec2(100, 100)
        default: return comp.size
        }
    }

    /// Length of the media behind a layer, or nil when it can run forever.
    public func sourceDuration(of layer: Layer) -> Double? {
        switch layer.content {
        case .video(let id), .audio(let id): return asset(id)?.duration
        case .composition(let id): return composition(id)?.duration
        default: return nil
        }
    }

    public var usedAssetIDs: Set<UUID> {
        var used = Set<UUID>()
        for layer in compositions.flatMap(\.layers) {
            if let id = layer.content.assetID { used.insert(id) }
            switch layer.content {
            case .text(let t): if let id = t.fontAssetID { used.insert(id) }
            case .text3D(let t): for id in [t.fontAssetID, t.environmentAssetID] { if let id { used.insert(id) } }
            default: break
            }
            for e in layer.effects { used.formUnion(e.assetRefs.values) }
        }
        return used
    }
}

public struct CompositionPreset: Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public let width: Int
    public let height: Int
    public static let all: [CompositionPreset] = [
        .init(name: "Vertical 9:16", width: 1080, height: 1920),
        .init(name: "Portrait 4:5", width: 1080, height: 1350),
        .init(name: "Square 1:1", width: 1080, height: 1080),
        .init(name: "Wide 16:9", width: 1920, height: 1080),
        .init(name: "Cinema 21:9", width: 2560, height: 1080),
        .init(name: "Classic 4:3", width: 1440, height: 1080),
        .init(name: "4K Wide", width: 3840, height: 2160),
        .init(name: "4K Vertical", width: 2160, height: 3840),
    ]
    public static let frameRates: [Double] = [23.976, 24, 25, 29.97, 30, 48, 50, 59.94, 60, 120]
}
