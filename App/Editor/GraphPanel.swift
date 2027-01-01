import SwiftUI
import FluxoraCore
import FluxoraRender

/// Short explanation in an otherwise empty panel.
struct Hint: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.ui).foregroundStyle(Color.dim).multilineTextAlignment(.center)
            .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The graph editor: the property on show, its curves, and the tools that shape them.
struct GraphPanel: View {
    let editor: EditorModel
    @AppStorage("graphSpeed") private var showsSpeed = false
    @AppStorage("graphNumbers") private var showsNumbers = false
    @AppStorage("scaleLinked") private var linked = true
    @State private var hidden: Set<Int> = []
    @State private var fit = 0
    @State private var showsCurves = false

    var body: some View {
        VStack(spacing: 0) {
            if let l = editor.primary {
                let ref = editor.graphRef
                header(l, ref)
                Divide()
                if let ref, let p = ref.get(l) {
                    GraphCanvas(editor: editor, stamp: stamp).overlay {
                        if p.keyframes.isEmpty && !p.hasActiveExpression {
                            Text("Double tap the line, or use the diamond below, to add a keyframe.").font(.small).foregroundStyle(Color.dim).padding(.top, 60).allowsHitTesting(false)
                        }
                    }
                    if showsNumbers { Divide(); KeyNumbers(editor: editor, ref: ref, layer: l, axis: axis(ref)) }
                    Divide()
                    tools(ref, p, l)
                } else { Hint("Nothing on this layer is animated yet. Choose a property above, or tap a diamond in the Layer or Effects panel.") }
            } else { Hint("Select a layer to see its curves.") }
        }
        .background(Color.panel)
        .onAppear { choose() }
        .onChange(of: editor.primaryID) { choose() }
        .onChange(of: editor.graphProp) { hidden = []; choose() }
        .sheet(isPresented: $showsCurves) { CurveLibrary(editor: editor).presentationDetents([.medium, .large]) }
    }

    private var stamp: GraphStamp {
        GraphStamp(revision: editor.revision, comp: editor.compID, layer: editor.primaryID, prop: editor.graphProp, keys: editor.keys, time: editor.time, isPlaying: editor.isPlaying,
                   showsSpeed: showsSpeed, hidden: hidden, linked: linked, fit: fit)
    }

    private func choose() {
        guard let l = editor.primary, editor.graphRef == nil else { return }
        if let r = PropIndex.animated(l).first?.refs.first { editor.graphProp = r.id }
    }

    private func axis(_ ref: PropRef) -> Int { (0..<max(ref.style.axes.count, 1)).first { !hidden.contains($0) } ?? 0 }

    // MARK: Header

    private func header(_ l: Layer, _ ref: PropRef?) -> some View {
        HStack(spacing: 4) {
            propertyMenu(l, ref)
            Spacer(minLength: 2)
            if let ref, let p = ref.get(l) {
                if ref.style.axes.count > 1, !p.sharesSpeed, !(linked && ref.id == "transform.scale") { chips(ref) }
                if !p.sharesSpeed { mode("Value", false); mode("Speed", true) } else { Text("Speed along path").font(.small).foregroundStyle(Color.dim).padding(.trailing, 8) }
            }
        }.padding(.leading, 8).padding(.trailing, 4).frame(height: 36)
    }

    private func propertyMenu(_ l: Layer, _ ref: PropRef?) -> some View {
        Menu {
            ForEach(PropIndex.animated(l)) { g in
                Section(g.title) { ForEach(g.refs) { r in Button(r.title) { editor.graphProp = r.id } } }
            }
            Menu("All Properties") {
                ForEach(PropIndex.groups(l)) { g in Menu(g.title) { ForEach(g.refs) { r in Button(r.title) { editor.graphProp = r.id } } } }
            }
        } label: {
            HStack(spacing: 5) {
                Text(ref?.title ?? "Choose a property").font(.uiBold).foregroundStyle(Color.ink).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold)).foregroundStyle(Color.dim)
            }.frame(height: 34).contentShape(Rectangle())
        }.accessibilityLabel("Property").accessibilityValue(ref?.title ?? "None").accessibilityIdentifier("graphProperty")
    }

    private func chips(_ ref: PropRef) -> some View {
        ForEach(Array(ref.style.axes.enumerated()), id: \.offset) { i, name in
            let seen = !hidden.contains(i)
            Button { if seen { hidden.insert(i) } else { hidden.remove(i) } } label: {
                Text(String(name.prefix(1))).font(.tiny).foregroundStyle(seen ? Color(Theme.axes[i % 4]) : Color.faint)
                    .frame(width: 22, height: 22).overlay(Rectangle().strokeBorder(seen ? Color(Theme.axes[i % 4]) : Color.line)).frame(width: 27, height: 34).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("\(name) curve").accessibilityValue(seen ? "Shown" : "Hidden")
        }
    }

    private func mode(_ title: String, _ speed: Bool) -> some View {
        Button { showsSpeed = speed } label: {
            Text(title).font(showsSpeed == speed ? .uiBold : .ui).foregroundStyle(showsSpeed == speed ? Color.ink : Color.dim).padding(.horizontal, 6).frame(height: 36)
                .overlay(alignment: .bottom) { if showsSpeed == speed { Color.signal.frame(height: 2) } }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("graphMode.\(title)").accessibilityAddTraits(showsSpeed == speed ? .isSelected : [])
    }

    // MARK: Tools

    private func tools(_ ref: PropRef, _ p: Property, _ l: Layer) -> some View {
        HStack(spacing: 0) {
            let here = editor.keyframe(ref, l) != nil
            IconButton("chevron.left", "Previous keyframe", size: 12, width: 28) { editor.jumpKey(ref, forward: false) }
            IconButton(here ? "diamond.fill" : "diamond", here ? "Remove keyframe" : "Add keyframe", isOn: here, size: 13, width: 32) { editor.toggleKey(ref) }
            IconButton("chevron.right", "Next keyframe", size: 12, width: 28) { editor.jumpKey(ref, forward: true) }
            Divide(vertical: true).frame(height: 22)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(Property.EaseCommand.allCases, id: \.self) { e in EaseButton(command: e) { ease(e, ref, l) } }
                    Divide(vertical: true).frame(height: 22)
                    Button { showsCurves = true } label: { Text("Curves").font(.ui).foregroundStyle(Color.ink).padding(.horizontal, 10).frame(height: 38).contentShape(Rectangle()) }.buttonStyle(.plain).accessibilityIdentifier("curves")
                    IconButton("arrow.up.left.and.arrow.down.right", "Fit the curve to the panel", size: 12, width: 34) { fit += 1 }
                    IconButton("number", "Exact values of the selected keyframe", isOn: showsNumbers, size: 13, width: 34) { showsNumbers.toggle() }
                }
            }
            Divide(vertical: true).frame(height: 22)
            more(ref, p, l)
        }.frame(height: 40).disabled(ref.style.isStepped && p.keyframes.isEmpty && p.hasActiveExpression)
    }

    /// Eases the selected keyframes. Without a selection the span under the playhead is eased.
    private func ease(_ e: Property.EaseCommand, _ ref: PropRef, _ l: Layer) {
        if !editor.keys.isEmpty { editor.applyEase(e); return }
        let ids = editor.graphKeys(ref, l)
        guard !ids.isEmpty else { editor.say("Add at least two keyframes first."); return }
        editor.editProperty(ref, e.title) { $0.apply(e, to: ids) }
    }

    private func more(_ ref: PropRef, _ p: Property, _ l: Layer) -> some View {
        Menu {
            Section("Curve") {
                Button("Copy Curve", systemImage: "doc.on.doc") { editor.copyCurve() }
                Button("Paste Curve", systemImage: "doc.on.clipboard") { editor.pasteCurve() }.disabled(Clipboard.curve == nil)
                Button("Save as Preset", systemImage: "square.and.arrow.down") { Ask.text(title: "Save Curve", value: "My Curve", button: "Save") { editor.saveCurve($0) } }
            }
            Section("Keyframes") {
                Button("Select All") { editor.selectAllKeys(ref) }
                Button("Copy") { editor.copyKeys() }.disabled(editor.keys.isEmpty)
                Button("Paste at Playhead") { editor.pasteKeys() }.disabled(Clipboard.keys.isEmpty)
                Button("Reverse") { editor.reverseKeys() }.disabled(editor.keys.count < 2)
                Button("Stretch in Time") { Ask.number(from: nil, title: "Stretch Keyframes", detail: "100 % keeps the timing, 200 % makes it twice as long", value: 100, text: "100") { if $0 > 0 { editor.stretchKeys(by: $0 / 100) } } }.disabled(editor.keys.count < 2)
                Button("Delete", role: .destructive) { editor.deleteKeys() }.disabled(editor.keys.isEmpty)
            }
            Section("Outside the keyframes") {
                outside("Before the first", p.before) { v in editor.editProperty(ref, "Before First Keyframe") { $0.before = v } }
                outside("After the last", p.after) { v in editor.editProperty(ref, "After Last Keyframe") { $0.after = v } }
            }
            if ref.id.hasPrefix("transform.position") { positionMenu(ref, p, l) }
            if ref.path == nil {
                Section("Expression") {
                    Button(p.expression == nil ? "Add Expression" : "Edit Expression") { editor.expression = ref }
                    if p.hasActiveExpression { Button("Convert to Keyframes") { editor.bakeExpression(ref) } }
                }
            }
        } label: { Image(systemName: "ellipsis").font(.system(size: 15, weight: .medium)).foregroundStyle(Color.ink).frame(width: 40, height: 38).contentShape(Rectangle()) }
            .accessibilityLabel("More graph commands").accessibilityIdentifier("graphMore")
    }

    private func outside(_ title: String, _ value: Extrapolation, set: @escaping (Extrapolation) -> Void) -> some View {
        Picker(title, selection: Binding(get: { value }, set: { set($0) })) { ForEach(Extrapolation.allCases, id: \.self) { Text($0.title).tag($0) } }.pickerStyle(.menu)
    }

    @ViewBuilder private func positionMenu(_ ref: PropRef, _ p: Property, _ l: Layer) -> some View {
        Section("Position") {
            let separate = l.transform.separatesPosition
            Toggle("Separate Curves per Axis", isOn: Binding(get: { separate }, set: { on in editor.separatePosition(on) }))
            if !separate { Toggle("Curved Motion Path", isOn: Binding(get: { p.usesMotionPath }, set: { on in editor.editProperty(ref, "Curved Motion Path") { $0.usesMotionPath = on } })) }
        }
    }
}

/// Time, value and velocity of one keyframe as numbers.
private struct KeyNumbers: View {
    let editor: EditorModel
    let ref: PropRef
    let layer: Layer
    let axis: Int

    var body: some View {
        let ids = editor.selectedKeys(ref.id, layer.id)
        if let p = ref.get(layer), ids.count == 1, let i = p.keyframes.firstIndex(where: { ids.contains($0.id) }) {
            VStack(spacing: 4) { place(p, i); velocity(p, i) }.padding(.horizontal, 8).padding(.vertical, 5)
        } else {
            Text(ids.isEmpty ? "Tap a keyframe to see its numbers." : "\(ids.count) keyframes selected. Select one to see its numbers.").font(.small).foregroundStyle(Color.dim).frame(maxWidth: .infinity).frame(height: 34)
        }
    }

    private var factor: Double { ref.style == .point ? 100 : 1 }

    private func place(_ p: Property, _ i: Int) -> some View {
        let k = p.keyframes[i], names = ref.style.axes, frame = editor.comp.frameDuration
        let low: Double = i > 0 ? p.keyframes[i - 1].time + frame : -3600, high: Double = i + 1 < p.keyframes.count ? p.keyframes[i + 1].time - frame : 36000
        return HStack(spacing: 4) {
            Scrub(name: "Keyframe Time", value: k.time + layer.startTime, range: (min(low, k.time) + layer.startTime)...(max(high, k.time) + layer.startTime), step: frame, unit: "s", prefix: "Time") { v, g in
                change("Move Keyframe", g) { $0.moveKeyframes([k.id], by: v - layer.startTime - k.time) }
            }
            if ref.style != .path {
                ForEach(Array(names.enumerated()), id: \.offset) { d, n in
                    if k.value.indices.contains(d) {
                        Scrub(name: "Keyframe Value", value: k.value[d] * factor, range: -1_000_000...1_000_000, step: ref.style.step * factor, unit: names.count > 2 ? "" : ref.style.unit, prefix: names.count > 1 ? String(n.prefix(1)) : "Value") { v, g in
                            change("Change Keyframe", g) { $0.updateKeyframe(k.id) { $0.value[d] = v / factor } }
                        }
                    }
                }
            }
        }
    }

    private func velocity(_ p: Property, _ i: Int) -> some View {
        let k = p.keyframes[i], d = min(axis, k.value.count - 1)
        let before = i > 0 ? p.graphSegment(i - 1, dimension: d)?.incomingEase : nil, after = p.graphSegment(i, dimension: d)?.outgoingEase
        return HStack(spacing: 4) {
            side("In", before, k.id, .incoming, d)
            side("Out", after, k.id, .outgoing, d)
            IconButton(k.isContinuous ? "link" : "personalhotspot.slash", "Keep both handles in one line", isOn: k.isContinuous, size: 12, width: 28) {
                change("Link Handles", nil) { q in
                    q.updateKeyframe(k.id) { q in
                        q.isContinuous.toggle()
                        // Linking starts from the speed of the outgoing side, so the curve has no corner from now on.
                        if q.isContinuous { for n in q.easeIn.indices where q.easeOut.indices.contains(n) { q.easeIn[n].speed = q.easeOut[n].speed } }
                    }
                }
            }.frame(height: 30)
        }
    }

    @ViewBuilder private func side(_ title: String, _ e: Ease?, _ id: UUID, _ s: KeySide, _ d: Int) -> some View {
        if let e {
            Scrub(name: "\(title) Speed", value: e.speed * factor, range: -1_000_000...1_000_000, step: max(ref.style.step * factor * 2, 0.01), prefix: title, rest: 0) { v, g in
                change("Keyframe Velocity", g) { $0.setEase(id, side: s, dimension: d, Ease(speed: v / factor, influence: e.influence)) }
            }
            Scrub(name: "\(title) Influence", value: e.influence * 100, range: 0.1...100, isBar: true, step: 0.5, unit: "%") { v, g in
                change("Keyframe Influence", g) { $0.setEase(id, side: s, dimension: d, Ease(speed: e.speed, influence: v / 100)) }
            }
        } else { Text(title == "In" ? "No curve before" : "No curve after").font(.small).foregroundStyle(Color.faint).frame(maxWidth: .infinity, minHeight: 30) }
    }

    private func change(_ name: String, _ gesture: String?, _ body: (inout Property) -> Void) { editor.editProperty(ref, name, gesture: gesture, body) }
}

/// A drawn curve inside a button, so each ease can be told apart at a glance.
struct EaseButton: View {
    let command: Property.EaseCommand
    let action: () -> Void
    @State private var showsName = false
    var body: some View {
        Button(action: action) {
            EaseShape(command: command).stroke(Color.ink, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round)).frame(width: 18, height: 15)
                .frame(width: 36, height: 38).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(command.title).accessibilityIdentifier("ease.\(command.rawValue)")
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.45).onEnded { _ in showsName = true })
            .popover(isPresented: $showsName) { Text(command.title).font(.ui).padding(10).presentationCompactAdaptation(.popover) }
    }
}

private struct EaseShape: Shape {
    let command: Property.EaseCommand
    func path(in r: CGRect) -> Path {
        var p = Path()
        let a = CGPoint(x: r.minX, y: r.maxY), b = CGPoint(x: r.maxX, y: r.minY)
        p.move(to: a)
        switch command {
        case .linear: p.addLine(to: b)
        case .easyEase: p.addCurve(to: b, control1: CGPoint(x: r.midX + 1, y: r.maxY), control2: CGPoint(x: r.midX - 1, y: r.minY))
        case .easyEaseIn: p.addQuadCurve(to: b, control: CGPoint(x: r.minX + r.width * 0.3, y: r.minY))
        case .easyEaseOut: p.addQuadCurve(to: b, control: CGPoint(x: r.minX + r.width * 0.7, y: r.maxY))
        case .hold: p.addLine(to: CGPoint(x: r.midX + 2, y: r.maxY)); p.addLine(to: CGPoint(x: r.midX + 2, y: r.minY)); p.addLine(to: b)
        case .smooth:
            p.addCurve(to: CGPoint(x: r.midX, y: r.minY + 1), control1: CGPoint(x: r.minX + 4, y: r.minY + 2), control2: CGPoint(x: r.midX - 4, y: r.minY + 1))
            p.addCurve(to: CGPoint(x: r.maxX, y: r.maxY - 2), control1: CGPoint(x: r.midX + 4, y: r.minY + 1), control2: CGPoint(x: r.maxX - 4, y: r.maxY - 2))
        }
        return p
    }
}

/// Small drawing of a curve, with its start and target marked so overshoot is easy to see.
struct CurveThumb: View {
    let curve: GraphCurve
    var body: some View {
        Canvas { c, s in
            let low = -0.3, high = 1.4
            let at: (Double, Double) -> CGPoint = { x, y in CGPoint(x: 5 + x * (s.width - 10), y: s.height * (high - y) / (high - low)) }
            var rest = Path()
            for y in [0.0, 1.0] { rest.move(to: at(0, y)); rest.addLine(to: at(1, y)) }
            c.stroke(rest, with: .color(.line), lineWidth: 1)
            var line = Path()
            line.move(to: at(0, curve.value(at: 0)))
            for i in 1...56 { let x = Double(i) / 56; line.addLine(to: at(x, curve.value(at: x))) }
            c.stroke(line, with: .color(.key), style: StrokeStyle(lineWidth: 1.8, lineJoin: .round))
        }.frame(height: 54).background(Color.track)
    }
}

/// Ready-made, generated and saved curves.
private struct CurveLibrary: View {
    let editor: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var amount = 18.0
    @State private var swings = 2.0
    @State private var damping = 55.0
    @State private var bounces = 3.0
    @State private var spring = 50.0
    private let columns = [GridItem(.adaptive(minimum: 96), spacing: 8)]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    Section2("Curves", id: "curves.builtIn") {
                        LazyVGrid(columns: columns, spacing: 8) {
                            ForEach(GraphCurve.builtIn, id: \.name) { c in tile(c.name, c.curve) }
                        }.padding(.horizontal, 12)
                    }
                    Section2("Overshoot", id: "curves.overshoot") {
                        generator(.overshoot(amount: amount / 100, oscillations: Int(swings), damping: damping / 100), "Overshoot") {
                            Row("Amount") { Scrub(name: "Overshoot Amount", value: amount, range: 1...100, isBar: true, step: 0.5, unit: "%") { v, _ in amount = v } }
                            Row("Swings") { Scrub(name: "Swings", value: swings, range: 1...8, isBar: true, isWhole: true) { v, _ in swings = v } }
                            Row("Damping", help: "How much smaller each swing is than the one before.") { Scrub(name: "Damping", value: damping, range: 5...95, isBar: true, unit: "%") { v, _ in damping = v } }
                        }
                    }
                    Section2("Bounce", id: "curves.bounce") {
                        generator(.bounce(count: Int(bounces), restitution: spring / 100), "Bounce") {
                            Row("Bounces") { Scrub(name: "Bounces", value: bounces, range: 1...8, isBar: true, isWhole: true) { v, _ in bounces = v } }
                            Row("Springiness") { Scrub(name: "Springiness", value: spring, range: 10...90, isBar: true, unit: "%") { v, _ in spring = v } }
                        }
                    }
                    Section2("Saved", id: "curves.saved") { saved }
                }
            }
            .background(Color.panel).navigationTitle("Curves").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func tile(_ name: String, _ curve: GraphCurve) -> some View {
        Button { editor.apply(curve: curve, name: name); dismiss() } label: {
            VStack(spacing: 3) { CurveThumb(curve: curve); Text(name).font(.small).foregroundStyle(Color.ink).lineLimit(1) }
        }.buttonStyle(.plain).accessibilityLabel(name).accessibilityIdentifier("curve.\(name)")
    }

    private func generator<Controls: View>(_ curve: GraphCurve, _ name: String, @ViewBuilder controls: () -> Controls) -> some View {
        VStack(spacing: 2) {
            CurveThumb(curve: curve).padding(.horizontal, 12)
            controls()
            HStack { Spacer(); Button("Apply \(name)") { editor.apply(curve: curve, name: name); dismiss() }.buttonStyle(.primaryPanel) }.padding(.horizontal, 12).padding(.top, 4)
        }
    }

    @ViewBuilder private var saved: some View {
        let mine = editor.app.presetList.filter { $0.kind == .curve && $0.curve != nil }
        if mine.isEmpty { Text("Save the curve of selected keyframes from the … menu of the graph.").font(.small).foregroundStyle(Color.dim).padding(12) }
        LazyVGrid(columns: columns, spacing: 8) {
            ForEach(mine) { p in
                tile(p.name, p.curve ?? GraphCurve(points: [])).contextMenu { Button("Delete", systemImage: "trash", role: .destructive) { editor.app.deletePreset(p.id) } }
            }
        }.padding(.horizontal, 12)
    }
}

extension EditorModel {
    /// Gives each axis of the position its own keyframes, or joins them again.
    func separatePosition(_ on: Bool) {
        let t = time
        editSelected(on ? "Separate Axes" : "Join Axes") { l in l.transform.setSeparatesPosition(on, at: l.localTime(t)) }
        graphProp = on ? "transform.positionX" : "transform.position"
        keys = []
    }

    /// Writes what an expression produces as keyframes, one per frame, and switches the expression off.
    func bakeExpression(_ ref: PropRef) {
        guard let l = primary, let p = ref.get(l), p.hasActiveExpression else { return }
        let c = comp, e = evaluator, first = c.frame(at: max(l.inPoint, 0)), last = min(c.frame(at: l.outPoint - c.frameDuration / 2), c.frameCount - 1)
        guard last > first else { return }
        var frames: [Keyframe] = []
        for i in first...last {
            let t = c.time(ofFrame: i), v = e.value(p, l, at: t)
            // Frames on a straight line between their neighbours are left out.
            if frames.count > 1 {
                let a = frames[frames.count - 2], b = frames[frames.count - 1], now = l.localTime(t), k = (b.time - a.time) / (now - a.time)
                let straight = zip(zip(a.value, v), b.value).allSatisfy { abs($0.0.0 + ($0.0.1 - $0.0.0) * k - $0.1) < 1e-4 }
                if straight { frames.removeLast() }
            }
            frames.append(Keyframe(time: l.localTime(t), value: v, incoming: .linear, outgoing: .linear))
        }
        editProperty(ref, "Convert Expression to Keyframes") { p in
            p.replaceKeyframes(frames)
            p.isExpressionEnabled = false
        }
        say("\(frames.count) keyframes written")
    }
}
