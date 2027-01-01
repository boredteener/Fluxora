import SwiftUI
import FluxoraCore

/// Frame size, rate, length and the settings that apply to everything in a composition.
struct CompositionSheet: View {
    let editor: EditorModel
    @State private var draft: Composition
    @State private var mode = Composition.ResizeMode.scale
    @Environment(\.dismiss) private var dismiss

    init(editor: EditorModel) { self.editor = editor; _draft = State(initialValue: editor.comp) }

    private var isResized: Bool { draft.size != editor.comp.size }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    Row("Name") { TextField("Name", text: $draft.name).font(.ui).multilineTextAlignment(.trailing).foregroundStyle(Color.ink).submitLabel(.done).accessibilityIdentifier("compositionName") }
                    Divide()
                    FrameFields(width: $draft.width, height: $draft.height, fps: $draft.fps)
                    if isResized { Row("Layers", help: "What happens to the layers when the frame changes size. Parented layers always follow their parent.") { ChoiceMenu(options: Composition.ResizeMode.allCases.map { ($0, $0.title) }, value: mode, name: "Layers") { mode = $0 } } }
                    Row("Length") { Scrub(name: "Length", value: draft.duration, range: draft.frameDuration...36000, step: 0.05, unit: "s") { v, _ in draft.duration = max(draft.snapped(v), draft.frameDuration) }.frame(width: 110) }
                    HStack { Spacer(); Button("Fit Length to Layers") { if let end = draft.layers.map(\.outPoint).max(), end > 0 { draft.duration = max(draft.snapped(end), draft.frameDuration) } }.buttonStyle(.panel).disabled(draft.layers.isEmpty) }.padding(.horizontal, 12).padding(.bottom, 8)
                    Divide()
                    Row("Background", help: "Seen behind all layers in the preview and in exports without transparency.") { ColorField(name: "Background", value: draft.background) { v, _ in draft.background = [v[0], v[1], v[2], 1] } }
                    Row("Blend in linear light", help: "Light adds up as it does in reality, so bright edges, glows and dissolves look more natural. Changes the look of blend modes.") { Check(isOn: draft.blendsInLinearLight, name: "Blend in linear light") { draft.blendsInLinearLight = $0 } }
                    Divide()
                    Row("Motion blur", help: "Turns blur on for every layer whose motion blur switch is on.") { Check(isOn: draft.motionBlur.isEnabled, name: "Motion blur") { draft.motionBlur.isEnabled = $0 } }
                    if draft.motionBlur.isEnabled {
                        Row("Shutter angle", help: "180° looks like a film camera. Higher values blur more.") { Scrub(name: "Shutter Angle", value: draft.motionBlur.shutterAngle, range: 0...720, isBar: true, step: 1, unit: "°", rest: 180) { v, _ in draft.motionBlur.shutterAngle = v }.frame(width: 170) }
                        Row("Shutter phase", help: "When the shutter opens. Half the angle below zero centres the blur on the frame.") { Scrub(name: "Shutter Phase", value: draft.motionBlur.shutterPhase, range: -360...360, isBar: true, step: 1, unit: "°", rest: -draft.motionBlur.shutterAngle / 2) { v, _ in draft.motionBlur.shutterPhase = v }.frame(width: 170) }
                        Row("Samples", help: "Most steps per frame. Fast movement needs more to stay smooth.") { Scrub(name: "Samples", value: Double(draft.motionBlur.samples), range: 2...128, isBar: true, step: 0.5, rest: 32, isWhole: true) { v, _ in draft.motionBlur.samples = Int(v.rounded()) }.frame(width: 170) }
                    }
                }.padding(.vertical, 8)
            }
            .background(Color.panel).navigationTitle("Composition").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { apply(); dismiss() }.accessibilityIdentifier("compositionDone") }
            }
        }.presentationDetents([.medium, .large])
    }

    private func apply() {
        let d = draft, mode = mode
        editor.editComp("Composition Settings") { c in
            if !d.name.trimmingCharacters(in: .whitespaces).isEmpty { c.name = d.name }
            c.resize(width: d.width, height: d.height, mode: mode)
            c.setFrameRate(d.fps)
            c.duration = max(c.snapped(d.duration), c.frameDuration)
            if let w = c.workArea, w.upperBound > c.duration { c.workArea = nil }
            c.background = d.background; c.blendsInLinearLight = d.blendsInLinearLight; c.motionBlur = d.motionBlur
        }
        editor.refreshScene()
    }
}

/// Size and frame rate, shared by new projects and composition settings.
struct FrameFields: View {
    @Binding var width: Int
    @Binding var height: Int
    @Binding var fps: Double

    private var presetName: String { CompositionPreset.all.first { $0.width == width && $0.height == height }?.name ?? "Custom" }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(CompositionPreset.all) { p in
                    let on = p.width == width && p.height == height
                    Button { width = p.width; height = p.height } label: {
                        VStack(spacing: 4) {
                            let k = 34 / CGFloat(max(p.width, p.height))
                            Rectangle().fill(on ? Color.signal.opacity(0.25) : Color.clear).border(on ? Color.signal : Color.dim, width: 1.5).frame(width: CGFloat(p.width) * k, height: CGFloat(p.height) * k).frame(width: 40, height: 38)
                            Text(p.name).font(.system(size: 9.5, weight: .medium)).foregroundStyle(on ? Color.ink : Color.dim).lineLimit(1).minimumScaleFactor(0.7)
                        }.frame(width: 66).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel(p.name).accessibilityAddTraits(on ? .isSelected : []).accessibilityIdentifier("size.\(p.name)")
                }
            }.padding(.horizontal, 12).padding(.vertical, 8)
        }
        Row("Size") {
            Scrub(name: "Width", value: Double(width), range: 16...8192, step: 2, prefix: "W", isWhole: true) { v, _ in width = Int(v / 2) * 2 }.frame(width: 92)
            Scrub(name: "Height", value: Double(height), range: 16...8192, step: 2, prefix: "H", isWhole: true) { v, _ in height = Int(v / 2) * 2 }.frame(width: 92)
            IconButton("arrow.triangle.2.circlepath", "Swap width and height", size: 13, width: 32) { swap(&width, &height) }
        }
        Row("Frame rate") {
            ChoiceMenu(options: CompositionPreset.frameRates.map { ($0, Say.rate($0)) } + (CompositionPreset.frameRates.contains(fps) ? [] : [(fps, Say.rate(fps))]), value: fps, name: "Frame rate") { fps = $0 }
            IconButton("pencil", "Type a frame rate", size: 12, width: 30) { Ask.number(from: nil, title: "Frame Rate", detail: "1 to 240 frames per second", value: fps, text: Scrub.text(fps)) { fps = min(max($0, 1), 240) } }
        }
    }
}
