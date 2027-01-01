import QuartzCore
import SwiftUI
import UIKit
import simd
import FluxoraCore
import FluxoraRender

/// Everything that makes the preview redraw its handles.
struct CanvasStamp: Equatable {
    var revision: Int
    var comp: UUID
    var time: Double
    var selection: Set<UUID>
    var primary: UUID?
    var tool: CanvasTool
    var path: PathTarget?
    var isPlaying: Bool
    var showsHandles: Bool
    var showsGuides: Bool
    var transparent: Bool
    var track: TrackDraft
    var effect: UUID?
}

struct CanvasPanel: View {
    let editor: EditorModel
    var body: some View {
        Representable(editor: editor, stamp: CanvasStamp(revision: editor.revision, comp: editor.compID, time: editor.time, selection: editor.selection, primary: editor.primaryID, tool: editor.tool, path: editor.pathTarget, isPlaying: editor.isPlaying,
                                                         showsHandles: editor.showsHandles, showsGuides: editor.showsGuides, transparent: editor.showsTransparency, track: editor.trackDraft, effect: editor.activeEffect))
    }

    private struct Representable: UIViewRepresentable {
        let editor: EditorModel
        let stamp: CanvasStamp
        func makeUIView(context: Context) -> CanvasView { CanvasView(editor) }
        func updateUIView(_ v: CanvasView, context: Context) { v.update(stamp) }
    }
}

/// The preview. Shows finished frames, and lets layers, masks, tracking areas and cameras be edited by touch.
final class CanvasView: UIView, UIGestureRecognizerDelegate {
    private let editor: EditorModel
    private let screen = MetalView(), overlay = Overlay()
    private var stamp: CanvasStamp?
    /// Magnification on top of fitting the frame, and how far it is moved.
    private var zoom: CGFloat = 1
    private var shift = CGPoint.zero
    private(set) var frameRect = CGRect.zero
    private var drag = Drag.none
    private var gesture = ""
    private var startPoint = CGPoint.zero
    private var guides: [CGFloat?] = [nil, nil]
    /// Point picked on the path being edited.
    private(set) var pickedVertex: Int?
    private var base: Project?
    private var lastScale: CGFloat = 1, lastRotation: CGFloat = 0, lastPan = CGPoint.zero
    private let pan = UIPanGestureRecognizer(), pinch = UIPinchGestureRecognizer(), turn = UIRotationGestureRecognizer(), tap = UITapGestureRecognizer(), double = UITapGestureRecognizer()

    private enum Drag {
        case none, canvas, move([UUID: Vec2]), scale(corner: Vec2, start: [Double], from: Vec2, size: Vec2), anchor
        case vertex(Int), handle(Int, outgoing: Bool), newVertex(Int), effectPoint(UUID, String)
        case trackPoint(Vec2), trackSize, trackSearch, trackCorner(Int), orbit
    }

    final class MetalView: UIView { override class var layerClass: AnyClass { CAMetalLayer.self } }
    final class Overlay: UIView {
        var painter: ((CGContext) -> Void)?
        override func draw(_ rect: CGRect) { if let c = UIGraphicsGetCurrentContext() { painter?(c) } }
    }

    init(_ editor: EditorModel) {
        self.editor = editor
        super.init(frame: .zero)
        clipsToBounds = true
        backgroundColor = Theme.back
        screen.isUserInteractionEnabled = false
        addSubview(screen)
        overlay.isOpaque = false; overlay.backgroundColor = .clear; overlay.isUserInteractionEnabled = false; overlay.contentMode = .redraw
        overlay.painter = { [weak self] in self?.paint($0) }
        addSubview(overlay)
        for g in [pan, pinch, turn, tap, double] as [UIGestureRecognizer] { g.delegate = self; addGestureRecognizer(g) }
        pan.addTarget(self, action: #selector(panned)); pan.maximumNumberOfTouches = 2
        pinch.addTarget(self, action: #selector(pinched)); turn.addTarget(self, action: #selector(turned))
        tap.addTarget(self, action: #selector(tapped))
        double.numberOfTapsRequired = 2; double.addTarget(self, action: #selector(doubleTapped))
        editor.preview.layer = screen.layer as? CAMetalLayer
        isAccessibilityElement = true
        accessibilityIdentifier = "canvas"
        accessibilityLabel = "Preview"
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ s: CanvasStamp) {
        let old = stamp
        stamp = s
        if old?.comp != s.comp { zoom = 1; shift = .zero }
        if old?.path != s.path { pickedVertex = nil }
        if old?.comp != s.comp || old?.revision != s.revision { setNeedsLayout() }
        screen.backgroundColor = s.transparent ? Self.checker : .black
        overlay.setNeedsDisplay()
    }

    private static let checker: UIColor = {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { c in
            UIColor(white: 0.62, alpha: 1).setFill(); c.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
            UIColor(white: 0.46, alpha: 1).setFill(); c.fill(CGRect(x: 0, y: 0, width: 8, height: 8)); c.fill(CGRect(x: 8, y: 8, width: 8, height: 8))
        }
        return UIColor(patternImage: image)
    }()

    override func layoutSubviews() {
        super.layoutSubviews()
        let c = editor.comp, room = bounds.insetBy(dx: 8, dy: 8)
        guard room.width > 20, room.height > 20 else { return }
        let k = min(room.width / CGFloat(c.width), room.height / CGFloat(c.height)), size = CGSize(width: CGFloat(c.width) * k * zoom, height: CGFloat(c.height) * k * zoom)
        shift.x = min(max(shift.x, -size.width / 2), size.width / 2); shift.y = min(max(shift.y, -size.height / 2), size.height / 2)
        frameRect = CGRect(x: bounds.midX - size.width / 2 + shift.x, y: bounds.midY - size.height / 2 + shift.y, width: size.width, height: size.height)
        screen.frame = frameRect
        overlay.frame = bounds
        overlay.setNeedsDisplay()
        editor.canvasPixels = Double(max(size.width, size.height)) * Double(window?.screen.scale ?? 2)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { editor.preview.layer = screen.layer as? CAMetalLayer }
    }

    // MARK: Coordinates

    private var k: Double { Double(frameRect.width) / Double(max(editor.comp.width, 1)) }
    private func toView(_ p: Vec2) -> CGPoint { CGPoint(x: Double(frameRect.minX) + p.x * k, y: Double(frameRect.minY) + p.y * k) }
    private func toComp(_ p: CGPoint) -> Vec2 { Vec2(Double(p.x - frameRect.minX) / k, Double(p.y - frameRect.minY) / k) }

    private func matrix(_ l: Layer) -> simd_double4x4 { let e = editor.evaluator; return e.screenMatrix(l, at: editor.time, camera: l.is3D ? e.camera(at: editor.time) : nil) }
    /// Parent space to screen, which is where positions live.
    private func parentMatrix(_ l: Layer) -> simd_double4x4 { var plain = l; plain.transform = Transform(); plain.autoOrients = false; return matrix(plain) }
    private func bounds(of l: Layer) -> CGRect { LayerBounds.rect(of: l, in: editor.evaluator, at: editor.time, mediaFolder: editor.mediaFolder) }

    private func corners(_ l: Layer) -> [CGPoint] {
        let r = bounds(of: l), m = matrix(l)
        return [Vec2(r.minX, r.minY), Vec2(r.maxX, r.minY), Vec2(r.maxX, r.maxY), Vec2(r.minX, r.maxY)].map { toView(m.project($0)) }
    }

    /// Solves which point of a layer is under a spot on screen, also in perspective.
    private func toLayer(_ target: Vec2, _ m: simd_double4x4, from guess: Vec2) -> Vec2 {
        var x = guess
        for _ in 0..<12 {
            let p = m.project(x), dx = m.project(x + Vec2(0.5, 0)) - p, dy = m.project(x + Vec2(0, 0.5)) - p, e = target - p
            let det = (dx.x * dy.y - dx.y * dy.x) * 4
            guard abs(det) > 1e-12, det.isFinite else { break }
            let step = Vec2((e.x * dy.y - e.y * dy.x) * 2 / det, (dx.x * e.y - dx.y * e.x) * 2 / det)
            x += step
            if abs(step.x) + abs(step.y) < 1e-4 { break }
        }
        return x
    }
    private func layerPoint(_ p: CGPoint, _ l: Layer) -> Vec2 { let r = bounds(of: l); return toLayer(toComp(p), matrix(l), from: Vec2(r.midX, r.midY)) }

    private func hit(_ p: CGPoint) -> Layer? {
        editor.comp.layers.first { l in
            guard l.isVisible, !l.isLocked, l.isActive(at: editor.time), l.content.isVisual || l.content.isNull else { return false }
            let c = corners(l), path = UIBezierPath()
            path.move(to: c[0]); c.dropFirst().forEach { path.addLine(to: $0) }; path.close()
            return path.contains(p)
        }
    }

    private var active: Layer? { editor.primary.flatMap { $0.isActive(at: editor.time) ? $0 : nil } }

    // MARK: Painting

    private func line(_ c: CGContext, _ points: [CGPoint], closed: Bool, color: UIColor, width: CGFloat = 1.5) {
        guard let first = points.first else { return }
        for (w, k) in [(width + 1.5, UIColor.black.withAlphaComponent(0.45)), (width, color)] {
            c.beginPath(); c.move(to: first); points.dropFirst().forEach { c.addLine(to: $0) }
            if closed { c.closePath() }
            c.setStrokeColor(k.cgColor); c.setLineWidth(w); c.strokePath()
        }
    }
    private func dot(_ c: CGContext, _ p: CGPoint, _ size: CGFloat, fill: UIColor, round: Bool = false, line: UIColor = .black) {
        let r = CGRect(x: p.x - size / 2, y: p.y - size / 2, width: size, height: size)
        c.setFillColor(fill.cgColor); c.setStrokeColor(line.withAlphaComponent(0.7).cgColor); c.setLineWidth(1)
        if round { c.fillEllipse(in: r); c.strokeEllipse(in: r) } else { c.fill(r); c.stroke(r) }
    }
    private func cross(_ c: CGContext, _ p: CGPoint, _ size: CGFloat, color: UIColor) {
        line(c, [CGPoint(x: p.x - size, y: p.y), CGPoint(x: p.x + size, y: p.y)], closed: false, color: color, width: 1)
        line(c, [CGPoint(x: p.x, y: p.y - size), CGPoint(x: p.x, y: p.y + size)], closed: false, color: color, width: 1)
    }

    private func paint(_ c: CGContext) {
        guard let s = stamp else { return }
        if s.showsGuides { paintGuides(c) }
        guard !s.isPlaying else { return }
        for x in guides[0].map({ [$0] }) ?? [] { line(c, [CGPoint(x: x, y: frameRect.minY), CGPoint(x: x, y: frameRect.maxY)], closed: false, color: Theme.accent, width: 1) }
        for y in guides[1].map({ [$0] }) ?? [] { line(c, [CGPoint(x: frameRect.minX, y: y), CGPoint(x: frameRect.maxX, y: y)], closed: false, color: Theme.accent, width: 1) }
        guard s.showsHandles else { return }
        for l in editor.selected where l.id != s.primary && l.isActive(at: s.time) && !l.content.isCameraOrLight {
            if case .audio = l.content { continue }
            line(c, corners(l), closed: true, color: Theme.accent.withAlphaComponent(0.6), width: 1)
        }
        guard let l = active else { return }
        switch l.content { case .audio, .camera: return; default: break }
        let m = matrix(l)
        if s.tool == .trackPoint || s.tool == .trackRegion { paintTrack(c, m); return }
        if s.path != nil { paintPath(c, m); return }
        paintMotionPath(c, l)
        if l.content.isCameraOrLight {
            let p = editor.evaluator.position(l, at: s.time), at = toView(editor.evaluator.camera(at: s.time).projection(center: editor.comp.size / 2).project(transformed(editor.evaluator.camera(at: s.time).view, p)).xy)
            dot(c, at, 16, fill: Theme.key, round: true)
            return
        }
        let q = corners(l)
        line(c, q, closed: true, color: Theme.accent)
        if !l.isLocked {
            for i in 0..<4 { dot(c, q[i], 9, fill: .white); dot(c, CGPoint(x: (q[i].x + q[(i + 1) % 4].x) / 2, y: (q[i].y + q[(i + 1) % 4].y) / 2), 7, fill: .white) }
            let a = editor.evaluator.value(l.transform.anchor, l, at: s.time), at = toView(m.project(Vec2(a[0], a[1])))
            cross(c, at, 9, color: Theme.accent); dot(c, at, 7, fill: Theme.accent, round: true)
        }
        for p in effectPoints(l) { let at = toView(m.project(p.at)); cross(c, at, 12, color: Theme.key); dot(c, at, 10, fill: Theme.key, round: true); label(c, p.name, CGPoint(x: at.x + 10, y: at.y + 6)) }
    }

    private func transformed(_ m: simd_double4x4, _ p: [Double]) -> Vec3 { let v = m * SIMD4(p[0], p[1], p.count > 2 ? p[2] : 0, 1); return Vec3(v.x, v.y, v.z) }
    private typealias Vec3 = SIMD3<Double>

    private func label(_ c: CGContext, _ s: String, _ p: CGPoint) {
        let a: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: UIColor.white, .strokeColor: UIColor.black.withAlphaComponent(0.6), .strokeWidth: -2.5]
        (s as NSString).draw(at: p, withAttributes: a)
    }

    private func paintGuides(_ c: CGContext) {
        let r = frameRect
        c.saveGState(); c.setLineWidth(0.7)
        c.setStrokeColor(UIColor.white.withAlphaComponent(0.55).cgColor)
        for i in 1..<3 {
            let x = r.minX + r.width * CGFloat(i) / 3, y = r.minY + r.height * CGFloat(i) / 3
            c.move(to: CGPoint(x: x, y: r.minY)); c.addLine(to: CGPoint(x: x, y: r.maxY)); c.move(to: CGPoint(x: r.minX, y: y)); c.addLine(to: CGPoint(x: r.maxX, y: y))
        }
        c.strokePath()
        c.setLineDash(phase: 0, lengths: [4, 3])
        c.stroke(r.insetBy(dx: r.width * 0.05, dy: r.height * 0.05)); c.stroke(r.insetBy(dx: r.width * 0.1, dy: r.height * 0.1))
        c.restoreGState()
        cross(c, CGPoint(x: r.midX, y: r.midY), 8, color: .white)
    }

    private func paintMotionPath(_ c: CGContext, _ l: Layer) {
        guard !l.transform.separatesPosition, l.transform.position.keyframes.count > 1 else { return }
        let m = parentMatrix(l), points = l.transform.position.sampledMotionPath().map { toView(m.project(SIMD3($0[0], $0[1], $0.count > 2 ? $0[2] : 0)).xy) }
        line(c, points, closed: false, color: Theme.key, width: 1)
        for key in l.transform.position.keyframes { dot(c, toView(m.project(SIMD3(key.value[0], key.value[1], key.value.count > 2 ? key.value[2] : 0)).xy), 6, fill: Theme.key) }
    }

    private func paintPath(_ c: CGContext, _ m: simd_double4x4) {
        guard let path = editor.editedPath else { return }
        func at(_ p: Vec2) -> CGPoint { toView(m.project(p)) }
        line(c, path.flattened(tolerance: 0.5 / max(k, 0.01)).map(at), closed: path.isClosed, color: Theme.key)
        for (i, v) in path.vertices.enumerated() {
            let p = at(v.point), isPicked = i == pickedVertex
            if isPicked || path.vertices.count < 9 {
                for t in [v.inTangent, v.outTangent] where t != .zero { let h = at(v.point + t); line(c, [p, h], closed: false, color: Theme.key, width: 1); dot(c, h, 7, fill: .white, round: true) }
            }
            dot(c, p, isPicked ? 11 : 9, fill: isPicked ? Theme.accent : .white)
        }
    }

    private func paintTrack(_ c: CGContext, _ m: simd_double4x4) {
        let d = editor.trackDraft
        func at(_ p: Vec2) -> CGPoint { toView(m.project(p)) }
        func box(_ h: Double) -> [CGPoint] { [Vec2(-h, -h), Vec2(h, -h), Vec2(h, h), Vec2(-h, h)].map { at(d.point + $0) } }
        if editor.tool == .trackPoint {
            line(c, box(d.search), closed: true, color: .white, width: 1); line(c, box(d.pattern), closed: true, color: Theme.key)
            dot(c, box(d.search)[2], 10, fill: .white); dot(c, box(d.pattern)[2], 10, fill: Theme.key); cross(c, at(d.point), 8, color: Theme.key)
        } else if d.corners.count == 4 {
            line(c, d.corners.map(at), closed: true, color: Theme.key)
            for (i, p) in d.corners.enumerated() { dot(c, at(p), 11, fill: Theme.key); label(c, "\(i + 1)", CGPoint(x: at(p).x + 7, y: at(p).y + 5)) }
        }
    }

    /// Positions that belong to the effect being worked on.
    private func effectPoints(_ l: Layer) -> [(id: String, name: String, at: Vec2)] {
        guard let id = editor.activeEffect, let e = l.effects.first(where: { $0.id == id }), e.isEnabled, let spec = EffectCatalog.spec(e.typeID) else { return [] }
        let size = editor.project.size(of: l, in: editor.comp)
        return spec.params.filter { $0.kind == .point }.map { p in
            let v = editor.evaluator.value(e.params[p.id] ?? Property(p.defaults), l, at: editor.time)
            return (p.id, p.name, Vec2(v[0], v[1]) * size)
        }
    }

    // MARK: Gestures

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith o: UIGestureRecognizer) -> Bool {
        let free: [UIGestureRecognizer] = [pan, pinch, turn]
        return free.contains(g) && free.contains(o)
    }
    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g === double { return hit(g.location(in: self)).map { $0.content.opensOnDoubleTap } ?? true }
        return true
    }

    private func near(_ a: CGPoint, _ b: CGPoint, _ r: CGFloat = 24) -> Bool { hypot(a.x - b.x, a.y - b.y) < r }
    private var usesCanvasGestures: Bool { editor.tool == .hand || active == nil || editor.pathTarget != nil || editor.tool == .trackPoint || editor.tool == .trackRegion || active?.isLocked == true || active?.content.hasPlace == false }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        let p = g.location(in: self)
        guard !editor.isPlaying else { editor.pause(); return }
        if editor.pathTarget != nil, let l = active, let path = editor.editedPath {
            let m = matrix(l)
            if let i = path.vertices.indices.min(by: { hypot2(toView(m.project(path.vertices[$0].point)), p) < hypot2(toView(m.project(path.vertices[$1].point)), p) }), near(toView(m.project(path.vertices[i].point)), p) {
                if editor.tool == .pen, i == 0, !path.isClosed, path.vertices.count > 2 { var c = path; c.isClosed = true; editor.changeAllShapes("Close Path") { $0.isClosed = true }; editor.tool = .select; return }
                pick(pickedVertex == i ? nil : i)
                return
            }
            if editor.tool == .pen {
                let at = layerPoint(p, l)
                if path.isClosed { if let n = path.nearest(to: at), n.distance * k < 30 { editor.changeAllShapes("Add Point") { $0.insertVertex(segment: n.segment, at: n.u) }; pick(n.segment + 1) } }
                else { editor.changeAllShapes("Add Point") { $0.vertices.append(PathVertex(at)) }; pick(path.vertices.count) }
                return
            }
            pick(nil)
            return
        }
        if editor.tool == .trackPoint, let l = active { editor.trackDraft.point = layerPoint(p, l); return }
        if editor.tool == .hand { return }
        editor.select(hit(p)?.id, adding: editor.isMultiSelecting)
    }
    private func hypot2(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

    private func pick(_ i: Int?) { pickedVertex = i; editor.pickedVertex = i; overlay.setNeedsDisplay() }

    @objc private func doubleTapped(_ g: UITapGestureRecognizer) {
        if let l = hit(g.location(in: self)), l.content.opensOnDoubleTap {
            editor.select(l.id)
            switch l.content {
            case .composition(let id): editor.openComp(id)
            case .text(let t): editor.text = TextEntry(title: "Text", value: t.string, hasLines: true) { [editor] s in editor.editLayer(l.id, "Edit Text") { $0.text.string = s } }
            case .text3D(let t): editor.text = TextEntry(title: "3D Text", value: t.string) { [editor] s in editor.editLayer(l.id, "Edit Text") { $0.text3D.string = s } }
            default: break
            }
        } else { zoom = 1; shift = .zero; setNeedsLayout() }
    }

    private func begin(_ p: CGPoint) -> Drag {
        if editor.tool == .hand { return .canvas }
        if let l = active, !l.isLocked {
            let m = matrix(l)
            if editor.pathTarget != nil, let path = editor.editedPath {
                if let i = pickedVertex, path.vertices.indices.contains(i) {
                    let v = path.vertices[i]
                    if v.outTangent != .zero, near(toView(m.project(v.point + v.outTangent)), p) { return .handle(i, outgoing: true) }
                    if v.inTangent != .zero, near(toView(m.project(v.point + v.inTangent)), p) { return .handle(i, outgoing: false) }
                }
                if let i = path.vertices.indices.first(where: { near(toView(m.project(path.vertices[$0].point)), p) }) { pick(i); return .vertex(i) }
                if editor.tool == .pen, !path.isClosed {
                    let at = layerPoint(p, l)
                    gesture = editor.newGesture("pen")
                    editor.changeAllShapes("Add Point") { $0.vertices.append(PathVertex(at)) }
                    pick(path.vertices.count)
                    return .newVertex(path.vertices.count)
                }
                return .canvas
            }
            let d = editor.trackDraft
            if editor.tool == .trackPoint {
                if near(toView(m.project(d.point + Vec2(d.pattern, d.pattern))), p) { return .trackSize }
                if near(toView(m.project(d.point + Vec2(d.search, d.search))), p) { return .trackSearch }
                return .trackPoint(d.point - layerPoint(p, l))
            }
            if editor.tool == .trackRegion { if let i = d.corners.indices.first(where: { near(toView(m.project(d.corners[$0])), p, 30) }) { return .trackCorner(i) }; return .canvas }
            if case .camera = l.content { return .orbit }
            if l.content.hasPlace, editor.showsHandles {
                for q in effectPoints(l) where near(toView(m.project(q.at)), p) { return .effectPoint(editor.activeEffect!, q.id) }
                let c = corners(l), r = bounds(of: l)
                let spots: [(Vec2, CGPoint)] = (0..<4).flatMap { i -> [(Vec2, CGPoint)] in
                    let names = [Vec2(-1, -1), Vec2(1, -1), Vec2(1, 1), Vec2(-1, 1)], a = names[i], b = names[(i + 1) % 4]
                    return [(a, c[i]), ((a + b) / 2, CGPoint(x: (c[i].x + c[(i + 1) % 4].x) / 2, y: (c[i].y + c[(i + 1) % 4].y) / 2))]
                }
                // Small layers would otherwise be covered by their own handles.
                let reach = min(24, max(10, hypot(c[0].x - c[2].x, c[0].y - c[2].y) / 5))
                if let s = spots.filter({ near($0.1, p, reach) }).min(by: { hypot2($0.1, p) < hypot2($1.1, p) }) {
                    return .scale(corner: s.0, start: editor.value(PropRef("transform.scale", "", .angle, \.transform.scale), l), from: toComp(p), size: Vec2(r.width, r.height))
                }
            }
        }
        guard editor.tool == .select else { return .canvas }
        if editor.selection.isEmpty || active.map({ !$0.content.hasPlace }) ?? true { if let l = hit(p) { editor.select(l.id) } else { return .canvas } }
        else if let l = active, hit(p)?.id != l.id, let other = hit(p), !editor.selection.contains(other.id), !UIBezierPath(points: corners(l)).contains(p) { editor.select(other.id) }
        let e = editor.evaluator
        var starts: [UUID: Vec2] = [:]
        for l in editor.selected where !l.isLocked && l.content.hasPlace && !(l.parentID.map { editor.selection.contains($0) } ?? false) { let v = e.position(l, at: editor.time); starts[l.id] = Vec2(v[0], v[1]) }
        return starts.isEmpty ? .canvas : .move(starts)
    }

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        let p = g.location(in: self), moved = g.translation(in: self)
        switch g.state {
        case .began:
            if editor.isPlaying { editor.pause() }
            gesture = editor.newGesture()
            let from = CGPoint(x: p.x - moved.x, y: p.y - moved.y)
            startPoint = from
            lastPan = .zero
            drag = g.numberOfTouches > 1 && usesCanvasGestures ? .canvas : begin(from)
            base = editor.project
            if case .scale = drag { Haptic.tap() }
        case .changed:
            let step = CGPoint(x: moved.x - lastPan.x, y: moved.y - lastPan.y)
            lastPan = moved
            apply(p, moved, step, touches: g.numberOfTouches)
        default:
            drag = .none
            guides = [nil, nil]
            editor.endGesture()
            overlay.setNeedsDisplay()
        }
    }

    private func apply(_ p: CGPoint, _ moved: CGPoint, _ step: CGPoint, touches: Int) {
        let t = editor.time
        switch drag {
        case .none: break
        case .canvas:
            shift.x += step.x; shift.y += step.y
            setNeedsLayout()
        case .move(let starts):
            var d = Vec2(Double(moved.x), Double(moved.y)) / k
            d = snapped(d, starts)
            let e = editor.evaluator
            var targets: [UUID: [Double]] = [:]
            for (id, start) in starts {
                guard let l = editor.comp.layer(id) else { continue }
                // Dragging follows the finger through parents and perspective.
                let m = parentMatrix(l), now = e.position(l, at: t), z = now.count > 2 ? now[2] : 0
                func at(_ v: Vec2) -> Vec2 { m.project(SIMD3(v.x, v.y, z)).xy }
                let goal = at(start) + d
                var x = Vec2(now[0], now[1])
                for _ in 0..<8 {
                    let q = at(x), dx = (at(x + Vec2(0.5, 0)) - q) * 2, dy = (at(x + Vec2(0, 0.5)) - q) * 2, r = goal - q, det = dx.x * dy.y - dx.y * dy.x
                    guard abs(det) > 1e-12 else { break }
                    x += Vec2((r.x * dy.y - r.y * dy.x) / det, (dx.x * r.y - dx.y * r.x) / det)
                }
                targets[id] = [x.x, x.y, z]
            }
            editor.editComp("Move", gesture: gesture) { c in
                for (id, v) in targets { if let i = c.index(of: id) { let local = c.layers[i].localTime(t); c.layers[i].transform.setPosition(v, at: local) } }
            }
        case .scale(let corner, let start, let from, let size):
            guard let l = active else { return }
            let m = matrix(l), a = editor.evaluator.value(l.transform.anchor, l, at: t), pivot = m.project(Vec2(a[0], a[1])), now = toComp(p), d0 = from - pivot, d1 = now - pivot
            var v = start
            if corner.x != 0, corner.y != 0 {
                let f = max((d0.x * d1.x + d0.y * d1.y) / max(d0.x * d0.x + d0.y * d0.y, 1), 0.01)
                for i in 0..<2 { v[i] = start[i] * f }
                if l.is3D, v.count > 2 { v[2] = start[2] * f }
            } else {
                // Edge handles stretch one side only, measured along that side's own direction.
                let axis = m.project(Vec2(a[0], a[1]) + (corner.x != 0 ? Vec2(size.x, 0) : Vec2(0, size.y))) - pivot, n = axis / max((axis.x * axis.x + axis.y * axis.y).squareRoot(), 1e-6)
                let b0 = d0.x * n.x + d0.y * n.y, b1 = d1.x * n.x + d1.y * n.y, f = abs(b0) < 1 ? 1 : max(b1 / b0, 0.01)
                v[corner.x != 0 ? 0 : 1] *= f
            }
            editor.editLayer(l.id, "Scale", gesture: gesture) { l in EditorModel.put(v, PropRef("transform.scale", "Scale", .angle, \.transform.scale), &l, t) }
        case .anchor: break
        case .vertex(let i):
            guard let l = active, var path = editor.editedPath, path.vertices.indices.contains(i) else { return }
            path.vertices[i].point = layerPoint(CGPoint(x: p.x, y: p.y), l)
            editor.setPath(path, gesture: gesture)
        case .handle(let i, let outgoing):
            guard let l = active, var path = editor.editedPath, path.vertices.indices.contains(i) else { return }
            let v = layerPoint(p, l) - path.vertices[i].point, other = outgoing ? path.vertices[i].inTangent : path.vertices[i].outTangent
            if outgoing { path.vertices[i].outTangent = v } else { path.vertices[i].inTangent = v }
            // Smooth points keep both handles on one line.
            let length = (other.x * other.x + other.y * other.y).squareRoot(), size = (v.x * v.x + v.y * v.y).squareRoot()
            if !editor.breaksHandles, length > 1e-6, size > 1e-6 { let o = v * (-length / size); if outgoing { path.vertices[i].inTangent = o } else { path.vertices[i].outTangent = o } }
            editor.setPath(path, gesture: gesture)
        case .newVertex(let i):
            guard let l = active, var path = editor.editedPath, path.vertices.indices.contains(i) else { return }
            let v = layerPoint(p, l) - path.vertices[i].point
            path.vertices[i].outTangent = v; path.vertices[i].inTangent = -v
            editor.setPath(path, gesture: gesture)
        case .effectPoint(let e, let id):
            guard let l = active, let effect = l.effects.first(where: { $0.id == e }), let spec = EffectCatalog.spec(effect.typeID)?.params.first(where: { $0.id == id }) else { return }
            let v = layerPoint(p, l) / editor.project.size(of: l, in: editor.comp)
            editor.editLayer(l.id, spec.name, gesture: gesture) { l in EditorModel.put([v.x, v.y], .effect(e, spec), &l, t) }
        case .trackPoint(let offset): if let l = active { editor.trackDraft.point = layerPoint(p, l) + offset }
        case .trackSize: if let l = active { let v = layerPoint(p, l) - editor.trackDraft.point; editor.trackDraft.pattern = min(max(max(v.x, v.y), 6), 400); editor.trackDraft.search = max(editor.trackDraft.search, editor.trackDraft.pattern + 8) }
        case .trackSearch: if let l = active { let v = layerPoint(p, l) - editor.trackDraft.point; editor.trackDraft.search = min(max(max(v.x, v.y), editor.trackDraft.pattern + 8), 900) }
        case .trackCorner(let i): if let l = active { editor.trackDraft.corners[i] = layerPoint(p, l) }
        case .orbit: if let l = active { moveCamera(l, step, orbit: touches < 2) }
        }
    }

    /// Lines the selection up with the middle and the edges of the frame.
    private func snapped(_ d: Vec2, _ starts: [UUID: Vec2]) -> Vec2 {
        guard UserDefaults.standard.object(forKey: Pref.snaps) as? Bool ?? true, starts.count == 1, let base, let l = base.composition(editor.compID)?.layer(starts.first!.key) else { return d }
        let e = Evaluator(project: base, comp: base.composition(editor.compID)!), r = LayerBounds.rect(of: l, in: e, at: editor.time, mediaFolder: editor.mediaFolder), m = e.screenMatrix(l, at: editor.time, camera: l.is3D ? e.camera(at: editor.time) : nil)
        let q = [Vec2(r.minX, r.minY), Vec2(r.maxX, r.minY), Vec2(r.maxX, r.maxY), Vec2(r.minX, r.maxY)].map { m.project($0) }, size = editor.comp.size, reach = 7 / k
        var out = d, lines: [CGFloat?] = [nil, nil]
        for axis in 0..<2 {
            let values = q.map { $0[axis] }, lo = values.min()!, hi = values.max()!
            var best: (gap: Double, line: Double)?
            for own in [lo, (lo + hi) / 2, hi] { for target in [0, size[axis] / 2, size[axis]] { let gap = target - own - d[axis]; if abs(gap) < min(reach, abs(best?.gap ?? .infinity)) { best = (gap, target) } } }
            if let best { out[axis] += best.gap; let v = toView(Vec2(best.line, best.line)); lines[axis] = axis == 0 ? v.x : v.y }
        }
        if (lines[0] == nil) != (guides[0] == nil) && lines[0] != nil || (lines[1] == nil) != (guides[1] == nil) && lines[1] != nil { Haptic.snap() }
        guides = lines
        return out
    }

    private func moveCamera(_ l: Layer, _ step: CGPoint, orbit: Bool) {
        let e = editor.evaluator, t = editor.time, c = l.cameraContent, now = e.position(l, at: t), from = SIMD3(now[0], now[1], now[2])
        let aim = c.usesPointOfInterest ? e.value(c.pointOfInterest, l, at: t) : [from.x, from.y, from.z + e.scalar(c.zoom, l, at: t)], target = SIMD3(aim[0], aim[1], aim[2])
        var arm = from - target
        let length = max(simd_length(arm), 1)
        if orbit {
            var yaw = atan2(arm.x, -arm.z), pitch = asin(min(max(arm.y / length, -1), 1))
            yaw -= Double(step.x) * 0.007; pitch = min(max(pitch - Double(step.y) * 0.007, -1.5), 1.5)
            arm = SIMD3(sin(yaw) * cos(pitch), sin(pitch), -cos(yaw) * cos(pitch)) * length
            let p = target + arm
            editor.editLayer(l.id, "Orbit Camera", gesture: gesture) { $0.transform.setPosition([p.x, p.y, p.z], at: $0.localTime(t)) }
        } else {
            let forward = -arm / length, right = simd_normalize(simd_cross(SIMD3(0, 1, 0), forward)), down = simd_cross(forward, right), s = length / max(e.scalar(c.zoom, l, at: t), 1) / k
            let d = -(right * Double(step.x) + down * Double(step.y)) * s, p = from + d, q = target + d
            editor.editLayer(l.id, "Move Camera", gesture: gesture) { l in
                l.transform.setPosition([p.x, p.y, p.z], at: l.localTime(t))
                if l.cameraContent.usesPointOfInterest { l.cameraContent.pointOfInterest.set([q.x, q.y, q.z], at: l.localTime(t)) }
            }
        }
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began: lastScale = 1; if gesture.isEmpty { gesture = editor.newGesture() }
        case .changed:
            let f = g.scale / lastScale
            lastScale = g.scale
            if case .camera? = active?.content, let l = active, editor.tool == .select {
                let t = editor.time, e = editor.evaluator, c = l.cameraContent, now = e.position(l, at: t), from = SIMD3(now[0], now[1], now[2]), aim = e.value(c.pointOfInterest, l, at: t), target = SIMD3(aim[0], aim[1], aim[2])
                let p = c.usesPointOfInterest ? target + (from - target) / Double(f) : from + SIMD3(0, 0, Double(f - 1) * 1000)
                editor.editLayer(l.id, "Dolly Camera", gesture: gesture) { $0.transform.setPosition([p.x, p.y, p.z], at: $0.localTime(t)) }
                return
            }
            if usesCanvasGestures {
                let p = g.location(in: self), old = zoom
                zoom = min(max(zoom * f, 0.5), 12)
                let r = zoom / old
                // The spot between the fingers stays where it is.
                shift.x = (shift.x + bounds.midX - p.x) * r + p.x - bounds.midX; shift.y = (shift.y + bounds.midY - p.y) * r + p.y - bounds.midY
                setNeedsLayout()
                return
            }
            let t = editor.time, e = editor.evaluator, ids = editor.selection
            var values: [UUID: [Double]] = [:]
            for l in editor.selected where !l.isLocked && l.content.hasPlace { values[l.id] = e.value(l.transform.scale, l, at: t).enumerated().map { $0.offset < 2 || l.is3D ? $0.element * Double(f) : $0.element } }
            editor.editComp("Scale", gesture: gesture) { c in for i in c.layers.indices where ids.contains(c.layers[i].id) { if let v = values[c.layers[i].id] { let at = c.layers[i].localTime(t); c.layers[i].transform.scale.set(v, at: at) } } }
        default: editor.endGesture()
        }
    }

    @objc private func turned(_ g: UIRotationGestureRecognizer) {
        switch g.state {
        case .began: lastRotation = 0
        case .changed:
            let d = Double(g.rotation - lastRotation) * 180 / .pi
            lastRotation = g.rotation
            guard !usesCanvasGestures, active.map({ !$0.content.isCameraOrLight }) ?? false else { return }
            let t = editor.time, e = editor.evaluator, ids = editor.selection
            var values: [UUID: Double] = [:]
            for l in editor.selected where !l.isLocked && l.content.hasPlace { values[l.id] = e.scalar(l.transform.rotation, l, at: t) + d }
            editor.editComp("Rotate", gesture: gesture) { c in for i in c.layers.indices where ids.contains(c.layers[i].id) { if let v = values[c.layers[i].id] { let at = c.layers[i].localTime(t); c.layers[i].transform.rotation.set([v], at: at) } } }
        default: editor.endGesture()
        }
    }
}

extension SIMD3 where Scalar == Double { var xy: Vec2 { Vec2(x, y) } }

extension UIBezierPath {
    convenience init(points: [CGPoint]) {
        self.init()
        if let f = points.first { move(to: f); points.dropFirst().forEach { addLine(to: $0) }; close() }
    }
}

extension LayerContent {
    var isNull: Bool { if case .null = self { return true }; return false }
    /// Sound has nothing to see or move.
    var hasPlace: Bool { if case .audio = self { return false }; return true }
    /// Has pixels of its own, or stands in for those below it, so masks, blending and effects make sense.
    var hasPicture: Bool { hasPlace && !isCameraOrLight && !isNull }
    var opensOnDoubleTap: Bool { switch self { case .text, .text3D, .composition: return true; default: return false } }
}
