import SwiftUI
import UIKit
import FluxoraCore
import FluxoraRender

/// Everything that makes the graph redraw.
struct GraphStamp: Equatable {
    var revision: Int
    var comp: UUID
    var layer: UUID?
    var prop: String?
    var keys: Set<KeyRef>
    var time: Double
    var isPlaying: Bool
    var showsSpeed: Bool
    var hidden: Set<Int>
    var linked: Bool
    /// Counts presses of the fit button.
    var fit: Int
}

struct GraphCanvas: UIViewRepresentable {
    let editor: EditorModel
    let stamp: GraphStamp
    func makeUIView(context: Context) -> GraphView { GraphView(editor) }
    func updateUIView(_ v: GraphView, context: Context) { v.update(stamp) }
    static func dismantleUIView(_ v: GraphView, coordinator: ()) { v.detach() }
}

/// Curves of one property. Keyframes and handles are dragged by any distance from where the finger lands, so the point
/// being moved is never hidden under it.
final class GraphView: UIView, UIGestureRecognizerDelegate, UIEditMenuInteractionDelegate {
    private enum Hit { case nothing, ruler, key(UUID, Int), handle(UUID, KeySide, Int) }
    private enum Drag { case none, ruler, view, key(UUID, Int), handle(UUID, KeySide, Int), marquee }
    private enum Lock { case open, free, time, value }

    private let editor: EditorModel
    private var stamp: GraphStamp?
    private let playhead = CALayer()
    private let pan = UIPanGestureRecognizer(), two = UIPanGestureRecognizer(), pinch = UIPinchGestureRecognizer(), tap = UITapGestureRecognizer(), press = UILongPressGestureRecognizer()
    private lazy var menu = UIEditMenuInteraction(delegate: self)

    // The part of the graph on screen. Times are the layer's own.
    private var t0 = 0.0, t1 = 1.0, v0 = 0.0, v1 = 1.0
    private var isCustom = false, hasFitted = false
    private let ruler: CGFloat = 22

    private var drag = Drag.none, lock = Lock.open
    private var gesture = "", start: Property?, startView = (0.0, 1.0, 0.0, 1.0)
    private var origin = CGPoint.zero, box: CGRect?, boxKeys: Set<KeyRef> = []
    private var readout: String?, snapped = false
    private var touches: (a: CGPoint, b: CGPoint)?
    private var lastTap: (at: TimeInterval, point: CGPoint) = (0, .zero)

    init(_ editor: EditorModel) {
        self.editor = editor
        super.init(frame: .zero)
        backgroundColor = Theme.track
        isOpaque = true; contentMode = .redraw; clipsToBounds = true; isMultipleTouchEnabled = true
        playhead.backgroundColor = Theme.accent.cgColor
        layer.addSublayer(playhead)
        for g in [pan, two, pinch, tap, press] as [UIGestureRecognizer] { g.delegate = self; addGestureRecognizer(g) }
        pan.maximumNumberOfTouches = 1; two.minimumNumberOfTouches = 2; two.maximumNumberOfTouches = 2
        press.minimumPressDuration = 0.38
        pan.addTarget(self, action: #selector(panned)); two.addTarget(self, action: #selector(twoFingers)); pinch.addTarget(self, action: #selector(twoFingers))
        tap.addTarget(self, action: #selector(tapped)); press.addTarget(self, action: #selector(pressed))
        addInteraction(menu)
        editor.timeListeners[ObjectIdentifier(self)] = { [weak self] _ in self?.placePlayhead() }
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (v: GraphView, _: UITraitCollection) in
            v.traitCollection.performAsCurrent { v.playhead.backgroundColor = Theme.accent.cgColor }
            v.setNeedsDisplay()
        }
        accessibilityIdentifier = "graph"
    }
    required init?(coder: NSCoder) { fatalError() }

    func detach() { editor.timeListeners[ObjectIdentifier(self)] = nil }

    func update(_ s: GraphStamp) {
        let old = stamp
        stamp = s
        if old?.prop != s.prop || old?.layer != s.layer || old?.comp != s.comp || old?.fit != s.fit { isCustom = false; fit() }
        else if old?.showsSpeed != s.showsSpeed || old?.hidden != s.hidden || old?.linked != s.linked { fitValues() }
        else if old?.revision != s.revision, !isCustom, case .none = drag { fit() }
        setNeedsDisplay()
        placePlayhead()
    }

    // MARK: The property on show

    private var owner: Layer? { editor.primary }
    private var ref: PropRef? { editor.graphRef }
    private var property: Property? { owner.flatMap { l in ref?.get(l) } }
    private var showsSpeed: Bool { guard let p = property else { return false }; return p.sharesSpeed || stamp?.showsSpeed ?? false }
    /// Both sides of a linked scale are one curve.
    private var isLinked: Bool { (stamp?.linked ?? false) && ref?.id == "transform.scale" }
    private var axes: [Int] {
        guard let p = property, let r = ref else { return [] }
        if p.sharesSpeed || isLinked || r.style == .path { return [0] }
        let all = Array(0..<min(r.style.axes.count, p.dimensions)), seen = all.filter { !(stamp?.hidden.contains($0) ?? false) }
        return seen.isEmpty ? all : seen
    }
    private var chosen: Set<UUID> { guard let l = owner, let r = ref else { return [] }; return editor.selectedKeys(r.id, l.id) }
    /// Keyframes whose handles can be grabbed: the selected ones, or the two around the playhead.
    private var open: Set<UUID> {
        let c = chosen
        if !c.isEmpty { return c }
        guard let l = owner, let r = ref else { return [] }
        return editor.graphKeys(r, l)
    }
    private func color(_ d: Int) -> UIColor { ref?.style.axes.count == 1 || isLinked || property?.sharesSpeed == true ? Theme.key : Theme.axes[d % 4] }
    /// Positions inside the frame are stored as fractions and read as percent.
    private var factor: Double { ref?.style == .point ? 100 : 1 }
    private var unit: String { ref?.style == .point ? "%" : ref?.style.unit ?? "" }

    // MARK: Coordinates

    private var area: CGRect { CGRect(x: 0, y: ruler, width: bounds.width, height: max(bounds.height - ruler, 1)) }
    private func x(_ t: Double) -> CGFloat { area.minX + CGFloat((t - t0) / max(t1 - t0, 1e-9)) * area.width }
    private func y(_ v: Double) -> CGFloat { area.maxY - CGFloat((v - v0) / max(v1 - v0, 1e-12)) * area.height }
    private func time(_ x: CGFloat) -> Double { t0 + Double((x - area.minX) / area.width) * (t1 - t0) }
    private func value(_ y: CGFloat) -> Double { v0 + Double((area.maxY - y) / area.height) * (v1 - v0) }

    private func fit() {
        guard bounds.width > 10, let p = property, let l = owner else { hasFitted = false; return }
        hasFitted = true
        let frame = editor.comp.frameDuration
        var a = l.localTime(l.inPoint), b = l.localTime(l.outPoint)
        if let f = p.keyframes.first, let e = p.keyframes.last, p.keyframes.count > 1 { a = f.time; b = e.time } else if let k = p.keyframes.first { a = k.time - 1; b = k.time + 1 }
        let pad = max((b - a) * 0.07, frame * 2)
        t0 = a - pad; t1 = b + pad
        fitValues()
    }

    private func fitValues() {
        guard let p = property else { return }
        var lo = Double.infinity, hi = -Double.infinity
        func add(_ v: Double) { if v.isFinite { lo = min(lo, v); hi = max(hi, v) } }
        for d in axes {
            if showsSpeed {
                add(0)
                for i in p.keyframes.indices { if let s = p.graphSegment(i, dimension: d) { for n in 0...40 { add(s.speed(at: s.t0 + s.duration * Double(n) / 40)) } } }
            } else {
                let r = p.valueRange(dimension: d, from: t0, to: t1)
                add(r.lowerBound); add(r.upperBound)
            }
        }
        if lo > hi { lo = 0; hi = 1 }
        // Handles can reach further than the curve. They are shown too, unless that would squash it.
        let reach = max(hi - lo, 1e-9) * 0.8, limits = (lo - reach, hi + reach)
        if !showsSpeed { for id in open { for d in axes { for side in [KeySide.incoming, .outgoing] { if let h = p.handle(id, side: side, dimension: d) { add(min(max(h.value, limits.0), limits.1)) } } } } }
        if hi - lo < 1e-6 { let m = max(abs(hi) * 0.25, ref?.style.step ?? 1) * 2; lo -= m; hi += m }
        let pad = (hi - lo) * 0.13
        v0 = lo - pad; v1 = hi + pad
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if !hasFitted || !isCustom { fit() }
        setNeedsDisplay()
        placePlayhead()
    }

    private func placePlayhead() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let px = owner.map { x($0.localTime(editor.clock.now)) } ?? -10
        playhead.frame = CGRect(x: px - 0.75, y: 0, width: 1.5, height: bounds.height)
        playhead.isHidden = property == nil
        CATransaction.commit()
    }

    // MARK: Painting

    private static func step(_ span: Double, _ count: Double) -> Double {
        let raw = max(span / count, 1e-9), p = pow(10, log10(raw).rounded(.down)), k = raw / p
        return p * (k > 5 ? 10 : k > 2 ? 5 : k > 1 ? 2 : 1)
    }
    private func label(_ s: String, _ p: CGPoint, _ color: UIColor, size: CGFloat = 9.5, weight: UIFont.Weight = .regular, right: Bool = false) {
        let a: [NSAttributedString.Key: Any] = [.font: UIFont.monospacedDigitSystemFont(ofSize: size, weight: weight), .foregroundColor: color]
        let w = right ? (s as NSString).size(withAttributes: a).width : 0
        (s as NSString).draw(at: CGPoint(x: p.x - w, y: p.y), withAttributes: a)
    }

    override func draw(_ rect: CGRect) {
        guard let c = UIGraphicsGetCurrentContext() else { return }
        c.setFillColor(Theme.track.cgColor); c.fill(bounds)
        guard let p = property, let l = owner, hasFitted else { return }
        c.saveGState(); c.clip(to: area)
        let a = x(l.localTime(l.inPoint)), b = x(l.localTime(l.outPoint))
        c.setFillColor(Theme.back.withAlphaComponent(0.6).cgColor)
        if a > 0 { c.fill(CGRect(x: 0, y: area.minY, width: a, height: area.height)) }
        if b < bounds.width { c.fill(CGRect(x: b, y: area.minY, width: bounds.width - b, height: area.height)) }
        paintGrid(c)
        let fades = axes.count > 1 ? axes.reversed() : axes
        for d in fades { paintCurve(c, p, d, l) }
        if p.hasActiveExpression { paintExpression(c, p, l) }
        for d in fades { paintKeys(c, p, d) }
        if let box { c.setFillColor(Theme.accent.withAlphaComponent(0.14).cgColor); c.fill(box); c.setStrokeColor(Theme.accent.cgColor); c.setLineWidth(1); c.stroke(box) }
        c.restoreGState()
        paintRuler(c, l)
        paintReadout(c, p, l)
    }

    private func paintGrid(_ c: CGContext) {
        let s = Self.step((v1 - v0) * factor, Double(max(area.height / 34, 2))) / factor
        var v = (v0 / s).rounded(.up) * s
        while v < v1 {
            let py = y(v), isZero = abs(v) < s * 0.01
            c.setFillColor((isZero ? Theme.faint : Theme.line.withAlphaComponent(0.6)).cgColor)
            c.fill(CGRect(x: 0, y: py - 0.35, width: bounds.width, height: isZero ? 1.1 : 0.7))
            if py > area.minY + 10 { label(Scrub.text((isZero ? 0 : v) * factor, step: s * factor < 0.1 ? 0.01 : 1), CGPoint(x: 5, y: py - 12), Theme.faint) }
            v += s
        }
    }

    private func paintRuler(_ c: CGContext, _ l: Layer) {
        let comp = editor.comp, fps = comp.fps
        c.setFillColor(Theme.panel.cgColor); c.fill(CGRect(x: 0, y: 0, width: bounds.width, height: ruler))
        let perSecond = area.width / CGFloat(max(t1 - t0, 1e-9)), steps: [Double] = [1 / fps, 2 / fps, 5 / fps, 10 / fps, 0.5, 1, 2, 5, 10, 30, 60, 120, 300]
        let major = steps.first { CGFloat($0) * perSecond >= 58 } ?? 600
        var t = ((t0 + l.startTime) / major).rounded(.up) * major
        while t <= t1 + l.startTime {
            let px = x(t - l.startTime)
            c.setFillColor(Theme.line.withAlphaComponent(0.6).cgColor); c.fill(CGRect(x: px, y: ruler, width: 0.7, height: area.height))
            c.setFillColor(Theme.dim.cgColor); c.fill(CGRect(x: px, y: ruler - 6, width: 1, height: 6))
            let total = Int((t * fps).rounded()), rate = max(1, Int(fps.rounded())), s = total / rate, f = total % rate
            label(total < 0 ? "–" : major < 1 && f != 0 ? "\(s):\(String(format: "%02d", f))f" : String(format: "%d:%02d", s / 60, s % 60), CGPoint(x: px + 3, y: 3), Theme.dim)
            t += major
        }
        for m in comp.markers { let px = x(m.time - l.startTime); if px > 0, px < bounds.width { c.setFillColor((m.kind == .beat ? Theme.key : Theme.good).cgColor); c.fill(CGRect(x: px - 1, y: ruler - 7, width: 2, height: 7)) } }
        c.setFillColor(Theme.line.cgColor); c.fill(CGRect(x: 0, y: ruler - 0.5, width: bounds.width, height: 0.5))
    }

    /// Value or speed between keyframes, drawn span by span so the line meets every keyframe exactly.
    private func paintCurve(_ c: CGContext, _ p: Property, _ d: Int, _ l: Layer) {
        let ks = p.keyframes, tint = color(d)
        func stroke(_ points: [CGPoint], _ alpha: CGFloat, _ width: CGFloat = 1.8) {
            guard let f = points.first else { return }
            c.beginPath(); c.move(to: f); points.dropFirst().forEach { c.addLine(to: $0) }
            c.setLineJoin(.round); c.setStrokeColor(tint.withAlphaComponent(alpha).cgColor); c.setLineWidth(width); c.strokePath()
        }
        func outside(_ a: Double, _ b: Double) {
            guard b > a else { return }
            let n = max(2, Int((x(b) - x(a)) / 2))
            stroke((0...n).map { i in
                let t = a + (b - a) * Double(i) / Double(n)
                guard showsSpeed else { return CGPoint(x: x(t), y: y(p.value(at: t)[d])) }
                let h = 1e-3, e = p.value(at: t + h), s = p.value(at: t - h)
                let v = p.sharesSpeed ? zip(e, s).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) }.squareRoot() / (2 * h) : (e[d] - s[d]) / (2 * h)
                return CGPoint(x: x(t), y: y(v))
            }, 0.4, 1.3)
        }
        guard let first = ks.first, let last = ks.last else { outside(t0, t1); return }
        outside(t0, min(first.time, t1)); outside(max(last.time, t0), t1)
        for i in 0..<(ks.count - 1) {
            let a = ks[i], b = ks[i + 1]
            guard b.time > t0, a.time < t1, a.value.indices.contains(d), b.value.indices.contains(d) else { continue }
            guard let s = p.graphSegment(i, dimension: d) else {
                // Holds are level, then jump.
                if showsSpeed { stroke([CGPoint(x: x(a.time), y: y(0)), CGPoint(x: x(b.time), y: y(0))], 1) }
                else { stroke([CGPoint(x: x(a.time), y: y(a.value[d])), CGPoint(x: x(b.time), y: y(a.value[d])), CGPoint(x: x(b.time), y: y(b.value[d]))], 1) }
                continue
            }
            let from = max(a.time, t0), to = min(b.time, t1), n = max(2, Int((x(to) - x(from)) / 1.5))
            stroke((0...n).map { k in let t = from + (to - from) * Double(k) / Double(n); return CGPoint(x: x(t), y: y(showsSpeed ? s.speed(at: t) : s.value(at: t))) }, 1)
        }
    }

    private func paintExpression(_ c: CGContext, _ p: Property, _ l: Layer) {
        let e = editor.evaluator, from = max(t0, l.localTime(0)), to = min(t1, l.localTime(editor.comp.duration)), n = min(160, max(2, Int((x(to) - x(from)) / 2)))
        guard to > from, !showsSpeed else { return }
        let values = (0...n).map { i -> (Double, [Double]) in let t = from + (to - from) * Double(i) / Double(n); return (t, e.value(p, l, at: t + l.startTime)) }
        c.saveGState(); c.setLineDash(phase: 0, lengths: [4, 3])
        for d in axes {
            c.beginPath()
            for (i, v) in values.enumerated() where v.1.indices.contains(d) { let q = CGPoint(x: x(v.0), y: y(v.1[d])); if i == 0 { c.move(to: q) } else { c.addLine(to: q) } }
            c.setStrokeColor(Theme.good.cgColor); c.setLineWidth(1.4); c.strokePath()
        }
        c.restoreGState()
    }

    private func mark(_ c: CGContext, _ p: CGPoint, _ r: CGFloat, _ fill: UIColor, holds: Bool) {
        c.beginPath()
        if holds { c.addRect(CGRect(x: p.x - r * 0.78, y: p.y - r * 0.78, width: r * 1.56, height: r * 1.56)) }
        else { c.move(to: CGPoint(x: p.x, y: p.y - r)); c.addLine(to: CGPoint(x: p.x + r, y: p.y)); c.addLine(to: CGPoint(x: p.x, y: p.y + r)); c.addLine(to: CGPoint(x: p.x - r, y: p.y)); c.closePath() }
        c.setFillColor(fill.cgColor); c.setStrokeColor(Theme.track.cgColor); c.setLineWidth(1.5); c.drawPath(using: .fillStroke)
    }

    /// Where a keyframe sits. In the speed graph its two sides can be at different heights.
    private func spots(_ p: Property, _ i: Int, _ d: Int) -> [CGPoint] {
        let k = p.keyframes[i], px = x(k.time)
        guard showsSpeed else { return k.value.indices.contains(d) ? [CGPoint(x: px, y: y(k.value[d]))] : [] }
        let a = p.graphSegment(i - 1, dimension: d)?.incomingEase.speed, b = p.graphSegment(i, dimension: d)?.outgoingEase.speed
        let list = [a, b].compactMap { $0 }
        if list.isEmpty { return [CGPoint(x: px, y: y(0))] }
        if list.count == 2, abs(y(list[0]) - y(list[1])) < 1 { return [CGPoint(x: px, y: y(list[1]))] }
        return list.map { CGPoint(x: px, y: y($0)) }
    }

    private func handleSpot(_ p: Property, _ i: Int, _ side: KeySide, _ d: Int) -> (key: CGPoint, end: CGPoint)? {
        guard !(ref?.style.isStepped ?? true) else { return nil }
        let k = p.keyframes[i]
        guard showsSpeed else {
            guard let h = p.handle(k.id, side: side, dimension: d), k.value.indices.contains(d) else { return nil }
            return (CGPoint(x: x(k.time), y: y(k.value[d])), CGPoint(x: x(h.time), y: y(h.value)))
        }
        let s = side == .outgoing ? p.graphSegment(i, dimension: d) : p.graphSegment(i - 1, dimension: d)
        guard let s else { return nil }
        let e = side == .outgoing ? s.outgoingEase : s.incomingEase, py = y(e.speed), reach = e.influence * s.duration
        return (CGPoint(x: x(k.time), y: py), CGPoint(x: x(k.time + (side == .outgoing ? reach : -reach)), y: py))
    }

    private func paintKeys(_ c: CGContext, _ p: Property, _ d: Int) {
        let open = open, chosen = chosen, tint = color(d)
        for (i, k) in p.keyframes.enumerated() where k.time >= t0 - 0.5 && k.time <= t1 + 0.5 {
            if open.contains(k.id) {
                for side in [KeySide.incoming, .outgoing] {
                    guard let h = handleSpot(p, i, side, d) else { continue }
                    c.setStrokeColor(tint.withAlphaComponent(0.85).cgColor); c.setLineWidth(1.2)
                    c.beginPath(); c.move(to: h.key); c.addLine(to: h.end); c.strokePath()
                    let r = CGRect(x: h.end.x - 5, y: h.end.y - 5, width: 10, height: 10)
                    c.setFillColor(Theme.raised.cgColor); c.fillEllipse(in: r); c.setStrokeColor(tint.cgColor); c.setLineWidth(1.8); c.strokeEllipse(in: r)
                }
            }
            for s in spots(p, i, d) { mark(c, s, chosen.contains(k.id) ? 8 : 6.5, chosen.contains(k.id) ? Theme.accent : tint, holds: k.outgoing == .hold) }
        }
    }

    private func paintReadout(_ c: CGContext, _ p: Property, _ l: Layer) {
        if let readout {
            let f = UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold), a: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: Theme.text], w = (readout as NSString).size(withAttributes: a).width
            let r = CGRect(x: bounds.midX - w / 2 - 8, y: ruler + 5, width: w + 16, height: 22)
            c.setFillColor(Theme.raised.cgColor); c.fill(r); c.setStrokeColor(Theme.line.cgColor); c.setLineWidth(1); c.stroke(r)
            (readout as NSString).draw(at: CGPoint(x: r.minX + 8, y: r.midY - f.lineHeight / 2), withAttributes: a)
            return
        }
        guard !editor.isPlaying, let ref else { return }
        let t = l.localTime(editor.time), now = editor.evaluator.value(p, l, at: editor.time)
        var line = ruler + 4
        for d in axes where now.indices.contains(d) {
            let name = ref.style.axes.count > 1 && !p.sharesSpeed && !isLinked ? ref.style.axes[d] + " " : ""
            let s: String
            if showsSpeed {
                let i = min(max(p.keyframeIndex(atOrBefore: t) ?? 0, 0), max(p.keyframes.count - 2, 0))
                let inside = p.keyframes.first.map { t >= $0.time } ?? false && p.keyframes.last.map { t <= $0.time } ?? false
                s = name + Scrub.text((inside ? p.graphSegment(i, dimension: d)?.speed(at: t) ?? 0 : 0) * factor, step: 1) + " " + unit + "/s"
            } else { s = name + Scrub.text(now[d] * factor) + (unit.isEmpty ? "" : " " + unit) }
            label(s, CGPoint(x: bounds.width - 6, y: line), color(d), size: 10.5, weight: .semibold, right: true)
            line += 13
        }
        // A velocity curve decides which moment of the clip is showing.
        if ref.id == "retime.speed" { label("clip " + Scrub.text(editor.evaluator.retimeMap(l).sourceTime(t)) + " s", CGPoint(x: bounds.width - 6, y: line), Theme.dim, size: 10.5, right: true) }
    }

    // MARK: Finding what was touched

    /// Very short handles are also caught a little further out, where a finger can tell them from the keyframe.
    private func grab(_ key: CGPoint, _ end: CGPoint, _ side: KeySide) -> CGPoint {
        let d = CGPoint(x: end.x - key.x, y: end.y - key.y), n = hypot(d.x, d.y)
        if n >= 24 { return end }
        if n < 1 { return CGPoint(x: key.x + (side == .outgoing ? 24 : -24), y: key.y) }
        return CGPoint(x: key.x + d.x / n * 24, y: key.y + d.y / n * 24)
    }

    private func find(_ q: CGPoint) -> Hit {
        if q.y < ruler { return .ruler }
        guard let p = property else { return .nothing }
        var best: (gap: CGFloat, hit: Hit) = (28, .nothing)
        let open = open
        for d in axes {
            for (i, k) in p.keyframes.enumerated() {
                for s in spots(p, i, d) { let g = hypot(s.x - q.x, s.y - q.y); if g < best.gap { best = (g, .key(k.id, d)) } }
                guard open.contains(k.id) else { continue }
                for side in [KeySide.incoming, .outgoing] {
                    guard let h = handleSpot(p, i, side, d) else { continue }
                    let at = grab(h.key, h.end, side), g = hypot(at.x - q.x, at.y - q.y) - 3
                    if g < best.gap { best = (g, .handle(k.id, side, d)) }
                }
            }
        }
        return best.hit
    }

    // MARK: One finger

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith o: UIGestureRecognizer) -> Bool { (g === two && o === pinch) || (g === pinch && o === two) }

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        let q = g.location(in: self), moved = g.translation(in: self)
        switch g.state {
        case .began:
            origin = CGPoint(x: q.x - moved.x, y: q.y - moved.y)
            startView = (t0, t1, v0, v1); start = property; gesture = editor.newGesture("graph"); lock = .open; snapped = false
            switch find(origin) {
            case .ruler: drag = .ruler
            case .nothing: drag = .view
            case .key(let id, let d):
                pick(id, keeping: chosen.contains(id) || editor.isMultiSelecting)
                drag = .key(id, d); Haptic.tap()
            case .handle(let id, let side, let d): drag = .handle(id, side, d); Haptic.tap()
            }
            if editor.isPlaying { editor.pause() }
        case .changed:
            switch drag {
            case .ruler: if let l = owner { editor.seek(time(q.x) + l.startTime) }
            case .view: shift(by: moved)
            case .key(let id, let d): moveKey(id, d, moved)
            case .handle(let id, let side, let d): moveHandle(id, side, d, moved)
            default: break
            }
        default:
            drag = .none; readout = nil; start = nil
            editor.endGesture()
            if !isCustom { UIView.performWithoutAnimation { fit() }; placePlayhead() }
            setNeedsDisplay()
        }
    }

    private func shift(by d: CGPoint) {
        let (a, b, c, e) = startView
        let dt = Double(d.x / area.width) * (b - a), dv = Double(d.y / area.height) * (e - c)
        t0 = a - dt; t1 = b - dt; v0 = c + dv; v1 = e + dv
        isCustom = true
        setNeedsDisplay(); placePlayhead()
    }

    private func pick(_ id: UUID, keeping: Bool) {
        guard let l = owner, let r = ref else { return }
        let k = KeyRef(layer: l.id, prop: r.id, key: id)
        if keeping { editor.keys.insert(k) } else { editor.keys = [k] }
    }

    /// Repeats a drag from the property as it was, so values never drift.
    private func replay(_ name: String, _ change: (inout Property) -> Void) {
        guard let start, let ref else { return }
        editor.editProperty(ref, name, gesture: gesture) { p in p = start; change(&p) }
        setNeedsDisplay()
    }

    private func stick(_ v: Double, to targets: [Double], within points: CGFloat = 7) -> Double {
        let reach = Double(points / area.height) * (v1 - v0)
        let hit = targets.filter { abs($0 - v) < reach }.min { abs($0 - v) < abs($1 - v) }
        if let hit { if !snapped { snapped = true; Haptic.snap() }; return hit }
        snapped = false
        return v
    }

    private func moveKey(_ id: UUID, _ d: Int, _ moved: CGPoint) {
        guard let start, let l = owner, let ref, let k = start.keyframes.first(where: { $0.id == id }) else { return }
        if lock == .open {
            guard hypot(moved.x, moved.y) > 5 else { return }
            // Clearly sideways or upright drags stay on that axis.
            lock = ref.style == .path || ref.style.isStepped ? .time : abs(moved.x) > abs(moved.y) * 2.4 ? .time : abs(moved.y) > abs(moved.x) * 2.4 ? .value : .free
        }
        let ids = chosen.union([id]), comp = editor.comp
        var dt = lock == .value ? 0 : Double(moved.x / area.width) * (t1 - t0), dv = lock == .time ? 0 : -Double(moved.y / area.height) * (v1 - v0)
        if dt != 0 { dt = comp.snapped(k.time + l.startTime + dt) - l.startTime - k.time }
        if showsSpeed {
            guard let i = start.keyframes.firstIndex(where: { $0.id == id }) else { return }
            let into = start.graphSegment(i - 1, dimension: d)?.incomingEase, out = start.graphSegment(i, dimension: d)?.outgoingEase, old = (out ?? into)?.speed ?? 0
            let speed = lock == .time ? old : stick(old + dv, to: [0, old] + (into.map { [$0.speed] } ?? []))
            replay("Move Keyframes") { p in
                p.moveKeyframes(ids, by: dt)
                guard lock != .time else { return }
                for e in linked(d, k) {
                    if let into { p.setEase(id, side: .incoming, dimension: e.axis, Ease(speed: speed * e.ratio, influence: into.influence)) }
                    if let out { p.setEase(id, side: .outgoing, dimension: e.axis, Ease(speed: speed * e.ratio, influence: out.influence)) }
                }
            }
            readout = "\(timeText(k.time + dt, l))   \(Scrub.text(speed * factor, step: 1)) \(unit)/s"
            return
        }
        guard k.value.indices.contains(d) else { return }
        let others = start.keyframes.filter { !ids.contains($0.id) }.compactMap { $0.value.indices.contains(d) ? $0.value[d] : nil }
        var new = k.value[d]
        if lock != .time {
            new = stick(new + dv, to: others + [0, k.value[d]] + (ref.defaults.flatMap { $0.indices.contains(d) ? [$0[d]] : nil } ?? []))
            new = tidy(new, ref.style)
            dv = new - k.value[d]
        }
        replay("Move Keyframes") { p in
            p.moveKeyframes(ids, by: dt)
            guard dv != 0 else { return }
            for key in ids { p.updateKeyframe(key) { f in
                guard f.value.indices.contains(d) else { return }
                if isLinked, abs(f.value[d]) > 1e-6 { let r = self.tidy(f.value[d] + dv, ref.style) / f.value[d]; for j in f.value.indices { f.value[j] *= r } }
                else if isLinked { for j in f.value.indices { f.value[j] = dv } }
                else { f.value[d] = self.tidy(f.value[d] + dv, ref.style) }
            } }
        }
        readout = "\(timeText(k.time + dt, l))   \(Scrub.text(new * factor)) \(unit)"
    }

    private func tidy(_ v: Double, _ style: PropStyle) -> Double {
        switch style {
        case .slider(let r, _): return min(max(v, r.lowerBound), r.upperBound)
        case .integer(let r): return min(max(v.rounded(), r.lowerBound), r.upperBound)
        default: return v
        }
    }
    private func timeText(_ local: Double, _ l: Layer) -> String { editor.comp.timecode(local + l.startTime) }

    /// Axes that follow a change on one of them, with how large their values are in comparison.
    private func linked(_ d: Int, _ k: Keyframe) -> [(axis: Int, ratio: Double)] {
        guard isLinked else { return [(d, 1)] }
        return k.value.indices.map { j in (j, abs(k.value[d]) > 1e-6 ? k.value[j] / k.value[d] : 1) }
    }

    private func moveHandle(_ id: UUID, _ side: KeySide, _ d: Int, _ moved: CGPoint) {
        guard let start, let i = start.keyframes.firstIndex(where: { $0.id == id }) else { return }
        let k = start.keyframes[i], s = side == .outgoing ? start.graphSegment(i, dimension: d) : start.graphSegment(i - 1, dimension: d)
        guard let s else { return }
        let old = side == .outgoing ? s.outgoingEase : s.incomingEase, span = s.duration, way = side == .outgoing ? 1.0 : -1.0
        let other = side == .outgoing ? start.graphSegment(i - 1, dimension: d)?.incomingEase : start.graphSegment(i, dimension: d)?.outgoingEase
        let dt = Double(moved.x / area.width) * (t1 - t0), dv = -Double(moved.y / area.height) * (v1 - v0)
        var reach = min(max(old.influence * span + dt * way, span * Ease.minimumInfluence), span)
        if abs(reach - span / 3) < Double(5 / area.width) * (t1 - t0) { reach = span / 3 }
        let influence = reach / span
        var speed: Double
        if showsSpeed { speed = stick(old.speed + dv, to: [0] + (other.map { [$0.speed] } ?? [])) }
        else {
            // The handle keeps its height while it moves sideways, so the speed follows from where it ends up.
            let rise = old.speed * old.influence * span * way + dv, level = stick(rise, to: [0] + (other.map { [$0.speed * reach * way] } ?? []))
            speed = level / (reach * way)
        }
        if !speed.isFinite { speed = 0 }
        replay("Edit Curve") { p in for e in linked(d, k) { p.setEase(id, side: side, dimension: e.axis, Ease(speed: speed * e.ratio, influence: influence)) } }
        readout = "\(side == .outgoing ? "Out" : "In")  \(Scrub.text(speed * factor, step: 1)) \(unit)/s   \(Int((influence * 100).rounded())) %"
    }

    // MARK: Two fingers

    @objc private func twoFingers(_ g: UIGestureRecognizer) {
        switch g.state {
        case .began, .changed:
            guard g.numberOfTouches > 1 else { return }
            let a = g.location(ofTouch: 0, in: self), b = g.location(ofTouch: 1, in: self)
            guard let first = touches else { touches = (a, b); startView = (t0, t1, v0, v1); return }
            let (s0, s1, w0, w1) = startView
            // Each direction only zooms when the fingers are apart in it. Otherwise it just moves.
            let w = abs(first.a.x - first.b.x), h = abs(first.a.y - first.b.y)
            let zx = w > 44 ? max(abs(a.x - b.x), 12) / w : 1, zy = h > 44 ? max(abs(a.y - b.y), 12) / h : 1
            let from = CGPoint(x: (first.a.x + first.b.x) / 2, y: (first.a.y + first.b.y) / 2), now = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
            let frame = editor.comp.frameDuration, dt = min(max((s1 - s0) / Double(zx), frame * 3), 7200), dv = max((w1 - w0) / Double(zy), 1e-6)
            let t = s0 + Double(from.x / area.width) * (s1 - s0), v = w0 + Double((area.maxY - from.y) / area.height) * (w1 - w0)
            t0 = t - Double(now.x / area.width) * dt; t1 = t0 + dt
            v0 = v - Double((area.maxY - now.y) / area.height) * dv; v1 = v0 + dv
            isCustom = true
            setNeedsDisplay(); placePlayhead()
        default: touches = nil
        }
    }

    // MARK: Taps

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        let q = g.location(in: self), now = CACurrentMediaTime()
        let isDouble = now - lastTap.at < 0.35 && hypot(q.x - lastTap.point.x, q.y - lastTap.point.y) < 30
        lastTap = isDouble ? (0, .zero) : (now, q)
        guard let l = owner, let r = ref, let p = property else { return }
        switch find(q) {
        case .ruler: editor.seek(time(q.x) + l.startTime)
        case .key(let id, _):
            let k = KeyRef(layer: l.id, prop: r.id, key: id)
            if editor.isMultiSelecting { if editor.keys.contains(k) { editor.keys.remove(k) } else { editor.keys.insert(k) } }
            else { editor.keys = [k]; if let at = p.keyframes.first(where: { $0.id == id })?.time { editor.seek(at + l.startTime, snap: false) } }
            Haptic.snap()
        case .handle(let id, _, _): pick(id, keeping: editor.isMultiSelecting)
        case .nothing:
            guard isDouble else { if !editor.isMultiSelecting { editor.keys = [] }; return }
            let t = editor.comp.snapped(time(q.x) + l.startTime) - l.startTime, v = p.value(at: t)
            let onCurve = showsSpeed || axes.contains { v.indices.contains($0) && abs(y(v[$0]) - q.y) < 30 }
            if onCurve, r.path == nil { addKey(r, at: t) } else { isCustom = false; fit(); setNeedsDisplay(); placePlayhead() }
        }
    }

    private func addKey(_ r: PropRef, at t: Double) {
        var made: UUID?
        editor.editProperty(r, "Add Keyframe") { p in
            made = p.addKeyframe(at: t)
            if r.style.isStepped, let made { p.updateKeyframe(made) { $0.outgoing = .hold } }
        }
        if let made { pick(made, keeping: false); Haptic.tap() }
    }

    @objc private func pressed(_ g: UILongPressGestureRecognizer) {
        let q = g.location(in: self)
        switch g.state {
        case .began:
            switch find(q) {
            case .key(let id, _), .handle(let id, _, _):
                pick(id, keeping: chosen.contains(id))
                Haptic.tap()
                menu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: q))
            case .nothing: drag = .marquee; origin = q; box = CGRect(origin: q, size: .zero); boxKeys = editor.isMultiSelecting ? editor.keys : []; Haptic.tap()
            case .ruler: break
            }
        case .changed:
            guard case .marquee = drag, let p = property, let l = owner, let r = ref else { return }
            let area = CGRect(x: min(origin.x, q.x), y: min(origin.y, q.y), width: abs(q.x - origin.x), height: abs(q.y - origin.y)), axes = axes
            box = area
            let inside = p.keyframes.indices.filter { i in axes.contains { d in spots(p, i, d).contains { area.insetBy(dx: -6, dy: -6).contains($0) } } }
            let new = boxKeys.union(inside.map { KeyRef(layer: l.id, prop: r.id, key: p.keyframes[$0].id) })
            if new != editor.keys { editor.keys = new; Haptic.snap() }
            setNeedsDisplay()
        default:
            if case .marquee = drag { drag = .none }
            box = nil
            setNeedsDisplay()
        }
    }

    func editMenuInteraction(_ i: UIEditMenuInteraction, menuFor c: UIEditMenuConfiguration, suggestedActions: [UIMenuElement]) -> UIMenu? {
        let e = editor
        func item(_ title: String, destructive: Bool = false, _ run: @escaping () -> Void) -> UIAction { UIAction(title: title, attributes: destructive ? .destructive : []) { _ in run() } }
        return UIMenu(children: Property.EaseCommand.allCases.map { c in item(c.title) { e.applyEase(c) } } + [item("Copy") { e.copyKeys() }, item("Select All") { if let r = e.graphRef { e.selectAllKeys(r) } }, item("Delete", destructive: true) { e.deleteKeys() }])
    }

    // MARK: VoiceOver

    override var accessibilityElements: [Any]? {
        get {
            guard let p = property, let l = owner else { return [] }
            return p.keyframes.indices.compactMap { i -> UIAccessibilityElement? in
                guard let at = spots(p, i, axes.first ?? 0).first, area.contains(at) else { return nil }
                let e = UIAccessibilityElement(accessibilityContainer: self), k = p.keyframes[i]
                e.accessibilityLabel = "Keyframe at \(timeText(k.time, l))"
                e.accessibilityValue = k.value.map { Scrub.text($0 * factor) }.joined(separator: ", ")
                e.accessibilityIdentifier = "graphKey.\(i)"
                e.accessibilityFrameInContainerSpace = CGRect(x: at.x - 14, y: at.y - 14, width: 28, height: 28)
                if chosen.contains(k.id) { e.accessibilityTraits = .selected }
                return e
            }
        }
        set {}
    }
}
