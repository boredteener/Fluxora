import SwiftUI
import FluxoraCore
import FluxoraRender

/// Starts tracking and stabilizing. Shown for video layers.
struct TrackSection: View {
    let editor: EditorModel
    let layer: Layer
    @State private var options = StabilizeOptions()
    @State private var holdsStill = false

    var body: some View {
        Section2("Track and Stabilize", id: "track", open: false) {
            HStack(spacing: 6) {
                Button("Track a Point") { editor.beginTracking(corners: false) }.buttonStyle(.panel).accessibilityIdentifier("trackPoint")
                Button("Track a Surface") { editor.beginTracking(corners: true) }.buttonStyle(.panel).accessibilityIdentifier("trackSurface")
                Spacer(minLength: 0)
            }.padding(.horizontal, 12).padding(.vertical, 6)
            Text("A point moves a null or another layer. A surface, such as a phone screen or a wall, pins the corners of another layer to it. Masks are tracked from their own menu.").font(.small).foregroundStyle(Color.dim).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.bottom, 6)
            Divide()
            Row("Hold the camera still", help: "Removes all camera movement instead of smoothing it.") { Check(isOn: holdsStill, name: "Hold the camera still") { holdsStill = $0 } }
            if !holdsStill { Row("Smoothness", help: "Seconds of movement that are averaged. Higher is calmer.") { Scrub(name: "Smoothness", value: options.smoothness, range: 0.1...5, isBar: true, step: 0.02, unit: "s", rest: 0.8) { v, _ in options.smoothness = v }.frame(width: 170) } }
            Row("Steady") {
                toggle("Position", \.position); toggle("Rotation", \.rotation); toggle("Zoom", \.zoom)
            }
            Row("Edges") { ChoiceMenu(options: StabilizeOptions.Framing.allCases.map { ($0, $0.title) }, value: options.framing, name: "Edges") { options.framing = $0 } }
            if options.framing == .zoom { Row("Largest zoom", help: "Stronger shaking needs more zoom to hide the edges. Past this limit the movement is smoothed less.") { Scrub(name: "Largest Zoom", value: options.maximumZoom * 100, range: 100...200, isBar: true, step: 0.5, unit: "%", rest: 135) { v, _ in options.maximumZoom = v / 100 }.frame(width: 170) } }
            HStack {
                Button("Stabilize") { var o = options; if holdsStill { o.smoothness = .infinity }; editor.stabilize(o) }.buttonStyle(.primaryPanel).disabled(!options.position && !options.rotation && !options.zoom).accessibilityIdentifier("stabilize")
                Text("Adds an effect that can be changed or removed.").font(.small).foregroundStyle(Color.dim)
                Spacer(minLength: 0)
            }.padding(.horizontal, 12).padding(.vertical, 6)
        }
    }

    private func toggle(_ name: String, _ path: WritableKeyPath<StabilizeOptions, Bool>) -> some View {
        Button(name) { options[keyPath: path].toggle() }.font(.small).foregroundStyle(options[keyPath: path] ? Color.onSignal : Color.dim).padding(.horizontal, 8).frame(height: 28)
            .background(options[keyPath: path] ? Color.signal : Color.raised).border(Color.line).buttonStyle(.plain).accessibilityAddTraits(options[keyPath: path] ? .isSelected : [])
    }
}

/// Floats over the preview while the area to follow is being placed.
struct TrackBar: View {
    let editor: EditorModel
    private var isPoint: Bool { editor.tool == .trackPoint }
    private var others: [Layer] { editor.comp.layers.filter { $0.id != editor.primaryID && $0.content.hasPlace && (isPoint || $0.content.hasPicture) } }
    private var targetName: String { editor.comp.layer(editor.trackDraft.target)?.name ?? (isPoint ? "New null" : "Choose layer") }
    private var isReady: Bool { isPoint || editor.comp.layer(editor.trackDraft.target) != nil }

    var body: some View {
        VStack(spacing: 4) {
            Text(isPoint ? "Put the inner box on a clear detail. The outer box is how far it may move per frame." : "Drag the four corners onto the surface.").font(.small).foregroundStyle(Color.dim).multilineTextAlignment(.center)
            HStack(spacing: 6) {
                Menu {
                    if isPoint { Button("New null") { editor.trackDraft.target = nil } }
                    ForEach(others) { l in Button(l.name) { editor.trackDraft.target = l.id } }
                } label: {
                    HStack(spacing: 4) { Image(systemName: "link").font(.system(size: 11)); Text(targetName).font(.ui).lineLimit(1) }.foregroundStyle(isReady ? Color.ink : Color.signal).padding(.horizontal, 8).frame(height: 32).background(Color.raised).border(Color.line)
                }.accessibilityLabel(isPoint ? "Move with the spot" : "Layer to pin").accessibilityIdentifier("trackTarget")
                Button { track(false) } label: { Image(systemName: "backward.fill") }.buttonStyle(.panel).disabled(!isReady).accessibilityLabel("Track backward").accessibilityIdentifier("trackBackward")
                Button { track(true) } label: { HStack(spacing: 5) { Text("Track"); Image(systemName: "forward.fill") } }.buttonStyle(.primaryPanel).disabled(!isReady).accessibilityLabel("Track forward").accessibilityIdentifier("trackForward")
                IconButton("xmark", "Cancel tracking", size: 12, width: 30) { editor.tool = .select }
            }
        }.padding(.horizontal, 10).padding(.vertical, 6).background(Color.panel).border(Color.line)
    }

    private func track(_ forward: Bool) {
        if isPoint { editor.trackPoint(forward: forward, onto: editor.trackDraft.target.map { .layer($0) } ?? .null) }
        else if let t = editor.trackDraft.target { editor.trackCorners(pinning: t, forward: forward) }
    }
}

extension EditorModel {
    /// Puts the tracking area in the middle of the clip, sized to it.
    func beginTracking(corners: Bool) {
        guard let l = primary else { return }
        if time < l.inPoint || time >= l.outPoint { seek(time < l.inPoint ? l.inPoint : l.outPoint - comp.frameDuration) }
        let size = project.size(of: l, in: comp), side = min(size.x, size.y)
        var d = TrackDraft()
        d.point = size / 2
        d.pattern = max(side * 0.035, 12)
        d.search = d.pattern * 2.5
        if corners { d.corners = [Vec2(0.3, 0.35), Vec2(0.7, 0.35), Vec2(0.7, 0.65), Vec2(0.3, 0.65)].map { $0 * size } }
        trackDraft = d
        pathTarget = nil
        tool = corners ? .trackRegion : .trackPoint
    }
}
