import SwiftUI
import FluxoraCore
import FluxoraRender

/// Speed, reverse, freeze and how missing frames are made.
struct TimePanel: View {
    let editor: EditorModel
    @State private var showsPresets = false

    var body: some View {
        if let l = editor.primary, l.content.canRetime {
            ScrollView {
                LazyVStack(spacing: 0) {
                    modes(l)
                    Divide()
                    speed(l)
                    if hasPicture(l) { frames(l); quality(l) }
                    if l.hasSound { sound(l) }
                }.padding(.bottom, 24)
            }.id(l.id).accessibilityIdentifier("timePanel")
                .sheet(isPresented: $showsPresets) { PresetSheet(editor: editor, kinds: [.velocity]) }
        } else { Hint(editor.primary == nil ? "Select a clip to change its speed." : "Speed changes work on video, sound and compositions.") }
    }

    private func hasPicture(_ l: Layer) -> Bool { if case .audio = l.content { return false }; return true }
    private func change(_ name: String, _ gesture: String? = nil, _ body: (inout Retime) -> Void) { editor.editSelected(name, gesture: gesture) { if $0.content.canRetime { body(&$0.retime) } } }

    // MARK: Speed

    private func modes(_ l: Layer) -> some View {
        HStack(spacing: 0) {
            TabStrip(options: RetimeMode.allCases.map { ($0, $0.title) }, value: Binding(get: { l.retime.mode }, set: { editor.setRetimeMode($0) })).accessibilityIdentifier("retimeMode")
            Button("Presets") { showsPresets = true }.buttonStyle(.panel).padding(.trailing, 8)
        }
    }

    @ViewBuilder private func speed(_ l: Layer) -> some View {
        switch l.retime.mode {
        case .off:
            quick(l)
            Text("Velocity changes speed with a curve. Time Remap picks the exact source frame for every moment.").font(.small).foregroundStyle(Color.dim).padding(.horizontal, 12).padding(.bottom, 10).frame(maxWidth: .infinity, alignment: .leading)
            Divide()
        case .speed:
            quick(l)
            ParamList(editor: editor, refs: PropIndex.velocity(l), layer: l)
            shapes(l)
            tools(l)
            Divide()
        case .timeRemap:
            ParamList(editor: editor, refs: PropIndex.velocity(l), layer: l)
            tools(l)
            Divide()
        }
    }

    private func quick(_ l: Layer) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach([(25.0, "25%"), (50, "50%"), (100, "100%"), (200, "200%"), (400, "400%"), (-100, "Reverse")], id: \.0) { v, title in
                    Button(title) { editor.setSpeed(v) }.buttonStyle(.panel).accessibilityIdentifier("speed.\(title)")
                }
            }.padding(.horizontal, 12).padding(.vertical, 8)
        }
    }

    private func shapes(_ l: Layer) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Retime.VelocityShape.allCases, id: \.self) { s in
                    Button { editor.applyVelocity(s) } label: {
                        VStack(spacing: 3) { VelocityThumb(shape: s).frame(width: 92, height: 46); Text(s.title).font(.tiny).foregroundStyle(Color.ink).lineLimit(1).minimumScaleFactor(0.7).frame(width: 92) }.contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel(s.title).accessibilityIdentifier("velocity.\(s)")
                }
            }.padding(.horizontal, 12).padding(.vertical, 6)
        }
    }

    private func tools(_ l: Layer) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Button("Open Graph") { editor.graphProp = l.retime.mode == .speed ? "retime.speed" : "retime.remap"; editor.tab = .graph }.buttonStyle(.panel).accessibilityIdentifier("openVelocityGraph")
                Button("Freeze Here") { Ask.number(from: nil, title: "Freeze Frame", detail: "Seconds to hold this frame", value: 1, text: "1") { if $0 > 0 { editor.freezeFrame(for: $0) } } }.buttonStyle(.panel)
                Button("Fit Length to Clip") { editor.setLayerSpan(toUseAll: true) }.buttonStyle(.panel)
                Button("Save Preset") { Ask.text(title: "Save Velocity Preset", value: "My Velocity", button: "Save") { editor.savePreset(.velocity, name: $0) } }.buttonStyle(.panel)
            }.padding(.horizontal, 12).padding(.vertical, 8)
        }
    }

    // MARK: Frames

    private func frames(_ l: Layer) -> some View {
        Section2("FlowMotion", id: "flow") {
            Row("New frames", help: "How frames between the real ones are made when a clip is slowed down or its frame rate differs from the composition.") {
                ChoiceMenu(options: FrameInterpolation.allCases.filter { $0 != .systemML || SystemInterpolation.isAvailable || l.retime.interpolation == .systemML }.map { ($0, $0.title) }, value: l.retime.interpolation, name: "New frames") { v in change("Frame Interpolation") { $0.interpolation = v } }
            }
            Text(l.retime.interpolation.explanation).font(.small).foregroundStyle(Color.dim).padding(.horizontal, 12).padding(.bottom, 4).frame(maxWidth: .infinity, alignment: .leading)
            if case .video = l.content { ParamList(editor: editor, refs: [PropRef("retime.blur", "Motion Blur", .slider(0...720, unit: "°"), \.retime.footageBlur, help: "Blurs moving parts of the footage along their own path. 180° looks like a film camera.", defaults: [0])], layer: l) }
        }
    }

    private var usesFlow: (FrameInterpolation) -> Bool { { $0 == .flow || $0 == .neuralFlow || $0 == .systemML } }

    @ViewBuilder private func quality(_ l: Layer) -> some View {
        let f = l.retime.flow, blurred = l.retime.footageBlur.isAnimated || l.retime.footageBlur.base[0] > 0
        if usesFlow(l.retime.interpolation) || blurred {
            Section2("Motion Quality", id: "flow.quality", open: false) {
                Row("Quality") { ChoiceMenu(options: [(0, "Draft"), (1, "Standard"), (2, "High"), (3, "Best")], value: f.quality, name: "Motion quality") { v in change("Motion Quality") { $0.flow.quality = v } } }
                Row("Smoothness", help: "Higher values keep neighbouring areas moving together. Lower values follow small, separate movements.") { Scrub(name: "Smoothness", value: f.smoothness, range: 0...100, isBar: true, step: 0.5, unit: "%", rest: 50) { v, g in change("Motion Smoothness", g) { $0.flow.smoothness = v } }.frame(width: 170) }
                Row("Artifact reduction", help: "Shows real pixels instead of stretched ones where the motion is uncertain.") { Scrub(name: "Artifact Reduction", value: f.artifactReduction, range: 0...100, isBar: true, step: 0.5, unit: "%", rest: 50) { v, g in change("Artifact Reduction", g) { $0.flow.artifactReduction = v } }.frame(width: 170) }
                Row("Find scene cuts", help: "Frames are never mixed across a cut inside the clip.") { Check(isOn: f.detectsSceneCuts, name: "Find scene cuts") { v in change("Scene Cuts") { $0.flow.detectsSceneCuts = v } } }
                if f.detectsSceneCuts { Row("Cut sensitivity") { Scrub(name: "Cut Sensitivity", value: 100 - f.sceneCutThreshold, range: 0...100, isBar: true, step: 0.5, unit: "%", rest: 60) { v, g in change("Cut Sensitivity", g) { $0.flow.sceneCutThreshold = 100 - v } }.frame(width: 170) } }
                Row("Keep person in front", help: "Finds the person in the picture and keeps them on top where motion overlaps the background.") { Check(isOn: f.prioritizesSubject, name: "Keep person in front") { v in change("Keep Person in Front") { $0.flow.prioritizesSubject = v } } }
                Row("Skip repeated frames", help: "Ignores doubled frames, such as 24 fps footage saved at 60 fps.") { Check(isOn: f.skipsDuplicateFrames, name: "Skip repeated frames") { v in change("Skip Repeated Frames") { $0.flow.skipsDuplicateFrames = v } } }
            }
        }
    }

    private func sound(_ l: Layer) -> some View {
        Row("Keep voice pitch", help: "When off, sound gets deeper in slow motion and higher when fast.") { Check(isOn: l.retime.preservesPitch, name: "Keep pitch") { v in change("Keep Pitch") { $0.preservesPitch = v } } }.padding(.vertical, 4)
    }
}

/// The speed curve of a ready-made velocity shape, with a line where the picture stands still.
private struct VelocityThumb: View {
    let shape: Retime.VelocityShape
    private var property: Property {
        var r = Retime()
        r.mode = .speed
        r.apply(shape, from: 0, to: 1)
        return r.speed
    }
    var body: some View {
        Canvas { c, s in
            let p = property, values = (0...60).map { p.scalar(at: Double($0) / 60) }, low = min(values.min() ?? 0, 0), high = max(values.max() ?? 100, 100), span = max(high - low, 1)
            let at: (Int, Double) -> CGPoint = { i, v in CGPoint(x: 4 + Double(i) / 60 * (s.width - 8), y: 4 + (high - v) / span * (s.height - 8)) }
            var zero = Path(); zero.move(to: at(0, 0)); zero.addLine(to: at(60, 0))
            c.stroke(zero, with: .color(.line), lineWidth: 1)
            var line = Path()
            for (i, v) in values.enumerated() { if i == 0 { line.move(to: at(i, v)) } else { line.addLine(to: at(i, v)) } }
            c.stroke(line, with: .color(.key), style: StrokeStyle(lineWidth: 1.8, lineJoin: .round))
        }.background(Color.track)
    }
}
