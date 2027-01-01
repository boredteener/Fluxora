import SwiftUI
import UIKit
import FluxoraCore
import FluxoraRender

struct TimelineStamp: Equatable {
    var revision: Int
    var comp: UUID
    var selection: Set<UUID>
    var primary: UUID?
    var keys: Set<KeyRef>
    var expanded: Set<UUID>
    var graph: String?
    var time: Double
    var isPlaying: Bool
}

struct TimelinePanel: View {
    let editor: EditorModel
    var body: some View {
        Representable(editor: editor, stamp: TimelineStamp(revision: editor.revision, comp: editor.compID, selection: editor.selection, primary: editor.primaryID, keys: editor.keys, expanded: editor.expanded, graph: editor.graphProp, time: editor.time, isPlaying: editor.isPlaying))
    }
    private struct Representable: UIViewRepresentable {
        let editor: EditorModel
        let stamp: TimelineStamp
        func makeUIView(context: Context) -> TimelineView { TimelineView(editor) }
        func updateUIView(_ v: TimelineView, context: Context) { v.update(stamp) }
        static func dismantleUIView(_ v: TimelineView, coordinator: ()) { v.detach() }
    }
}

/// Pictures and waveforms of clips, loaded in the background and kept while the project is open.
@MainActor final class ClipPictures {
    private var makers: [UUID: ClipThumbnails] = [:]
    private var images: [UUID: [Int: CGImage]] = [:]
    private var order: [(UUID, Int)] = []
    private var waiting: Set<String> = []
    private var peaks: [UUID: WaveformPeaks] = [:]
    private var opening: Set<UUID> = []
    var changed: (() -> Void)?

    /// The picture closest to a source time. Asks for the exact one if it is not there yet.
    func image(_ a: Asset, folder: URL, at time: Double, step: Double) -> CGImage? {
        let slot = a.kind == .image ? 0 : Int((time / step).rounded(.down)) * max(Int(step * 1000), 1)
        if let hit = images[a.id]?[slot] { return hit }
        let key = "\(a.id)|\(slot)"
        if waiting.count < 6, waiting.insert(key).inserted {
            if a.kind == .image {
                let url = folder.appendingPathComponent(a.fileName)
                Task.detached(priority: .utility) {
                    var small: CGImage?
                    if let s = CGImageSourceCreateWithURL(url as CFURL, nil) { small = CGImageSourceCreateThumbnailAtIndex(s, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 160] as CFDictionary) }
                    let result = small
                    await MainActor.run { self.store(result, a.id, slot, key) }
                }
            } else {
                let maker = makers[a.id] ?? ClipThumbnails(url: folder.appendingPathComponent(a.proxyFileName ?? a.fileName))
                makers[a.id] = maker
                let at = (time / step).rounded(.down) * step
                Task.detached(priority: .utility) { let i = await maker.image(at: at); await MainActor.run { self.store(i, a.id, slot, key) } }
            }
        }
        // Any nearby picture is better than an empty box.
        return images[a.id]?.min { abs($0.key - slot) < abs($1.key - slot) }?.value
    }

    private func store(_ i: CGImage?, _ id: UUID, _ slot: Int, _ key: String) {
        waiting.remove(key)
        guard let i else { return }
        images[id, default: [:]][slot] = i
        order.append((id, slot))
        if order.count > 400 { let old = order.removeFirst(); images[old.0]?[old.1] = nil }
        changed?()
    }

    func waveform(_ a: Asset, folder: URL) -> WaveformPeaks? {
        if let p = peaks[a.id] { return p }
        let url = folder.appendingPathComponent(a.fileName)
        if opening.insert(a.id).inserted {
            Task.detached(priority: .utility) {
                let p = (try? AudioStore.shared.clip(url))?.waveform()
                await MainActor.run { if let p { self.peaks[a.id] = p; self.changed?() } }
            }
        }
        return nil
    }
    func forget() { images.removeAll(); order.removeAll() }
}

/// Layers over time. Drawn by hand so hundreds of clips and keyframes stay fluid.
final class TimelineView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate, UIEditMenuInteractionDelegate {
    enum Row {
        case group(LayerGroup, span: ClosedRange<Double>)
        case layer(Layer, isInGroup: Bool)
        case prop(Layer, PropRef, String)
        var layerID: UUID? { switch self { case .layer(let l, _), .prop(let l, _, _): return l.id; default: return nil } }
    }
    private enum Target {
        case nothing, ruler, divider
        case headerRow(Int), eye(Int), arrow(Int), clip(Int), clipStart(Int), clipEnd(Int), key(Int, [KeyRef], Double), marker(UUID)
        case workStart, workEnd
    }

    private let editor: EditorModel
    private let scroll = UIScrollView(), canvas = Painter(), pictures = ClipPictures()
    private let playhead = CALayer(), knob = CAShapeLayer()
    private let grab = UIPanGestureRecognizer(), pinch = UIPinchGestureRecognizer(), tap = UITapGestureRecognizer(), press = UILongPressGestureRecognizer()
    private lazy var menu = UIEditMenuInteraction(delegate: self)
    private var menuActions: [UIMenuElement] = []
    private var stamp: TimelineStamp?
    private var rows: [Row] = [], tops: [CGFloat] = []
    private var cached = Set<Int>()

    private var pointsPerSecond: CGFloat = 60
    private var rowHeight = CGFloat(UserDefaults.standard.object(forKey: Pref.rowHeight) as? Double ?? 38)
    private var headerWidth = CGFloat(UserDefaults.standard.object(forKey: Pref.headerWidth) as? Double ?? 132)
    private let rulerHeight: CGFloat = 28, propHeight: CGFloat = 28, edge: CGFloat = 16
    private var hasFitted = false

    // While dragging.
    private var target = Target.nothing
    private var gesture = "", start: Project?, startTime = 0.0, startX: CGFloat = 0, startWidth: CGFloat = 0
    private var snapLine: Double?
    private var link: CADisplayLink?, lastTouch = CGPoint.zero
    private var reorderFrom: Int?, reorderTo: Int?
    private var pinchStart = (pps: CGFloat(60), row: CGFloat(38), time: 0.0, horizontal: true)
    private var lastTap: (at: TimeInterval, layer: UUID?) = (0, nil)

    final class Painter: UIView {
        var painter: ((CGContext, CGRect) -> Void)?
        override func draw(_ rect: CGRect) { if let c = UIGraphicsGetCurrentContext() { painter?(c, rect) } }
    }

    init(_ editor: EditorModel) {
        self.editor = editor
        super.init(frame: .zero)
        backgroundColor = Theme.track
        clipsToBounds = true
        canvas.isOpaque = true; canvas.backgroundColor = Theme.track; canvas.contentMode = .redraw; canvas.isUserInteractionEnabled = false
        canvas.painter = { [weak self] c, r in self?.paint(c, r) }
        addSubview(canvas)
        playhead.backgroundColor = Theme.accent.cgColor
        layer.addSublayer(playhead)
        knob.path = UIBezierPath(points: [CGPoint(x: -6, y: 0), CGPoint(x: 6, y: 0), CGPoint(x: 6, y: 8), CGPoint(x: 0, y: 14), CGPoint(x: -6, y: 8)]).cgPath
        knob.fillColor = Theme.accent.cgColor
        layer.addSublayer(knob)
        scroll.delegate = self
        scroll.isDirectionalLockEnabled = true; scroll.alwaysBounceVertical = true
        scroll.showsHorizontalScrollIndicator = false; scroll.contentInsetAdjustmentBehavior = .never
        addSubview(scroll)
        for g in [grab, pinch, tap, press] as [UIGestureRecognizer] { g.delegate = self; scroll.addGestureRecognizer(g) }
        grab.maximumNumberOfTouches = 1
        grab.addTarget(self, action: #selector(grabbed)); pinch.addTarget(self, action: #selector(pinched)); tap.addTarget(self, action: #selector(tapped)); press.addTarget(self, action: #selector(pressed))
        press.minimumPressDuration = 0.38
        scroll.panGestureRecognizer.require(toFail: grab)
        addInteraction(menu)
        pictures.changed = { [weak self] in self?.canvas.setNeedsDisplay() }
        editor.timeListeners[ObjectIdentifier(self)] = { [weak self] t in self?.timeChanged(t) }
        editor.frameListeners[ObjectIdentifier(self)] = { [weak self] in self?.framesChanged() }
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (v: TimelineView, _: UITraitCollection) in v.recolor() }
        isAccessibilityElement = false
        accessibilityIdentifier = "timeline"
    }
    required init?(coder: NSCoder) { fatalError() }

    func detach() { editor.timeListeners[ObjectIdentifier(self)] = nil; editor.frameListeners[ObjectIdentifier(self)] = nil; link?.invalidate() }

    private func recolor() {
        traitCollection.performAsCurrent { playhead.backgroundColor = Theme.accent.cgColor; knob.fillColor = Theme.accent.cgColor }
        canvas.setNeedsDisplay()
    }

    // MARK: Layout

    func update(_ s: TimelineStamp) {
        let old = stamp
        stamp = s
        if old?.comp != s.comp { hasFitted = false; pictures.forget() }
        if old?.revision != s.revision || old?.comp != s.comp || old?.expanded != s.expanded { rebuild() }
        if old?.comp != s.comp { setNeedsLayout() }
        canvas.setNeedsDisplay()
        placePlayhead(editor.clock.now)
    }

    private func rebuild() {
        let c = editor.comp
        rows = []
        var seen = Set<UUID>()
        for l in c.layers {
            let g = l.groupID.flatMap { id in c.groups.first { $0.id == id } }
            if let g, seen.insert(g.id).inserted {
                let members = c.layers.filter { $0.groupID == g.id }
                rows.append(.group(g, span: (members.map(\.inPoint).min() ?? 0)...(members.map(\.outPoint).max() ?? 0)))
            }
            if g?.isCollapsed == true { continue }
            rows.append(.layer(l, isInGroup: g != nil))
            if editor.expanded.contains(l.id) { for p in PropIndex.animated(l) { for r in p.refs { rows.append(.prop(l, r, p.title)) } } }
        }
        measure()
    }

    private func height(_ r: Row) -> CGFloat { switch r { case .layer: return rowHeight; case .group: return 26; case .prop: return propHeight } }
    private func measure() {
        var y: CGFloat = 0
        tops = rows.map { let t = y; y += height($0); return t }
        tops.append(y)
        let size = CGSize(width: headerWidth + CGFloat(editor.comp.duration) * pointsPerSecond + 120, height: y + rulerHeight + 60)
        if scroll.contentSize != size { scroll.contentSize = size }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        scroll.frame = bounds; canvas.frame = bounds
        if !hasFitted, bounds.width > headerWidth + 60 {
            hasFitted = true
            // Short projects fill the width. Long ones start at a scale where cuts are still easy to grab.
            pointsPerSecond = min(max((bounds.width - headerWidth - 30) / CGFloat(max(editor.comp.duration, 0.1)), 18), 160)
            measure()
        }
        canvas.setNeedsDisplay()
        placePlayhead(editor.clock.now)
    }

    private func x(_ t: Double) -> CGFloat { headerWidth + CGFloat(t) * pointsPerSecond - scroll.contentOffset.x }
    private func time(_ x: CGFloat) -> Double { Double((x - headerWidth + scroll.contentOffset.x) / pointsPerSecond) }
    private func y(_ row: Int) -> CGFloat { rulerHeight + tops[row] - scroll.contentOffset.y }
    private func row(at y: CGFloat) -> Int? {
        let v = y - rulerHeight + scroll.contentOffset.y
        guard y >= rulerHeight, v >= 0, let i = tops.lastIndex(where: { $0 <= v }), i < rows.count else { return nil }
        return i
    }

    func scrollViewDidScroll(_ s: UIScrollView) { canvas.setNeedsDisplay(); placePlayhead(editor.clock.now) }

    private func placePlayhead(_ t: Double) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let px = x(t)
        playhead.frame = CGRect(x: px - 0.75, y: 8, width: 1.5, height: bounds.height)
        knob.position = CGPoint(x: px, y: 2)
        let hidden = px < headerWidth - 1
        playhead.isHidden = hidden; knob.isHidden = hidden
        CATransaction.commit()
    }

    private func timeChanged(_ t: Double) {
        if editor.isPlaying, !scroll.isDragging, !scroll.isDecelerating {
            let px = x(t)
            // Turns the page when the playhead leaves it.
            if px > bounds.width - 16 || px < headerWidth { scroll.contentOffset.x = max(0, min(CGFloat(t) * pointsPerSecond - 12, scroll.contentSize.width - bounds.width)) }
        }
        placePlayhead(t)
    }
    private func framesChanged() { let now = editor.preview.cachedFrames; if now != cached { cached = now; canvas.setNeedsDisplay(CGRect(x: 0, y: 0, width: bounds.width, height: rulerHeight + 1)) } }

    // MARK: Painting

    private func text(_ s: String, _ r: CGRect, size: CGFloat = 11, weight: UIFont.Weight = .regular, color: UIColor = Theme.text) {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        let f = UIFont.systemFont(ofSize: size, weight: weight), h = f.lineHeight
        (s as NSString).draw(in: CGRect(x: r.minX, y: r.midY - h / 2, width: max(r.width, 0), height: h), withAttributes: [.font: f, .foregroundColor: color, .paragraphStyle: p])
    }
    private static var symbols: [String: UIImage] = [:]
    private func symbol(_ name: String, _ center: CGPoint, _ size: CGFloat, _ color: UIColor) {
        let image = Self.symbols[name + "\(size)"] ?? UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: .medium))?.withRenderingMode(.alwaysTemplate)
        guard let image else { return }
        Self.symbols[name + "\(size)"] = image
        image.withTintColor(color).draw(in: CGRect(x: center.x - image.size.width / 2, y: center.y - image.size.height / 2, width: image.size.width, height: image.size.height))
    }
    private func diamond(_ c: CGContext, _ p: CGPoint, _ r: CGFloat, fill: UIColor, holds: Bool = false) {
        c.beginPath()
        if holds { c.addRect(CGRect(x: p.x - r * 0.75, y: p.y - r * 0.75, width: r * 1.5, height: r * 1.5)) }
        else { c.move(to: CGPoint(x: p.x, y: p.y - r)); c.addLine(to: CGPoint(x: p.x + r, y: p.y)); c.addLine(to: CGPoint(x: p.x, y: p.y + r)); c.addLine(to: CGPoint(x: p.x - r, y: p.y)); c.closePath() }
        c.setFillColor(fill.cgColor); c.setStrokeColor(UIColor.black.withAlphaComponent(0.55).cgColor); c.setLineWidth(1)
        c.drawPath(using: .fillStroke)
    }

    private func paint(_ c: CGContext, _ dirty: CGRect) {
        let comp = editor.comp, selection = editor.selection
        c.setFillColor(Theme.track.cgColor); c.fill(bounds)
        guard tops.count == rows.count + 1 else { return }
        if dirty.maxY > rulerHeight + 2 {
            c.saveGState()
            c.clip(to: CGRect(x: 0, y: rulerHeight, width: bounds.width, height: bounds.height - rulerHeight))
            // Time after the end of the composition is shaded.
            let end = x(comp.duration)
            for i in rows.indices {
                let top = y(i), h = height(rows[i])
                guard top < bounds.maxY, top + h > rulerHeight else { continue }
                let whole = CGRect(x: headerWidth, y: top, width: bounds.width - headerWidth, height: h)
                c.saveGState(); c.clip(to: whole)
                switch rows[i] {
                case .group(let g, let span):
                    c.setFillColor(Theme.labels[g.colorLabel % 8].withAlphaComponent(0.4).cgColor)
                    c.fill(CGRect(x: x(span.lowerBound), y: top + 9, width: CGFloat(span.upperBound - span.lowerBound) * pointsPerSecond, height: h - 18))
                case .layer(let l, _): paintClip(c, l, CGRect(x: x(l.inPoint), y: top + 1, width: CGFloat(l.duration) * pointsPerSecond, height: h - 2), selected: selection.contains(l.id))
                case .prop(let l, let r, _): paintKeys(c, l, r, top + h / 2)
                }
                c.restoreGState()
                c.setFillColor(Theme.line.withAlphaComponent(0.5).cgColor); c.fill(CGRect(x: headerWidth, y: top + h - 0.5, width: bounds.width, height: 0.5))
            }
            if end < bounds.width { c.setFillColor(Theme.back.withAlphaComponent(0.72).cgColor); c.fill(CGRect(x: max(end, headerWidth), y: rulerHeight, width: bounds.width, height: bounds.height)) }
            for m in comp.markers { let mx = x(m.time); if mx > headerWidth, mx < bounds.width { c.setFillColor((m.kind == .beat ? Theme.key : Theme.good).withAlphaComponent(0.35).cgColor); c.fill(CGRect(x: mx, y: rulerHeight, width: 1, height: bounds.height)) } }
            if let s = snapLine { c.setFillColor(Theme.key.cgColor); c.fill(CGRect(x: x(s) - 0.5, y: rulerHeight, width: 1, height: bounds.height)) }
            for i in rows.indices {
                let top = y(i), h = height(rows[i])
                if top < bounds.maxY, top + h > rulerHeight { paintHeader(c, i, CGRect(x: 0, y: top, width: headerWidth, height: h)) }
            }
            if rows.isEmpty { text("Add a layer with the + button, or import a clip.", CGRect(x: 14, y: rulerHeight + 14, width: bounds.width - 28, height: 30), size: 13, color: Theme.dim) }
            c.setFillColor(Theme.line.cgColor); c.fill(CGRect(x: headerWidth - 1, y: rulerHeight, width: 1, height: bounds.height))
            if let to = reorderTo, tops.indices.contains(to) { c.setFillColor(Theme.accent.cgColor); c.fill(CGRect(x: 0, y: rulerHeight + tops[to] - scroll.contentOffset.y - 1, width: bounds.width, height: 2)) }
            c.restoreGState()
        }
        paintRuler(c, comp)
    }

    private func paintRuler(_ c: CGContext, _ comp: Composition) {
        c.setFillColor(Theme.panel.cgColor); c.fill(CGRect(x: 0, y: 0, width: bounds.width, height: rulerHeight))
        c.saveGState(); c.clip(to: CGRect(x: headerWidth, y: 0, width: bounds.width - headerWidth, height: rulerHeight + 2))
        if let w = comp.workArea { c.setFillColor(Theme.accent.withAlphaComponent(0.22).cgColor); c.fill(CGRect(x: x(w.lowerBound), y: 0, width: CGFloat(w.upperBound - w.lowerBound) * pointsPerSecond, height: rulerHeight)); c.setFillColor(Theme.accent.cgColor); for t in [w.lowerBound, w.upperBound] { c.fill(CGRect(x: x(t) - 1.5, y: 0, width: 3, height: rulerHeight)) } }
        let fps = comp.fps, steps: [Double] = [1 / fps, 2 / fps, 5 / fps, 10 / fps, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300], major = steps.first { CGFloat($0) * pointsPerSecond >= 62 } ?? 600, minor = steps.last { $0 < major && CGFloat($0) * pointsPerSecond >= 7 }
        let from = max(0, time(headerWidth)), to = time(bounds.width)
        if let minor { c.setFillColor(Theme.faint.cgColor); var t = (from / minor).rounded(.down) * minor; while t <= to { c.fill(CGRect(x: x(t), y: rulerHeight - 5, width: 0.7, height: 5)); t += minor } }
        var t = (from / major).rounded(.down) * major
        while t <= to {
            c.setFillColor(Theme.dim.cgColor); c.fill(CGRect(x: x(t), y: rulerHeight - 9, width: 1, height: 9))
            let total = Int((t * fps).rounded()), rate = max(1, Int(fps.rounded())), s = total / rate, f = total % rate
            text(major < 1 && f != 0 ? "\(f)f" : String(format: "%d:%02d", s / 60, s % 60), CGRect(x: x(t) + 3, y: 2, width: 60, height: 14), size: 9.5, color: Theme.dim)
            t += major
        }
        for m in comp.markers {
            let mx = x(m.time)
            guard mx > headerWidth - 6, mx < bounds.width + 6 else { continue }
            if m.kind == .beat { c.setFillColor(Theme.key.cgColor); c.fill(CGRect(x: mx - 1, y: rulerHeight - 8, width: 2.5, height: 8)) }
            else { c.setFillColor(Theme.good.cgColor); c.beginPath(); c.move(to: CGPoint(x: mx - 5, y: rulerHeight - 12)); c.addLine(to: CGPoint(x: mx + 5, y: rulerHeight - 12)); c.addLine(to: CGPoint(x: mx, y: rulerHeight)); c.fillPath(); if !m.name.isEmpty { text(m.name, CGRect(x: mx + 6, y: rulerHeight - 14, width: 90, height: 12), size: 9, color: Theme.good) } }
        }
        // Frames that are ready to play.
        c.setFillColor(Theme.good.cgColor)
        var run: (Int, Int)?
        func flush() { if let r = run { c.fill(CGRect(x: x(Double(r.0) / fps), y: rulerHeight - 2, width: CGFloat(Double(r.1 - r.0 + 1) / fps) * pointsPerSecond, height: 2)) } }
        for f in cached.sorted() { if let r = run, f == r.1 + 1 { run = (r.0, f) } else { flush(); run = (f, f) } }
        flush()
        c.restoreGState()
        text(editor.trail.count > 1 ? comp.name : "\(comp.layers.count) layer\(comp.layers.count == 1 ? "" : "s")", CGRect(x: 10, y: 0, width: headerWidth - 14, height: rulerHeight), size: 10, color: Theme.dim)
        c.setFillColor(Theme.line.cgColor); c.fill(CGRect(x: 0, y: rulerHeight - 0.5, width: bounds.width, height: 0.5)); c.fill(CGRect(x: headerWidth - 1, y: 0, width: 1, height: rulerHeight))
    }

    private func paintHeader(_ c: CGContext, _ i: Int, _ r: CGRect) {
        let chosen = rows[i].layerID.map { editor.selection.contains($0) } ?? false
        var fill = chosen ? Theme.raised : Theme.panel
        if case .prop = rows[i] { fill = Theme.track }
        c.setFillColor(fill.cgColor); c.fill(r)
        c.setFillColor(Theme.line.withAlphaComponent(0.7).cgColor); c.fill(CGRect(x: 0, y: r.maxY - 0.5, width: r.width, height: 0.5))
        switch rows[i] {
        case .group(let g, _):
            symbol(g.isCollapsed ? "chevron.right" : "chevron.down", CGPoint(x: 14, y: r.midY), 9, Theme.dim)
            c.setFillColor(Theme.labels[g.colorLabel % 8].cgColor); c.fill(CGRect(x: 0, y: r.minY, width: 4, height: r.height - 0.5))
            text(g.name, CGRect(x: 26, y: r.minY, width: r.width - 32, height: r.height), size: 11, weight: .semibold)
        case .layer(let l, let inGroup):
            let indent: CGFloat = inGroup ? 8 : 0
            c.setFillColor(Theme.labels[l.colorLabel % 8].cgColor); c.fill(CGRect(x: indent, y: r.minY, width: 4, height: r.height - 0.5))
            if chosen { c.setFillColor(Theme.accent.cgColor); c.fill(CGRect(x: r.maxX - 3, y: r.minY, width: 2, height: r.height - 0.5)) }
            let animated = !PropIndex.animated(l).isEmpty
            if animated { symbol(editor.expanded.contains(l.id) ? "chevron.down" : "chevron.right", CGPoint(x: indent + 14, y: r.midY), 9, Theme.dim) }
            symbol(l.content.symbol, CGPoint(x: indent + 30, y: r.midY), 11, chosen ? Theme.text : Theme.dim)
            let color = l.isVisible ? Theme.text : Theme.faint
            var badges: [String] = []
            if l.is3D { badges.append("3D") }; if l.motionBlur { badges.append("MB") }; if l.matte != nil { badges.append("Matte") }; if l.parentID != nil { badges.append("↳") }; if l.isSolo { badges.append("Solo") }; if l.blendMode != .normal { badges.append(l.blendMode.title) }
            let box = CGRect(x: indent + 41, y: r.minY, width: r.width - 41 - indent - 30, height: r.height)
            if r.height > 36, !badges.isEmpty {
                text(l.name, CGRect(x: box.minX, y: box.midY - 15, width: box.width, height: 15), size: 11.5, weight: chosen ? .semibold : .regular, color: color)
                text(badges.joined(separator: "  "), CGRect(x: box.minX, y: box.midY + 1, width: box.width, height: 12), size: 9, color: Theme.dim)
            } else { text(l.name, box, size: 11.5, weight: chosen ? .semibold : .regular, color: color) }
            let eye: String
            if case .audio = l.content { eye = l.audio.isMuted ? "speaker.slash" : "speaker.wave.2" } else { eye = l.isLocked ? "lock.fill" : l.isVisible ? "eye" : "eye.slash" }
            symbol(eye, CGPoint(x: r.maxX - 17, y: r.midY), 11, l.isVisible && !l.audio.isMuted ? Theme.dim : Theme.faint)
        case .prop(let l, let p, let group):
            let on = editor.graphProp == p.id && editor.primaryID == l.id
            if on { c.setFillColor(Theme.accent.withAlphaComponent(0.16).cgColor); c.fill(r) }
            text(p.title, CGRect(x: 22, y: r.minY + 1, width: r.width - 26, height: 15), size: 10.5, color: on ? Theme.accent : Theme.text)
            text(group, CGRect(x: 22, y: r.minY + 14, width: r.width - 26, height: 12), size: 8.5, color: Theme.faint)
        }
    }

    private func paintClip(_ c: CGContext, _ l: Layer, _ r: CGRect, selected: Bool) {
        let color = Theme.labels[l.colorLabel % 8], alpha: CGFloat = l.isVisible ? 1 : 0.4, seen = r.intersection(CGRect(x: headerWidth - 1, y: r.minY, width: bounds.width - headerWidth + 2, height: r.height))
        guard !seen.isNull, seen.width > 0 else { return }
        c.saveGState()
        c.setAlpha(alpha)
        c.clip(to: r)
        c.setFillColor(color.withAlphaComponent(0.55).cgColor); c.fill(seen)
        let asset = editor.project.asset(l.content.assetID)
        if let a = asset, a.kind == .video || a.kind == .image, r.height > 20 { paintPictures(c, l, a, r, seen) }
        if let a = asset, a.hasAudio || a.kind == .audio { paintWave(c, l, a, CGRect(x: r.minX, y: a.kind == .audio ? r.minY + 2 : r.maxY - r.height * 0.34, width: r.width, height: a.kind == .audio ? r.height - 4 : r.height * 0.34), seen, color: a.kind == .audio ? UIColor.white.withAlphaComponent(0.85) : UIColor.white.withAlphaComponent(0.6)) }
        if asset == nil || asset?.kind == .audio { text(l.name, CGRect(x: max(r.minX, headerWidth) + 7, y: r.minY, width: seen.width - 12, height: asset == nil ? r.height : 14), size: 10, weight: .medium, color: .white) }
        if l.content.canRetime, l.retime.mode != .off { paintSpeed(c, l, r, seen) }
        // Keyframes of closed layers show as small marks.
        if !editor.expanded.contains(l.id) {
            var times = Set<Int>()
            for g in PropIndex.animated(l) { for p in g.refs { p.get(l)?.keyframes.forEach { times.insert(Int((($0.time + l.startTime) * 1000).rounded())) } } }
            for t in times { let kx = x(Double(t) / 1000); if kx > headerWidth - 4, kx < bounds.width + 4 { diamond(c, CGPoint(x: kx, y: r.maxY - 5), 3.2, fill: Theme.key) } }
        }
        c.restoreGState()
        // Media that runs out before the layer does.
        if let d = editor.project.sourceDuration(of: l), l.retime.mode == .off {
            let a = x(l.startTime + d), b = x(l.startTime)
            c.setFillColor(UIColor.black.withAlphaComponent(0.45).cgColor)
            if a < r.maxX - 1 { c.fill(CGRect(x: max(a, r.minX), y: r.minY, width: r.maxX - max(a, r.minX), height: r.height)) }
            if b > r.minX + 1 { c.fill(CGRect(x: r.minX, y: r.minY, width: min(b, r.maxX) - r.minX, height: r.height)) }
        }
        if selected {
            c.setStrokeColor(Theme.accent.cgColor); c.setLineWidth(1.5); c.stroke(r.insetBy(dx: 0.75, dy: 0.75))
            if !l.isLocked, r.width > 26 { c.setFillColor(Theme.accent.cgColor); for e in [CGRect(x: r.minX, y: r.minY, width: 5, height: r.height), CGRect(x: r.maxX - 5, y: r.minY, width: 5, height: r.height)] { c.fill(e) }; c.setFillColor(Theme.onAccent.cgColor); for e in [r.minX + 2, r.maxX - 3] { c.fill(CGRect(x: e, y: r.midY - 5, width: 1, height: 10)) } }
        } else { c.setStrokeColor(UIColor.black.withAlphaComponent(0.4).cgColor); c.setLineWidth(1); c.stroke(r.insetBy(dx: 0.5, dy: 0.5)) }
    }

    private func paintPictures(_ c: CGContext, _ l: Layer, _ a: Asset, _ r: CGRect, _ seen: CGRect) {
        let ratio = CGFloat(max(a.width, 1)) / CGFloat(max(a.height, 1)), w = max(r.height * min(max(ratio, 0.6), 2), 20), map = l.content.canRetime && l.retime.mode != .off ? editor.evaluator.retimeMap(l) : nil
        // Pictures are spaced evenly in source time, so scrolling and zooming reuse them.
        let raw = Double(w / pointsPerSecond), step = [0.25, 0.5, 1, 2, 4, 8, 16, 32, 64].first { $0 >= raw } ?? 64
        var tile = max(0, Int((seen.minX - r.minX) / w))
        while r.minX + CGFloat(tile) * w < seen.maxX {
            let box = CGRect(x: r.minX + CGFloat(tile) * w, y: r.minY, width: w, height: r.height), local = l.localTime(time(box.midX)), at = map?.sourceTime(local) ?? local
            if let image = pictures.image(a, folder: editor.mediaFolder, at: max(0, min(at, max(a.duration - 0.05, 0))), step: step) {
                let iw = CGFloat(image.width), ih = CGFloat(image.height), k = max(box.width / iw, box.height / ih), size = CGSize(width: iw * k, height: ih * k)
                c.saveGState(); c.clip(to: box.intersection(r))
                // Core Graphics draws images from the bottom up.
                c.translateBy(x: box.midX, y: box.midY); c.scaleBy(x: 1, y: -1)
                c.interpolationQuality = .low
                c.draw(image, in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
                c.restoreGState()
            }
            tile += 1
        }
        c.setFillColor(UIColor.black.withAlphaComponent(0.18).cgColor); c.fill(seen)
        if seen.width > 50 { text(l.name, CGRect(x: max(r.minX, headerWidth) + 7, y: r.minY + 1, width: seen.width - 12, height: 13), size: 9.5, weight: .semibold, color: .white) }
    }

    private func paintWave(_ c: CGContext, _ l: Layer, _ a: Asset, _ r: CGRect, _ seen: CGRect, color: UIColor) {
        guard let peaks = pictures.waveform(a, folder: editor.mediaFolder) else { return }
        let map = l.retime.mode != .off ? editor.evaluator.retimeMap(l) : nil, half = r.height / 2
        c.setFillColor(color.withAlphaComponent(l.audio.isMuted ? 0.25 : 0.85).cgColor)
        var px = seen.minX.rounded(.down)
        var before = { let t = l.localTime(time(px)); return map?.sourceTime(t) ?? t }()
        while px < seen.maxX {
            let t = l.localTime(time(px + 1)), next = map?.sourceTime(t) ?? t, level = CGFloat(pow(peaks.peak(from: before, to: next), 0.7)), h = max(level * half, 0.4)
            c.fill(CGRect(x: px, y: r.midY - h, width: 1, height: h * 2))
            before = next; px += 1
        }
    }

    /// Playback speed as a line over the clip, with the line for a freeze in the middle when it also runs backwards.
    private func paintSpeed(_ c: CGContext, _ l: Layer, _ r: CGRect, _ seen: CGRect) {
        let map = editor.evaluator.retimeMap(l), n = max(2, Int(seen.width / 3)), rates = (0...n).map { map.rate(l.localTime(time(seen.minX + seen.width * CGFloat($0) / CGFloat(n)))) }
        let top = max(rates.map(abs).max() ?? 1, 1), low = (rates.min() ?? 0) < -0.01, zero = low ? r.midY : r.maxY - 3, span = low ? r.height / 2 - 3 : r.height - 6
        c.beginPath()
        for (i, v) in rates.enumerated() { let p = CGPoint(x: seen.minX + seen.width * CGFloat(i) / CGFloat(n), y: zero - CGFloat(v / top) * span); if i == 0 { c.move(to: p) } else { c.addLine(to: p) } }
        c.setStrokeColor(Theme.key.cgColor); c.setLineWidth(1.3); c.strokePath()
        if low { c.setFillColor(UIColor.white.withAlphaComponent(0.3).cgColor); c.fill(CGRect(x: seen.minX, y: zero, width: seen.width, height: 0.7)) }
    }

    private func paintKeys(_ c: CGContext, _ l: Layer, _ r: PropRef, _ mid: CGFloat) {
        guard let p = r.get(l) else { return }
        let ks = p.keyframes
        if let a = ks.first, let b = ks.last, ks.count > 1 { c.setFillColor(Theme.faint.withAlphaComponent(0.6).cgColor); c.fill(CGRect(x: x(a.time + l.startTime), y: mid - 0.5, width: CGFloat(b.time - a.time) * pointsPerSecond, height: 1)) }
        for k in ks {
            let kx = x(k.time + l.startTime)
            guard kx > headerWidth - 8, kx < bounds.width + 8 else { continue }
            let on = editor.keys.contains(KeyRef(layer: l.id, prop: r.id, key: k.id))
            diamond(c, CGPoint(x: kx, y: mid), on ? 7.5 : 6, fill: on ? Theme.accent : k.outgoing == .linear && k.incoming == .linear ? Theme.dim : Theme.key, holds: k.outgoing == .hold)
        }
        if p.hasActiveExpression { text("fx", CGRect(x: max(x(l.inPoint), headerWidth) + 6, y: mid - 8, width: 30, height: 16), size: 10, weight: .semibold, color: Theme.good) }
    }

    // MARK: Finding what was touched

    private func find(_ p: CGPoint, radius: CGFloat = 20) -> Target {
        if p.y < rulerHeight {
            if abs(p.x - headerWidth) < 10 { return .divider }
            guard p.x > headerWidth else { return .nothing }
            if let w = editor.comp.workArea { if abs(p.x - x(w.lowerBound)) < 10 { return .workStart }; if abs(p.x - x(w.upperBound)) < 10 { return .workEnd } }
            return .ruler
        }
        guard let i = row(at: p.y) else { return .nothing }
        if p.x < headerWidth {
            if case .prop = rows[i] { return .headerRow(i) }
            if p.x < 24 { return .arrow(i) }
            if p.x > headerWidth - 34, rows[i].layerID != nil { return .eye(i) }
            return .headerRow(i)
        }
        switch rows[i] {
        case .prop(let l, let r, _):
            guard let p0 = r.get(l), let k = p0.keyframes.min(by: { abs(x($0.time + l.startTime) - p.x) < abs(x($1.time + l.startTime) - p.x) }), abs(x(k.time + l.startTime) - p.x) < radius else { return .nothing }
            return .key(i, [KeyRef(layer: l.id, prop: r.id, key: k.id)], k.time + l.startTime)
        case .layer(let l, _):
            let a = x(l.inPoint), b = x(l.outPoint)
            if editor.selection.contains(l.id), !l.isLocked {
                // The handles reach outside the clip, so very short clips can still be trimmed and moved.
                let inside = min(edge, (b - a) / 4)
                if p.x > a - edge, p.x < a + inside { return .clipStart(i) }
                if p.x > b - inside, p.x < b + edge { return .clipEnd(i) }
            }
            return p.x >= a && p.x <= b ? .clip(i) : .nothing
        case .group: return .clip(i)
        }
    }

    // MARK: Gestures

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith o: UIGestureRecognizer) -> Bool { false }

    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard g === grab else { return true }
        let p = local(grab.location(in: scroll)), v = grab.velocity(in: self), moved = grab.translation(in: self)
        startX = p.x - moved.x
        target = find(CGPoint(x: startX, y: p.y - moved.y))
        let sideways = abs(v.x) > abs(v.y) * 0.8
        switch target {
        case .ruler, .divider, .workStart, .workEnd: return true
        case .clipStart, .clipEnd, .key: return sideways
        case .clip(let i): return sideways && (rows[i].layerID.map { editor.selection.contains($0) } ?? false)
        default: return false
        }
    }
    private func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - scroll.contentOffset.x, y: p.y - scroll.contentOffset.y) }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        let p = local(g.location(in: scroll))
        switch find(p) {
        case .ruler: editor.seek(time(p.x))
        case .arrow(let i):
            switch rows[i] {
            case .group(let g, _): editor.editComp(g.isCollapsed ? "Open Group" : "Close Group") { c in if let k = c.groups.firstIndex(where: { $0.id == g.id }) { c.groups[k].isCollapsed.toggle() } }
            case .layer(let l, _):
                if PropIndex.animated(l).isEmpty { choose(l.id) }
                else if editor.expanded.contains(l.id) { editor.expanded.remove(l.id) } else { editor.expanded.insert(l.id) }
            default: break
            }
        case .eye(let i):
            guard case .layer(let l, _) = rows[i] else { return }
            if l.isLocked { editor.editLayer(l.id, "Unlock Layer") { $0.isLocked = false } }
            else if case .audio = l.content { editor.editLayer(l.id, l.audio.isMuted ? "Unmute" : "Mute") { $0.audio.isMuted.toggle() } }
            else { editor.editLayer(l.id, l.isVisible ? "Hide Layer" : "Show Layer") { $0.isVisible.toggle() } }
        case .headerRow(let i), .clip(let i):
            switch rows[i] {
            case .group(let g, _): editor.selection = Set(editor.comp.layers.filter { $0.groupID == g.id }.map(\.id))
            case .layer(let l, _):
                let now = CACurrentMediaTime()
                if lastTap.layer == l.id, now - lastTap.at < 0.35 { opened(l) } else { choose(l.id) }
                lastTap = (now, l.id)
            case .prop(let l, let r, _): editor.select(l.id); editor.graphProp = r.id; if editor.tab != .graph { editor.tab = .graph }
            }
        case .clipStart(let i), .clipEnd(let i): if let id = rows[i].layerID { choose(id) }
        case .key(_, let refs, let t):
            guard let k = refs.first else { return }
            if !editor.selection.contains(k.layer) { editor.select(k.layer) }
            editor.graphProp = k.prop
            if editor.isMultiSelecting { if editor.keys.contains(k) { editor.keys.remove(k) } else { editor.keys.insert(k) } }
            else { editor.keys = [k]; editor.seek(t, snap: false) }
        case .marker, .divider, .workStart, .workEnd: break
        case .nothing:
            if !editor.keys.isEmpty { editor.keys = [] } else if !editor.isMultiSelecting { editor.select(nil) }
        }
    }

    private func choose(_ id: UUID) { editor.select(id, adding: editor.isMultiSelecting) }
    private func opened(_ l: Layer) {
        switch l.content {
        case .composition(let id): editor.openComp(id)
        case .text(let t): editor.text = TextEntry(title: "Text", value: t.string, hasLines: true) { [editor] s in editor.editLayer(l.id, "Edit Text") { $0.text.string = s } }
        case .text3D(let t): editor.text = TextEntry(title: "3D Text", value: t.string) { [editor] s in editor.editLayer(l.id, "Edit Text") { $0.text3D.string = s } }
        default: editor.text = TextEntry(title: "Layer Name", value: l.name) { [editor] s in if !s.isEmpty { editor.editLayer(l.id, "Rename Layer") { $0.name = s } } }
        }
    }

    @objc private func grabbed(_ g: UIPanGestureRecognizer) {
        let p = local(g.location(in: scroll))
        switch g.state {
        case .began:
            gesture = editor.newGesture("timeline")
            start = editor.project; startTime = time(startX); startWidth = headerWidth
            if case .key(_, let refs, _) = target, let k = refs.first, !editor.keys.contains(k) { if !editor.selection.contains(k.layer) { editor.select(k.layer) }; editor.keys = editor.isMultiSelecting ? editor.keys.union([k]) : [k]; editor.graphProp = k.prop }
            lastTouch = p
            link = CADisplayLink(target: self, selector: #selector(nudge)); link?.add(to: .main, forMode: .common)
            if case .ruler = target {} else { Haptic.tap() }
        case .changed: lastTouch = p; dragged(p)
        default:
            link?.invalidate(); link = nil
            snapLine = nil; target = .nothing; start = nil
            editor.endGesture()
            if g.state == .ended { editor.extendToFit() }
            canvas.setNeedsDisplay()
        }
    }

    /// Scrolls on while a drag is held at the edge.
    @objc private func nudge() {
        if case .divider = target { return }
        let margin: CGFloat = 26, limit = max(0, scroll.contentSize.width - bounds.width)
        var d: CGFloat = 0
        if lastTouch.x > bounds.width - margin { d = (lastTouch.x - bounds.width + margin) / 3 } else if lastTouch.x < headerWidth + 8 { d = (lastTouch.x - headerWidth - 8) / 6 }
        let next = min(max(scroll.contentOffset.x + d, 0), limit)
        if d != 0, next != scroll.contentOffset.x { scroll.contentOffset.x = next; dragged(lastTouch) }
    }

    private func dragged(_ p: CGPoint) {
        let delta = time(p.x) - startTime, comp = start?.composition(editor.compID) ?? editor.comp
        switch target {
        case .ruler: editor.seek(time(p.x))
        case .divider:
            headerWidth = min(max(startWidth + p.x - startX, 84), min(bounds.width * 0.6, 280))
            UserDefaults.standard.set(Double(headerWidth), forKey: Pref.headerWidth)
            measure(); canvas.setNeedsDisplay(); placePlayhead(editor.time)
        case .clip:
            let ids = editor.selection, moving = comp.layers.filter { ids.contains($0.id) && !$0.isLocked }
            guard !moving.isEmpty else { return }
            let d = snap(delta, points: moving.flatMap { [$0.inPoint, $0.outPoint] }, excluding: ids, comp)
            replay("Move Layer") { $0.moveLayers(ids, by: d) }
        case .clipStart(let i), .clipEnd(let i):
            guard let id = rows.indices.contains(i) ? rows[i].layerID : nil, let l = comp.layer(id) else { return }
            var isStart = false
            if case .clipStart = target { isStart = true }
            let d = snap(delta, points: [isStart ? l.inPoint : l.outPoint], excluding: [id], comp)
            // Every selected clip with the same edge is trimmed together.
            let same = Set(comp.layers.filter { editor.selection.contains($0.id) && !$0.isLocked && abs((isStart ? $0.inPoint : $0.outPoint) - (isStart ? l.inPoint : l.outPoint)) < 1e-3 }.map(\.id)).union([id])
            replay(isStart ? "Trim Start" : "Trim End") { c in for k in same { if let old = comp.layer(k) { if isStart { c.trimIn(k, to: old.inPoint + d) } else { c.trimOut(k, to: old.outPoint + d) } } } }
        case .key(_, _, let at):
            guard let start else { return }
            let d = snap(delta, points: [at], excluding: [], comp, keys: true)
            editor.moveKeys(from: start, by: d, gesture: gesture)
        case .workStart: replay("Work Area") { c in if let w = c.workArea { c.workArea = min(max(c.snapped(w.lowerBound + delta), 0), w.upperBound - c.frameDuration)...w.upperBound } }
        case .workEnd: replay("Work Area") { c in if let w = c.workArea { c.workArea = w.lowerBound...max(min(c.snapped(w.upperBound + delta), c.duration), w.lowerBound + c.frameDuration) } }
        default: break
        }
    }

    /// Repeats the whole drag from the state before it, so going back and forth leaves no trace.
    private func replay(_ name: String, _ change: @escaping (inout Composition) -> Void) {
        guard let start else { return }
        let id = editor.compID
        editor.edit(name, gesture: gesture) { p in let assets = p.assets; p = start; p.assets = assets; p.update(id, change) }
    }

    private func snap(_ delta: Double, points: [Double], excluding: Set<UUID>, _ comp: Composition, keys: Bool = false) -> Double {
        let whole = comp.snapped((points.first ?? 0) + delta) - (points.first ?? 0)
        guard UserDefaults.standard.object(forKey: Pref.snaps) as? Bool ?? true else { snapLine = nil; return whole }
        var targets = [0, comp.duration, editor.time] + comp.markers.map(\.time)
        for l in comp.layers where !excluding.contains(l.id) { targets += [l.inPoint, l.outPoint] }
        let reach = Double(8 / pointsPerSecond)
        var best: (gap: Double, line: Double)?
        for p in points { for t in targets { let gap = t - p - delta; if abs(gap) < min(reach, abs(best?.gap ?? .infinity)) { best = (gap, t) } } }
        if let best { if snapLine != best.line { Haptic.snap() }; snapLine = best.line; return delta + best.gap }
        snapLine = nil
        return whole
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began:
            guard g.numberOfTouches > 1 else { return }
            let a = g.location(ofTouch: 0, in: self), b = g.location(ofTouch: 1, in: self), mid = (a.x + b.x) / 2
            pinchStart = (pointsPerSecond, rowHeight, time(mid), abs(a.x - b.x) >= abs(a.y - b.y) * 0.8)
        case .changed:
            let mid = local(g.location(in: scroll))
            if pinchStart.horizontal {
                pointsPerSecond = min(max(pinchStart.pps * g.scale, 4), 2400)
                measure()
                scroll.contentOffset.x = max(0, headerWidth + CGFloat(pinchStart.time) * pointsPerSecond - mid.x)
            } else {
                rowHeight = min(max(pinchStart.row * g.scale, 24), 96)
                UserDefaults.standard.set(Double(rowHeight), forKey: Pref.rowHeight)
                measure()
            }
            canvas.setNeedsDisplay(); placePlayhead(editor.time)
        default: break
        }
    }

    // MARK: Long press

    @objc private func pressed(_ g: UILongPressGestureRecognizer) {
        let p = local(g.location(in: scroll))
        switch g.state {
        case .began:
            switch find(p) {
            case .headerRow(let i) where rows[i].layerID != nil, .arrow(let i) where rows[i].layerID != nil:
                guard case .layer(let l, _) = rows[i], !l.isLocked else { return }
                if !editor.selection.contains(l.id) { editor.select(l.id) }
                reorderFrom = i; reorderTo = i
                Haptic.tap(); canvas.setNeedsDisplay()
            case .headerRow(let i), .arrow(let i): if case .group(let g, _) = rows[i] { present(groupMenu(g), at: p) }
            case .clip(let i), .clipStart(let i), .clipEnd(let i):
                guard case .layer(let l, _) = rows[i] else { return }
                if !editor.selection.contains(l.id) { editor.select(l.id) }
                present(clipMenu(l), at: p)
            case .key(_, let refs, _):
                if let k = refs.first, !editor.keys.contains(k) { editor.select(k.layer); editor.keys = [k]; editor.graphProp = k.prop }
                present(keyMenu(), at: p)
            case .ruler, .workStart, .workEnd: present(rulerMenu(time(p.x)), at: p)
            default:
                if p.x > headerWidth { present([action("Paste Layer", Clipboard.layers.isEmpty) { [editor] in editor.seek(self.time(p.x)); editor.pasteLayers() }, action("Paste Keyframes", Clipboard.keys.isEmpty) { [editor] in editor.pasteKeys() }], at: p) }
            }
        case .changed:
            guard reorderFrom != nil else { return }
            let v = p.y - rulerHeight + scroll.contentOffset.y
            var to = rows.count
            for i in rows.indices { if case .prop = rows[i] { continue }; if v < tops[i] + height(rows[i]) / 2 { to = i; break } }
            if to != reorderTo { reorderTo = to; Haptic.snap(); canvas.setNeedsDisplay() }
        default:
            if let to = reorderTo, reorderFrom != nil {
                let ids = editor.selection, comp = editor.comp
                // Rows also hold groups and properties, so the drop row is turned into a layer position.
                let next = rows[min(to, rows.count)...].compactMap { r -> UUID? in if case .layer(let l, _) = r { return l.id }; if case .group(let g, _) = r { return comp.layers.first { $0.groupID == g.id }?.id }; return nil }.first
                let at = next.flatMap { comp.index(of: $0) } ?? comp.layers.count
                let above = at > 0 ? comp.layers[at - 1] : nil, below = at < comp.layers.count ? comp.layers[at] : nil
                let group = above?.groupID != nil && above?.groupID == below?.groupID ? above?.groupID : nil
                editor.editComp("Reorder Layers") { c in c.reorder(ids, to: at); for i in c.layers.indices where ids.contains(c.layers[i].id) { c.layers[i].groupID = group } }
            }
            reorderFrom = nil; reorderTo = nil
            canvas.setNeedsDisplay()
        }
    }

    private func action(_ title: String, _ off: Bool = false, destructive: Bool = false, _ run: @escaping () -> Void) -> UIMenuElement {
        UIAction(title: title, attributes: off ? .disabled : destructive ? .destructive : []) { _ in run() }
    }
    private func present(_ items: [UIMenuElement], at p: CGPoint) {
        menuActions = items
        Haptic.tap()
        menu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: p))
    }
    func editMenuInteraction(_ i: UIEditMenuInteraction, menuFor c: UIEditMenuConfiguration, suggestedActions: [UIMenuElement]) -> UIMenu? { UIMenu(children: menuActions) }

    private func clipMenu(_ l: Layer) -> [UIMenuElement] {
        let e = editor
        return [action("Split") { e.splitAtPlayhead() }, action("Duplicate") { e.duplicateSelected() }, action("Copy") { e.copyLayers() }, action("Trim Start") { e.trimToPlayhead(start: true) }, action("Trim End") { e.trimToPlayhead(start: false) },
                action("Precompose") { e.precomposeSelected() }, action(l.isLocked ? "Unlock" : "Lock") { e.editSelected("Lock") { $0.isLocked.toggle() } }, action("Delete", destructive: true) { e.deleteSelected() }]
    }
    private func keyMenu() -> [UIMenuElement] {
        let e = editor
        return Property.EaseCommand.allCases.map { c in action(c.title) { e.applyEase(c) } } + [action("Copy") { e.copyKeys() }, action("Reverse") { e.reverseKeys() }, action("Delete", destructive: true) { e.deleteKeys() }]
    }
    private func groupMenu(_ g: LayerGroup) -> [UIMenuElement] {
        let e = editor
        return [action("Rename") { e.text = TextEntry(title: "Group Name", value: g.name) { s in e.editComp("Rename Group") { c in if let i = c.groups.firstIndex(where: { $0.id == g.id }) { c.groups[i].name = s } } } }, action("Ungroup") { e.editComp("Ungroup Layers") { $0.ungroup(g.id) } }]
    }
    private func rulerMenu(_ t: Double) -> [UIMenuElement] {
        let e = editor, c = e.comp, at = min(max(c.snapped(t), 0), c.duration), near = c.markers.first { abs(x($0.time) - x(t)) < 14 }
        var out = [UIMenuElement]()
        if let near { out += [action("Rename Marker") { e.text = TextEntry(title: "Marker", value: near.name) { s in e.editComp("Rename Marker") { c in if let i = c.markers.firstIndex(where: { $0.id == near.id }) { c.markers[i].name = s } } } }, action("Delete Marker", destructive: true) { e.editComp("Delete Marker") { $0.markers.removeAll { $0.id == near.id } } }] }
        else { out.append(action("Add Marker") { e.addMarker(at: at) }) }
        out += [action("Start Work Area") { e.setWorkArea(start: at) }, action("End Work Area") { e.setWorkArea(end: at) }]
        if c.workArea != nil { out.append(action("Clear Work Area") { e.editComp("Clear Work Area") { $0.workArea = nil } }) }
        out.append(action("End Composition Here") { e.editComp("Composition Length") { $0.duration = max(at, $0.frameDuration); if let w = $0.workArea, w.upperBound > $0.duration { $0.workArea = nil } } })
        return out
    }
}
