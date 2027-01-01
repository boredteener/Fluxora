import SwiftUI
import UniformTypeIdentifiers
import FluxoraCore
import FluxoraRender

/// One animatable value: keyframe button, name with its commands, and the control that fits the kind of value.
struct ParamRow: View {
    let editor: EditorModel
    let ref: PropRef
    let layer: Layer
    /// Replaces the title, for groups where the full name would repeat itself.
    var title: String?
    @AppStorage("scaleLinked") private var scaleLinked = true

    private var property: Property { ref.get(layer) ?? Property(0) }

    var body: some View {
        let p = property, value = editor.value(ref, layer)
        HStack(spacing: 0) {
            keyButton(p)
            name(p).frame(width: 104, alignment: .leading)
            control(p, value).frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.trailing, 10).frame(minHeight: 36)
        .background(editor.graphProp == ref.id ? Color.signal.opacity(0.08) : Color.clear)
    }

    // MARK: Keyframes

    private func keyButton(_ p: Property) -> some View {
        let here = editor.keyframe(ref, layer) != nil
        return Button { editor.toggleKey(ref) } label: {
            Image(systemName: here ? "diamond.fill" : "diamond").font(.system(size: 10, weight: .semibold))
                .foregroundStyle(p.hasActiveExpression ? Color.good : p.isAnimated ? Color.key : Color.faint)
                .frame(width: 32, height: 34).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel((here ? "Remove keyframe from " : "Add keyframe to ") + (title ?? ref.title)).accessibilityIdentifier("key.\(ref.title)")
    }

    private func name(_ p: Property) -> some View {
        Menu {
            if let h = ref.help { Text(h) }
            Button("Show in Graph", systemImage: "point.topleft.down.to.point.bottomright.curvepath") { editor.graphProp = ref.id; editor.tab = .graph }
            if p.isAnimated {
                ControlGroup {
                    Button("Previous", systemImage: "chevron.left") { editor.jumpKey(ref, forward: false) }
                    Button("Next", systemImage: "chevron.right") { editor.jumpKey(ref, forward: true) }
                }
                Button("Select All Keyframes", systemImage: "diamond") { editor.selectAllKeys(ref) }
                Button("Remove Animation", systemImage: "trash", role: .destructive) { editor.clearKeys(ref) }
            }
            if ref.defaults != nil { Button("Reset", systemImage: "arrow.uturn.backward") { editor.reset(ref) } }
            if ref.path == nil {
                Button(p.expression == nil ? "Add Expression" : "Edit Expression", systemImage: "function") { editor.expression = ref }
                if !ref.style.isStepped { Button("Pulse on Beats", systemImage: "metronome") { pulse() } }
            }
            if !Clipboard.keys.isEmpty { Button("Paste Keyframes", systemImage: "doc.on.clipboard") { editor.graphProp = ref.id; editor.pasteKeys() } }
        } label: {
            Text(title ?? ref.title).font(.ui).lineLimit(1).minimumScaleFactor(0.75).foregroundStyle(p.hasActiveExpression ? Color.good : p.isAnimated ? Color.key : Color.dim)
                .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading).contentShape(Rectangle())
        }
    }

    private func pulse() {
        let now = editor.value(ref, layer).first ?? 0, guess = ref.id == "transform.scale" ? 12 : max(abs(now) * 0.25, 10)
        Ask.number(from: nil, title: "Pulse on Beats", detail: "How much \(ref.title) rises on every beat marker", value: guess, text: Scrub.text(guess)) { editor.pulseOnBeats(ref, amount: $0, decay: 0.3) }
    }

    // MARK: Controls

    @ViewBuilder private func control(_ p: Property, _ v: [Double]) -> some View {
        let locked = p.hasActiveExpression, title = title ?? ref.title
        if v.isEmpty { EmptyView() } else {
            switch ref.style {
            case .slider(let r, let unit):
                let isBar = r.upperBound - r.lowerBound <= 20_000
                Scrub(name: title, value: v[0], range: r, isBar: isBar, step: ref.style.step, unit: unit, rest: ref.defaults?.first, isLocked: locked) { editor.set(ref, [$0], gesture: $1) }
            case .integer(let r):
                Scrub(name: title, value: v[0], range: r, isBar: r.upperBound - r.lowerBound <= 200, unit: "", isWhole: true, isLocked: locked) { editor.set(ref, [$0], gesture: $1) }
            case .angle:
                HStack(spacing: 6) {
                    Dial(angle: v[0]) { editor.set(ref, [$0], gesture: $1) }.allowsHitTesting(!locked)
                    Scrub(name: title, value: v[0], range: -100_000...100_000, step: 0.5, unit: "°", rest: ref.defaults?.first, isLocked: locked) { editor.set(ref, [$0], gesture: $1) }
                }
            case .fields(let names, let unit):
                HStack(spacing: 4) {
                    ForEach(Array(names.enumerated()), id: \.offset) { i, n in
                        if v.indices.contains(i) { Scrub(name: title, value: v[i], range: -100_000...100_000, step: ref.style.step, unit: names.count > 2 ? "" : unit, prefix: n, rest: ref.defaults.flatMap { $0.indices.contains(i) ? $0[i] : nil }, isLocked: locked) { change(v, i, $0, $1) } }
                    }
                    if isScale {
                        Button { scaleLinked.toggle() } label: { Image(systemName: scaleLinked ? "link" : "personalhotspot.slash").font(.system(size: 11, weight: .medium)).foregroundStyle(scaleLinked ? Color.signal : Color.faint).frame(width: 24, height: 30).contentShape(Rectangle()) }
                            .buttonStyle(.plain).accessibilityLabel("Keep proportions").accessibilityValue(scaleLinked ? "On" : "Off")
                    }
                }
            case .point:
                HStack(spacing: 4) {
                    ForEach(0..<2, id: \.self) { i in Scrub(name: title, value: v[i] * 100, range: -400...500, step: 0.2, unit: "%", prefix: i == 0 ? "X" : "Y", rest: ref.defaults.map { $0[i] * 100 }, isLocked: locked) { n, g in var w = v; w[i] = n / 100; editor.set(ref, w, gesture: g) } }
                }
            case .color:
                ColorField(name: title, value: v) { editor.set(ref, $0, gesture: $1) }.disabled(locked)
            case .toggle:
                Check(isOn: v[0] > 0.5, name: title) { editor.set(ref, [$0 ? 1 : 0]) }
            case .choice(let options):
                ChoiceMenu(options: options.enumerated().map { ($0.offset, $0.element) }, value: Int(v[0].rounded()), name: title) { editor.set(ref, [Double($0)]) }
            case .seed:
                HStack(spacing: 4) {
                    Scrub(name: title, value: v[0], range: 0...9999, step: 1, isWhole: true) { editor.set(ref, [$0], gesture: $1) }
                    Button { editor.set(ref, [Double(Int.random(in: 1...9999))]) } label: { Image(systemName: "dice").font(.system(size: 14)).foregroundStyle(Color.ink).frame(width: 32, height: 30).contentShape(Rectangle()) }.buttonStyle(.plain).accessibilityLabel("New random seed")
                }
            case .curve:
                ToneCurveEditor(points: v, tint: ref.title) { editor.set(ref, $0, gesture: $1) }.frame(height: 150).padding(.vertical, 4)
            case .wheel:
                ColorWheel(value: v, name: title) { editor.set(ref, $0, gesture: $1) }.padding(.vertical, 4)
            case .path:
                PathButton(editor: editor, ref: ref)
            }
        }
    }

    private var isScale: Bool { ref.id == "transform.scale" || ref.id.hasSuffix(".scale") && ref.style == .fields(["X", "Y"], unit: "%") }

    private func change(_ v: [Double], _ i: Int, _ new: Double, _ gesture: String?) {
        var w = v
        if isScale, scaleLinked, abs(v[i]) > 1e-6 { let k = new / v[i]; for d in 0..<min(w.count, 3) { w[d] = v[d] * k } } else if isScale, scaleLinked { for d in w.indices { w[d] = new } }
        w[i] = new
        editor.set(ref, w, gesture: gesture)
    }
}

/// Starts and stops shape editing on the preview.
struct PathButton: View {
    let editor: EditorModel
    let ref: PropRef
    private var target: PathTarget? {
        if ref.id == "text.path" { return .text }
        let parts = ref.id.split(separator: ".")
        guard parts.count == 3, let id = UUID(uuidString: String(parts[1])) else { return nil }
        return parts[0] == "mask" ? .mask(id) : .shape(id)
    }
    var body: some View {
        let on = target != nil && editor.pathTarget == target
        HStack(spacing: 6) {
            if on {
                Button("Smooth") { smooth() }.buttonStyle(.panel).disabled(editor.pickedVertex == nil)
                IconButton("minus.circle", "Delete point", width: 30) { remove() }.disabled(editor.pickedVertex == nil)
                IconButton("pencil.tip", "Pen: tap to add points, drag to curve", isOn: editor.tool == .pen, width: 30) { editor.tool = editor.tool == .pen ? .select : .pen }
            }
            Button(on ? "Done" : "Edit on Preview") {
                if on { editor.pathTarget = nil; editor.tool = .select } else { editor.pathTarget = target; editor.tool = .select }
            }.buttonStyle(.panel)
        }
    }
    private func smooth() {
        guard let i = editor.pickedVertex, var p = editor.editedPath, p.vertices.indices.contains(i) else { return }
        if p.vertices[i].inTangent == .zero && p.vertices[i].outTangent == .zero { p.smoothVertex(i) } else { p.vertices[i].inTangent = .zero; p.vertices[i].outTangent = .zero }
        editor.setPath(p, gesture: nil)
    }
    private func remove() {
        guard let i = editor.pickedVertex else { return }
        editor.changeAllShapes("Delete Point") { p in if p.vertices.indices.contains(i), p.vertices.count > 1 { p.vertices.remove(at: i) } }
        editor.pickedVertex = nil
    }
}

/// Turns by dragging around its centre. Several turns add up.
struct Dial: View {
    let angle: Double
    let set: (Double, String?) -> Void
    @State private var drag: (gesture: String, last: Double, value: Double)?
    var body: some View {
        ZStack {
            Circle().fill(Color.raised).overlay(Circle().strokeBorder(Color.line))
            Capsule().fill(Color.signal).frame(width: 2, height: 11).offset(y: -7).rotationEffect(.degrees(angle))
        }.frame(width: 28, height: 28).contentShape(Circle().inset(by: -6))
            .gesture(DragGesture(minimumDistance: 1).onChanged { g in
                let now = atan2(g.location.x - 14, 14 - g.location.y) * 180 / .pi
                var d = drag ?? ("dial-\(UUID().uuidString)", now, angle)
                var step = now - d.last
                if step > 180 { step -= 360 } else if step < -180 { step += 360 }
                d.last = now; d.value += step
                drag = d
                // Whole degrees, and a stop at every quarter turn.
                let quarter = (d.value / 45).rounded() * 45, v = abs(d.value - quarter) < 3 ? quarter : d.value.rounded()
                if v != angle { if v == quarter { Haptic.snap() }; set(v, d.gesture) }
            }.onEnded { _ in drag = nil })
            .accessibilityHidden(true)
    }
}

/// Color swatch that opens the system picker, with a field for hex codes.
struct ColorField: View {
    let name: String
    let value: [Double]
    let set: ([Double], String?) -> Void
    @State private var gesture = ""
    @State private var last = Date.distantPast

    private var hex: String { String(format: "%02X%02X%02X", part(0), part(1), part(2)) }
    private func part(_ i: Int) -> Int { Int((min(max(value.indices.contains(i) ? value[i] : 0, 0), 1) * 255).rounded()) }

    var body: some View {
        HStack(spacing: 8) {
            Button("#" + hex) {
                Ask.text(title: "Hex Color", value: hex) { s in
                    let d = s.filter(\.isHexDigit)
                    guard d.count == 6 || d.count == 3, let n = UInt32(d.count == 3 ? d.map { "\($0)\($0)" }.joined() : d, radix: 16) else { return }
                    set([Double(n >> 16 & 255) / 255, Double(n >> 8 & 255) / 255, Double(n & 255) / 255, value.count > 3 ? value[3] : 1], nil)
                }
            }.font(.smallNumber).foregroundStyle(Color.ink).buttonStyle(.plain)
            ColorPicker(name, selection: Binding(get: { Color(value) }, set: { c in
                // The picker reports many small changes. Those close together count as one step.
                if Date().timeIntervalSince(last) > 1 { gesture = "color-\(UUID().uuidString)" }
                last = Date()
                set(c.components, gesture)
            }), supportsOpacity: true).labelsHidden().accessibilityLabel(name)
        }.frame(height: 32)
    }
}

/// Free tone curve. Drag points, tap the line to add one, drag a point out to remove it.
struct ToneCurveEditor: View {
    let points: [Double]
    let tint: String
    let set: ([Double], String?) -> Void
    @State private var drag: (index: Int, gesture: String, start: [SIMD2<Double>])?

    private var list: [SIMD2<Double>] { stride(from: 0, to: points.count - 1, by: 2).map { SIMD2(points[$0], points[$0 + 1]) } }
    private var color: Color { tint == "Red" ? Color(Theme.axes[0]) : tint == "Green" ? Color(Theme.axes[1]) : tint == "Blue" ? Color(Theme.axes[2]) : .ink }

    var body: some View {
        GeometryReader { g in
            let s = g.size, pts = list, curve = ToneCurve(points)
            let at: (SIMD2<Double>) -> CGPoint = { p in CGPoint(x: p.x * s.width, y: (1 - p.y) * s.height) }
            Canvas { c, _ in
                var grid = Path()
                for i in 1..<4 { let x = s.width * CGFloat(i) / 4, y = s.height * CGFloat(i) / 4; grid.move(to: CGPoint(x: x, y: 0)); grid.addLine(to: CGPoint(x: x, y: s.height)); grid.move(to: CGPoint(x: 0, y: y)); grid.addLine(to: CGPoint(x: s.width, y: y)) }
                c.stroke(grid, with: .color(.line), lineWidth: 0.7)
                var diagonal = Path(); diagonal.move(to: CGPoint(x: 0, y: s.height)); diagonal.addLine(to: CGPoint(x: s.width, y: 0))
                c.stroke(diagonal, with: .color(.faint), style: StrokeStyle(lineWidth: 0.7, dash: [3, 3]))
                var line = Path()
                for i in 0...90 { let x = Double(i) / 90, p = at(SIMD2(x, curve.value(x))); if i == 0 { line.move(to: p) } else { line.addLine(to: p) } }
                c.stroke(line, with: .color(color), lineWidth: 1.8)
                for p in pts { let q = at(p), r = CGRect(x: q.x - 5, y: q.y - 5, width: 10, height: 10); c.fill(Path(ellipseIn: r), with: .color(.raised)); c.stroke(Path(ellipseIn: r), with: .color(color), lineWidth: 1.8) }
            }
            .background(Color.track).border(Color.line).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                if drag == nil {
                    let near = pts.indices.min { hypot(at(pts[$0]).x - v.startLocation.x, at(pts[$0]).y - v.startLocation.y) < hypot(at(pts[$1]).x - v.startLocation.x, at(pts[$1]).y - v.startLocation.y) }
                    if let i = near, hypot(at(pts[i]).x - v.startLocation.x, at(pts[i]).y - v.startLocation.y) < 30 { drag = (i, "curve-\(UUID().uuidString)", pts) }
                    else if pts.count < 14 {
                        let x = min(max(v.startLocation.x / s.width, 0.01), 0.99), new = (pts + [SIMD2(Double(x), curve.value(Double(x)))]).sorted { $0.x < $1.x }
                        drag = (new.firstIndex { $0.x == Double(x) } ?? 0, "curve-\(UUID().uuidString)", new)
                        Haptic.tap()
                    }
                }
                guard let d = drag else { return }
                var new = d.start
                let first = d.index == 0, last = d.index == new.count - 1, lo = first ? 0 : new[d.index - 1].x + 0.01, hi = last ? 1 : new[d.index + 1].x - 0.01
                var p = new[d.index] + SIMD2(Double(v.translation.width / s.width), -Double(v.translation.height / s.height))
                let out = !first && !last && (p.y < -0.25 || p.y > 1.25)
                p.x = min(max(p.x, lo), max(lo, hi)); p.y = min(max(p.y, 0), 1)
                if out { new.remove(at: d.index) } else { new[d.index] = p }
                set(new.flatMap { [$0.x, $0.y] }, d.gesture)
            }.onEnded { _ in drag = nil })
        }
        .overlay(alignment: .topTrailing) { Button("Reset") { set([0, 0, 1, 1], nil) }.font(.small).foregroundStyle(Color.dim).padding(6) }
        .accessibilityLabel("Tone curve \(tint)")
    }
}

/// Color balance: the wheel shifts red, green and blue against each other, the slider below moves all three.
struct ColorWheel: View {
    let value: [Double]
    let name: String
    let set: ([Double], String?) -> Void
    @State private var drag: (gesture: String, start: CGPoint)?
    private let size: CGFloat = 104, reach = 0.5

    private static let hues = [Color.red, .yellow, .green, .cyan, .blue, Color(red: 1, green: 0, blue: 1), .red]

    /// Red points right, green and blue are a third of a turn away.
    private var spot: CGPoint {
        let x = (2 * value[0] - value[1] - value[2]) / 3, y = (value[1] - value[2]) / 3.0.squareRoot(), k = Double(size / 2) / reach
        return CGPoint(x: x * k, y: -y * k)
    }

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                Circle().fill(AngularGradient(colors: Self.hues.reversed(), center: .center)).opacity(0.5)
                Circle().fill(RadialGradient(colors: [Color.raised, Color.raised.opacity(0.1)], center: .center, startRadius: 0, endRadius: size / 2))
                Circle().strokeBorder(Color.line)
                Color.faint.frame(width: 1, height: size); Color.faint.frame(width: size, height: 1)
                Circle().fill(Color.ink).overlay(Circle().strokeBorder(Color.raised, lineWidth: 2)).frame(width: 14, height: 14).offset(x: spot.x, y: spot.y)
            }.frame(width: size, height: size).contentShape(Circle())
                .gesture(DragGesture(minimumDistance: 1).onChanged { g in
                    let d = drag ?? ("wheel-\(UUID().uuidString)", spot)
                    drag = d
                    // The point moves half as far as the finger, which makes small corrections easy.
                    var x = Double(d.start.x + g.translation.width * 0.5), y = -Double(d.start.y + g.translation.height * 0.5)
                    let r = Double(size / 2), length = hypot(x, y)
                    if length > r { x *= r / length; y *= r / length }
                    x *= reach / r; y *= reach / r
                    let half = 3.0.squareRoot() / 2
                    set([x, -x / 2 + y * half, -x / 2 - y * half, value[3]], d.gesture)
                }.onEnded { _ in drag = nil })
                .onTapGesture(count: 2) { set([0, 0, 0, 0], nil) }
                .accessibilityLabel(name)
            Scrub(name: name, value: value[3] * 100, range: -100...100, isBar: true, step: 0.5, prefix: "Level", rest: 0) { set([value[0], value[1], value[2], $0 / 100], $1) }.frame(maxWidth: 180)
        }.frame(maxWidth: .infinity)
    }
}

/// Inputs of an effect that are not numbers: another layer, or an imported lookup table.
struct LinkRow: View {
    let editor: EditorModel
    let effect: EffectInstance
    let param: ParamSpec
    let layer: Layer
    @State private var picks = false

    var body: some View {
        Row(param.name, help: param.help) {
            if param.kind == .layer {
                let others = editor.comp.layers.filter { $0.id != layer.id && !$0.content.isCameraOrLight }
                ChoiceMenu(options: [(UUID?.none, "None")] + others.map { (Optional($0.id), $0.name) }, value: effect.layerRefs[param.id], name: param.name) { v in editor.editEffect(effect.id, param.name) { $0.layerRefs[param.id] = v } }
            } else {
                let files = editor.project.assets.filter { $0.kind == .lut }
                if !files.isEmpty { ChoiceMenu(options: [(UUID?.none, "None")] + files.map { (Optional($0.id), $0.name) }, value: effect.assetRefs[param.id], name: param.name) { v in editor.editEffect(effect.id, param.name) { $0.assetRefs[param.id] = v } } }
                Button("Import") { picks = true }.buttonStyle(.panel)
                    .fileImporter(isPresented: $picks, allowedContentTypes: [UTType(filenameExtension: "cube") ?? .data]) { r in
                        guard case .success(let url) = r else { return }
                        editor.importFiles([(url, url.deletingPathExtension().lastPathComponent)], place: false) { made in if let a = made.first { editor.editEffect(effect.id, "Choose LUT") { $0.assetRefs[param.id] = a.id } } }
                    }
            }
        }.padding(.leading, 20)
    }
}

/// Code that drives a value.
struct ExpressionSheet: View {
    let editor: EditorModel
    let ref: PropRef
    @State private var code = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                TextEditor(text: $code).font(.system(size: 14, design: .monospaced)).autocorrectionDisabled().textInputAutocapitalization(.never).scrollContentBackground(.hidden).background(Color.track).border(Color.line).frame(minHeight: 130)
                    .accessibilityIdentifier("expressionField")
                if let e = error { Label(e, systemImage: "exclamationmark.triangle").font(.small).foregroundStyle(Color.warn) }
                else if !code.isEmpty { Text("Now: " + result).font(.smallNumber).foregroundStyle(Color.good) }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) { ForEach(ExpressionEngine.examples, id: \.name) { e in Button(e.name) { code = e.code }.buttonStyle(.panel) } }
                }
                Text("The result replaces the keyframed value. Use value for the current value, time in seconds, wiggle, loopOut, linear, ease, random and noise, thisComp.layer(\"Name\").position for other layers, and thisLayer.audioLevel for sound.").font(.small).foregroundStyle(Color.dim)
                Spacer(minLength: 0)
            }.padding(14).background(Color.panel)
                .navigationTitle("\(ref.title) Expression").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { Button("Apply") { editor.setExpression(ref, code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : code); dismiss() } }
                }
        }
        .presentationDetents([.medium, .large])
        .onAppear { code = editor.primary.flatMap { ref.get($0)?.expression } ?? "" }
    }

    /// Runs the code on a copy, so mistakes show up before they reach the project.
    private var trial: (value: [Double], error: String?) {
        guard !code.isEmpty, let l = editor.primary, var p = ref.get(l) else { return ([], nil) }
        p.expression = code; p.isExpressionEnabled = true
        let v = editor.evaluator.value(p, l, at: editor.time)
        return (v, editor.expressionError(code))
    }
    private var error: String? { trial.error }
    private var result: String { trial.value.map { Scrub.text($0) }.joined(separator: ", ") }
}
