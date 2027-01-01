import Foundation

public enum PresetKind: String, Codable, CaseIterable, Sendable {
    case effects, color, shake, transition, curve, velocity, text, shape, layer

    public var title: String {
        switch self {
        case .effects: return "Effects"
        case .color: return "Color"
        case .shake: return "Shake"
        case .transition: return "Transition"
        case .curve: return "Graph"
        case .velocity: return "Velocity"
        case .text: return "Text Animation"
        case .shape: return "Shape"
        case .layer: return "Full Layer"
        }
    }
}

/// A reusable piece of a layer. Keyframe times are stored relative to the layer's in point, so a preset lands
/// at the start of whatever it is applied to.
public struct Preset: Codable, Hashable, Identifiable, Sendable {
    public var format = 1
    public var id = UUID()
    public var name: String
    public var kind: PresetKind
    public var created = Date()
    public var effects: [EffectInstance] = []
    public var transformStage: Int?
    public var transform: Transform?
    public var curve: GraphCurve?
    public var retime: Retime?
    public var animators: [TextAnimator] = []
    public var content: LayerContent?
    /// Length of the layer it was saved from.
    public var sourceDuration: Double = 0
    /// Small files the effects need, such as LUTs, keyed by the asset they stand for.
    public var files: [String: Data] = [:]
    public var fileNames: [String: String] = [:]

    public init(name: String, kind: PresetKind) { self.name = name; self.kind = kind }

    /// Captures parts of a layer.
    public static func capture(_ layer: Layer, name: String, kind: PresetKind, effectIDs: Set<UUID>? = nil) -> Preset {
        var p = Preset(name: name, kind: kind)
        let origin = layer.inPoint - layer.startTime
        p.sourceDuration = layer.duration
        func effects() -> [EffectInstance] {
            layer.effects.filter { effectIDs?.contains($0.id) ?? true }.map { e in
                var c = e
                c.params = e.params.mapValues { $0.shifted(by: -origin) }
                c.layerRefs = [:]
                return c
            }
        }
        switch kind {
        case .effects, .color, .shake:
            p.effects = effects()
        case .transition:
            p.effects = effects()
            p.transform = layer.transform.shifted(by: -origin)
        case .velocity:
            var r = layer.retime
            r.speed = r.speed.shifted(by: -origin); r.remap = r.remap.shifted(by: -origin); r.footageBlur = r.footageBlur.shifted(by: -origin)
            p.retime = r
        case .text:
            if case .text(let t) = layer.content { p.animators = t.animators.map { $0.shifted(by: -origin) } }
        case .shape:
            p.content = layer.content
        case .layer:
            p.effects = effects(); p.transformStage = layer.transformStage
            p.transform = layer.transform.shifted(by: -origin)
            if case .text = layer.content { p.content = layer.content }
            if case .shape = layer.content { p.content = layer.content }
            if case .particles = layer.content { p.content = layer.content }
            if case .text3D = layer.content { p.content = layer.content }
        case .curve:
            break
        }
        return p
    }

    /// Applies to a layer. Effects are added after existing ones; nothing already there is removed.
    public func apply(to layer: inout Layer, stretchToFit: Bool = false) {
        let origin = layer.inPoint - layer.startTime
        let factor = stretchToFit && sourceDuration > 0 ? layer.duration / sourceDuration : 1
        func place(_ p: Property) -> Property {
            var q = p
            if factor != 1 { q.stretchKeyframes(Set(q.keyframes.map(\.id)), about: 0, by: factor) }
            return q.shifted(by: origin)
        }
        let added = effects.map { e -> EffectInstance in
            var c = e
            c.id = UUID()
            c.params = e.params.mapValues(place)
            return c
        }
        if let s = transformStage, layer.effects.isEmpty { layer.transformStage = s }
        layer.effects += added
        if let t = transform {
            let old = layer.transform
            var n = t.mapped(place)
            // Placement belongs to the layer, so movement is applied around where the layer already sits.
            let from = t.position.value(at: 0), to = old.position.value(at: origin)
            n.position.mapValues { v in v.indices.map { v[$0] - from[$0] + (to.indices.contains($0) ? to[$0] : 0) } }
            n.positionX.mapValues { [$0[0] - t.positionX.scalar(at: 0) + old.positionX.scalar(at: origin)] }
            n.positionY.mapValues { [$0[0] - t.positionY.scalar(at: 0) + old.positionY.scalar(at: origin)] }
            n.positionZ.mapValues { [$0[0] - t.positionZ.scalar(at: 0) + old.positionZ.scalar(at: origin)] }
            let s0 = t.scale.value(at: 0), s1 = old.scale.value(at: origin)
            n.scale.mapValues { v in v.indices.map { abs(s0[$0]) > 1e-6 ? v[$0] / s0[$0] * s1[$0] : v[$0] } }
            n.anchor = old.anchor
            layer.transform = n
        }
        if var r = retime, layer.content.canRetime {
            r.speed = place(r.speed); r.remap = place(r.remap); r.footageBlur = place(r.footageBlur)
            // The clip keeps beginning on the frame it began on.
            r.pin(RetimeMap(retime: layer.retime, sourceDuration: nil).rawSourceTime(origin), at: origin)
            layer.retime = r
        }
        if !animators.isEmpty, case .text(var t) = layer.content {
            t.animators += animators.map { a in var c = a.mapped(place); c.id = UUID(); return c }
            layer.content = .text(t)
        }
        if let content {
            switch (content, layer.content) {
            case (.text(let saved), .text(let current)):
                var t = saved
                t.string = current.string; t.timedStrings = current.timedStrings
                layer.content = .text(t)
            case (.shape, .shape), (.particles, .particles): layer.content = content
            case (.text3D(let saved), .text3D(let current)):
                var t = saved
                t.string = current.string
                layer.content = .text3D(t)
            default: break
            }
        }
    }
}

public extension Property {
    func shifted(by delta: Double) -> Property {
        guard delta != 0, isAnimated else { return self }
        var p = self
        p.replaceKeyframes(keyframes.map { var k = $0; k.time += delta; return k })
        return p
    }
}

public extension Transform {
    func mapped(_ f: (Property) -> Property) -> Transform {
        var t = self
        t.anchor = f(anchor); t.position = f(position); t.positionX = f(positionX); t.positionY = f(positionY); t.positionZ = f(positionZ)
        t.scale = f(scale); t.orientation = f(orientation); t.rotationX = f(rotationX); t.rotationY = f(rotationY)
        t.rotation = f(rotation); t.opacity = f(opacity)
        return t
    }
    func shifted(by delta: Double) -> Transform { mapped { $0.shifted(by: delta) } }
}

public extension TextAnimator {
    func mapped(_ f: (Property) -> Property) -> TextAnimator {
        var a = self
        a.position = f(position); a.anchor = f(anchor); a.scale = f(scale); a.rotation = f(rotation); a.skew = f(skew)
        a.opacity = f(opacity); a.tracking = f(tracking); a.baselineShift = f(baselineShift); a.blur = f(blur)
        a.strokeWidth = f(strokeWidth); a.fillHue = f(fillHue); a.fillColor = fillColor.map(f); a.characterOffset = f(characterOffset)
        a.selector.start = f(selector.start); a.selector.end = f(selector.end); a.selector.offset = f(selector.offset)
        a.selector.amount = f(selector.amount); a.selector.easeHigh = f(selector.easeHigh); a.selector.easeLow = f(selector.easeLow)
        a.selector.smoothness = f(selector.smoothness); a.selector.wigglesPerSecond = f(selector.wigglesPerSecond)
        a.selector.correlation = f(selector.correlation)
        return a
    }
    func shifted(by delta: Double) -> TextAnimator { mapped { $0.shifted(by: delta) } }
}

/// Presets on disk, one readable JSON file each. The same file is what gets shared.
public final class PresetStore: @unchecked Sendable {
    public let folder: URL
    public static let fileExtension = "fluxpreset"

    public init(folder: URL) throws {
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private func url(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString).appendingPathExtension(Self.fileExtension) }

    public func list() -> [Preset] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == Self.fileExtension }
            .compactMap { try? Self.read($0) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func save(_ preset: Preset) throws { try ProjectStore.encoder.encode(preset).write(to: url(preset.id), options: .atomic) }
    public func delete(_ id: UUID) throws { try FileManager.default.removeItem(at: url(id)) }

    /// Writes a copy with a readable file name for sharing.
    public func export(_ preset: Preset, to directory: URL) throws -> URL {
        let safe = String(preset.name.map { $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" ? $0 : "-" })
        let out = directory.appendingPathComponent(safe.isEmpty ? "Preset" : safe).appendingPathExtension(Self.fileExtension)
        try ProjectStore.encoder.encode(preset).write(to: out, options: .atomic)
        return out
    }

    public static func read(_ url: URL) throws -> Preset {
        let data = try Data(contentsOf: url)
        guard let p = try? ProjectStore.decoder.decode(Preset.self, from: data) else { throw FluxoraError.notAFluxoraFile }
        guard p.format <= 1 else { throw FluxoraError.newerFormat(p.format) }
        return p
    }

    @discardableResult
    public func importPreset(_ file: URL) throws -> Preset {
        var p = try Self.read(file)
        p.id = UUID()
        try save(p)
        return p
    }
}
