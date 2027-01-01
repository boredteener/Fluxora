import SwiftUI
import FluxoraCore
import FluxoraRender

/// The editor: preview, transport, timeline and one panel. Upright the parts are stacked, sideways the panel moves to the
/// right edge. The borders between them can be dragged.
struct EditorScreen: View {
    @Bindable var editor: EditorModel
    @AppStorage("canvasShare") private var canvasShare = 0.44
    @AppStorage("canvasShareWide") private var canvasShareWide = 0.56
    @AppStorage(Pref.panelShare) private var panelShare = 0.42
    @AppStorage("panelWidth") private var panelWidth = 330.0
    @State private var source: MediaSource?
    @State private var showsExport = false
    @State private var showsSettings = false

    var body: some View {
        GeometryReader { g in
            let wide = g.size.width > g.size.height
            VStack(spacing: 0) {
                TopBar(editor: editor, showsExport: $showsExport, showsSettings: $showsSettings)
                Divide()
                if let n = editor.notice { NoticeBar(editor: editor, notice: n) }
                if wide { sideways(g.size) } else { upright(g.size) }
            }
        }
        .background(Color.panel.ignoresSafeArea())
        .overlay(alignment: .top) { TaskList(editor: editor).padding(.top, 52) }
        .modifier(MediaPicking(editor: editor, source: $source))
        .sheet(item: $editor.text) { TextEntrySheet(entry: $0) }
        .sheet(item: $editor.expression) { ExpressionSheet(editor: editor, ref: $0) }
        .sheet(isPresented: $editor.showsEffectBrowser) { EffectBrowser(editor: editor) }
        .sheet(isPresented: $showsExport) { ExportSheet(editor: editor) }
        .sheet(isPresented: $showsSettings) { CompositionSheet(editor: editor) }
        .defersSystemGestures(on: .bottom)
        .statusBarHidden(false)
    }

    // MARK: Layouts

    private func upright(_ size: CGSize) -> some View {
        // What is left for the three flexible parts after the fixed bars.
        let room = max(size.height - 46 - 42 - 40 - 50 - 20, 200), open = editor.tab != nil
        let canvas = max(110, room * min(max(canvasShare, 0.18), 0.7) * (open ? 0.82 : 1)), rest = room - canvas
        let panel = open ? max(120, min(rest - 84, rest * min(max(panelShare, 0.25), 0.85) * 1.15)) : 0
        return VStack(spacing: 0) {
            stage.frame(height: canvas)
            Splitter(vertical: false) { canvasShare = min(max(canvasShare + $0 / room, 0.18), 0.7) }
            TransportBar(editor: editor)
            Divide()
            TimelinePanel(editor: editor).frame(minHeight: 60, maxHeight: .infinity)
            Divide()
            ToolStrip(editor: editor, source: $source)
            if open {
                Splitter(vertical: false) { panelShare = min(max(panelShare - $0 / max(rest, 1), 0.25), 0.85) }
                PanelHost(editor: editor, source: $source).frame(height: panel).clipped()
            }
            Divide()
            TabBar(editor: editor, vertical: false)
        }
    }

    private func sideways(_ size: CGSize) -> some View {
        let room = max(size.height - 46 - 42 - 40 - 10, 120), width = min(max(panelWidth, 260), Double(size.width) * 0.5)
        return HStack(spacing: 0) {
            VStack(spacing: 0) {
                stage.frame(height: max(80, room * min(max(canvasShareWide, 0.2), 0.8)))
                Splitter(vertical: false) { canvasShareWide = min(max(canvasShareWide + $0 / room, 0.2), 0.8) }
                TransportBar(editor: editor)
                Divide()
                TimelinePanel(editor: editor).frame(minHeight: 50, maxHeight: .infinity)
                Divide()
                ToolStrip(editor: editor, source: $source)
            }
            if editor.tab != nil {
                Splitter(vertical: true) { panelWidth = min(max(panelWidth - $0, 260), 560) }
                PanelHost(editor: editor, source: $source).frame(width: width).clipped()
            }
            Divide(vertical: true)
            TabBar(editor: editor, vertical: true)
        }
    }

    private var stage: some View {
        ZStack(alignment: .bottom) {
            CanvasPanel(editor: editor)
            VStack(spacing: 6) {
                if let p = editor.problem { Label(p, systemImage: "exclamationmark.triangle").font(.small).foregroundStyle(Color.warn).padding(.horizontal, 8).padding(.vertical, 4).background(Color.panel.opacity(0.92)) }
                if let t = editor.toast { Text(t).font(.ui).foregroundStyle(Color.ink).multilineTextAlignment(.center).padding(.horizontal, 12).padding(.vertical, 7).background(Color.raised).border(Color.line).accessibilityIdentifier("toast") }
                CanvasTools(editor: editor)
            }.padding(8).animation(.easeOut(duration: 0.15), value: editor.toast)
        }.clipped()
    }
}

/// Border between two parts that can be dragged.
private struct Splitter: View {
    let vertical: Bool
    /// Points moved since the last report.
    let moved: (Double) -> Void
    @State private var last: CGFloat = 0
    var body: some View {
        ZStack {
            Color.back
            Capsule().fill(Color.faint).frame(width: vertical ? 3 : 34, height: vertical ? 34 : 3)
        }
        .frame(width: vertical ? 10 : nil, height: vertical ? nil : 10).contentShape(Rectangle().inset(by: -6))
        .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global).onChanged { g in
            let now = vertical ? g.translation.width : g.translation.height
            moved(Double(now - last)); last = now
        }.onEnded { _ in last = 0 })
        .accessibilityLabel("Resize").accessibilityAdjustableAction { moved($0 == .increment ? 30 : -30) }
    }
}

// MARK: Bars

private struct TopBar: View {
    let editor: EditorModel
    @Binding var showsExport: Bool
    @Binding var showsSettings: Bool

    var body: some View {
        HStack(spacing: 0) {
            IconButton("chevron.left", "Close project", width: 40) { editor.app.close() }.accessibilityIdentifier("closeProject")
            title
            Spacer(minLength: 4)
            IconButton("arrow.uturn.backward", editor.history.undoName.map { "Undo \($0)" } ?? "Undo", size: 14, width: 36) { editor.undo() }.disabled(!editor.history.canUndo).accessibilityIdentifier("undo")
            IconButton("arrow.uturn.forward", editor.history.redoName.map { "Redo \($0)" } ?? "Redo", size: 14, width: 36) { editor.redo() }.disabled(!editor.history.canRedo).accessibilityIdentifier("redo")
            IconButton("gearshape", "Composition settings", size: 14, width: 36) { showsSettings = true }.accessibilityIdentifier("compositionSettings")
            Button("Export") { editor.pause(); showsExport = true }.buttonStyle(.primaryPanel).padding(.horizontal, 8).accessibilityIdentifier("export")
        }.frame(height: 45)
    }

    /// The path of opened compositions. Tapping an earlier one goes back to it.
    private var title: some View {
        HStack(spacing: 3) {
            if editor.trail.count > 1 {
                Button { editor.openComp(editor.trail[editor.trail.count - 2]) } label: { Image(systemName: "arrow.turn.left.up").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.signal).frame(width: 28, height: 38).contentShape(Rectangle()) }
                    .buttonStyle(.plain).accessibilityLabel("Back to \(editor.project.composition(editor.trail[editor.trail.count - 2])?.name ?? "parent composition")")
            }
            Menu {
                ForEach(editor.project.compositions) { c in Button { editor.openComp(c.id) } label: { if c.id == editor.compID { Label(c.name, systemImage: "checkmark") } else { Text(c.name) } } }
            } label: {
                VStack(alignment: .leading, spacing: 0) {
                    Text(editor.project.name).font(.uiBold).foregroundStyle(Color.ink).lineLimit(1)
                    Text(editor.comp.name + "  " + "\(editor.comp.width)×\(editor.comp.height)").font(.smallNumber).foregroundStyle(Color.dim).lineLimit(1)
                }.frame(height: 42).contentShape(Rectangle())
            }.accessibilityLabel("Compositions")
        }
    }
}

private struct NoticeBar: View {
    let editor: EditorModel
    let notice: Notice
    var body: some View {
        HStack(spacing: 8) {
            Text(notice.text).font(.small).foregroundStyle(Color.ink).frame(maxWidth: .infinity, alignment: .leading)
            if notice.canDiscard { Button("Discard Edits") { editor.discardRecovered() }.buttonStyle(.panel) }
            Button("Keep") { editor.notice = nil }.buttonStyle(.panel).accessibilityIdentifier("keepRecovered")
        }.padding(.horizontal, 12).padding(.vertical, 6).background(Color.key.opacity(0.18))
    }
}

/// Only this text follows the clock, so the rest of the interface stands still during playback.
private struct TimeReadout: View {
    let editor: EditorModel
    var body: some View {
        let c = editor.comp, t = editor.isPlaying ? editor.clock.now : editor.time
        Button {
            Ask.number(from: nil, title: "Go to Time", detail: "Seconds", value: editor.time, text: Scrub.text(editor.time, step: 0.01)) { editor.seek($0) }
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                Text(c.timecode(t)).font(.system(size: 14, weight: .semibold).monospacedDigit()).foregroundStyle(Color.ink)
                Text("frame \(c.frame(at: t))").font(.system(size: 9.5).monospacedDigit()).foregroundStyle(Color.dim)
            }.frame(width: 76, height: 40, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("Time").accessibilityValue(c.timecode(t)).accessibilityIdentifier("timecode")
    }
}

private struct TransportBar: View {
    let editor: EditorModel
    @AppStorage(Pref.loops) private var loops = true
    @AppStorage(Pref.quality) private var quality = 0
    @AppStorage(Pref.everyFrame) private var everyFrame = false
    @AppStorage(Pref.snaps) private var snaps = true

    var body: some View {
        HStack(spacing: 0) {
            TimeReadout(editor: editor).padding(.leading, 10)
            Spacer(minLength: 0)
            IconButton("backward.end", "Previous keyframe, marker or cut", size: 13, width: 34) { editor.jump(false) }
            IconButton("backward.frame", "One frame back", size: 14, width: 36) { editor.step(-1) }.accessibilityIdentifier("frameBack")
            play
            IconButton("forward.frame", "One frame forward", size: 14, width: 36) { editor.step(1) }.accessibilityIdentifier("frameForward")
            IconButton("forward.end", "Next keyframe, marker or cut", size: 13, width: 34) { editor.jump(true) }
            Spacer(minLength: 0)
            options
        }.frame(height: 41).background(Color.panel)
    }

    private var play: some View {
        Button { editor.togglePlay() } label: {
            ZStack {
                if let f = editor.filling {
                    Circle().stroke(Color.line, lineWidth: 2.5)
                    Circle().trim(from: 0, to: f).stroke(Color.signal, lineWidth: 2.5).rotationEffect(.degrees(-90))
                    Rectangle().fill(Color.ink).frame(width: 8, height: 8)
                } else { Image(systemName: editor.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 19)).foregroundStyle(Color.ink) }
            }.frame(width: 24, height: 24).frame(width: 46, height: 40).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(editor.filling != nil ? "Stop rendering the preview" : editor.isPlaying ? "Pause" : "Play").accessibilityIdentifier("play")
    }

    private var options: some View {
        Menu {
            Picker("Preview Quality", selection: Binding(get: { quality }, set: { quality = $0; editor.qualityChanged() })) { ForEach(PreviewQuality.allCases) { Text($0.title).tag($0.rawValue) } }.pickerStyle(.menu)
            Toggle("Loop", isOn: $loops)
            Toggle("Render Every Frame First", isOn: $everyFrame)
            Toggle("Snapping", isOn: $snaps)
            Divider()
            Toggle("Layer Handles", isOn: Binding(get: { editor.showsHandles }, set: { editor.showsHandles = $0 }))
            Toggle("Guides and Safe Area", isOn: Binding(get: { editor.showsGuides }, set: { editor.showsGuides = $0 }))
            Toggle("Show Transparency", isOn: Binding(get: { editor.showsTransparency }, set: { editor.showsTransparency = $0 }))
            Divider()
            Button("Save This Frame", systemImage: "camera") { editor.exportFrame { share([$0]) } }
        } label: {
            HStack(spacing: 4) {
                Text(PreviewQuality(rawValue: quality)?.title ?? "Auto").font(.small).foregroundStyle(Color.dim)
                Image(systemName: "eye").font(.system(size: 13, weight: .medium)).foregroundStyle(Color.ink)
            }.frame(width: 72, height: 40, alignment: .trailing).padding(.trailing, 12).contentShape(Rectangle())
        }.accessibilityLabel("Preview options").accessibilityIdentifier("previewOptions")
    }
}

/// Finger tools that float over the preview while a path, a tracker or a camera is being edited.
private struct CanvasTools: View {
    let editor: EditorModel
    var body: some View {
        if let target = editor.pathTarget {
            HStack(spacing: 6) {
                Text(editor.tool == .pen ? "Tap to add points. Drag to curve them." : "Drag points and handles.").font(.small).foregroundStyle(Color.dim).lineLimit(1).minimumScaleFactor(0.7)
                if let ref = editor.pathRef(target) { PathButton(editor: editor, ref: ref) }
            }.padding(.horizontal, 10).padding(.vertical, 2).background(Color.panel).border(Color.line)
        } else if editor.tool == .trackPoint || editor.tool == .trackRegion { TrackBar(editor: editor) }
    }
}

/// Work that runs in the background, with its progress and a way to stop it.
private struct TaskList: View {
    let editor: EditorModel
    var body: some View {
        VStack(spacing: 4) {
            ForEach(editor.tasks) { t in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(t.title).font(.small).foregroundStyle(Color.ink).lineLimit(1)
                        ProgressView(value: min(max(t.progress, 0), 1)).progressViewStyle(.linear)
                    }
                    IconButton("xmark", "Stop", size: 11, width: 30) { t.cancel() }
                }.padding(.leading, 12).padding(.trailing, 2).frame(maxWidth: 320).background(Color.raised).border(Color.line)
            }
        }.accessibilityIdentifier("tasks")
    }
}

/// Switches between panels. Tapping the open one closes it and gives its room to the timeline.
private struct TabBar: View {
    let editor: EditorModel
    let vertical: Bool
    var body: some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        layout {
            ForEach(PanelTab.allCases) { t in
                let on = editor.tab == t
                Button { editor.tab = on ? nil : t } label: {
                    VStack(spacing: 3) {
                        Image(systemName: t.icon).font(.system(size: 15, weight: on ? .semibold : .regular)).frame(height: 18)
                        Text(t.title).font(.system(size: 9.5, weight: on ? .semibold : .regular)).lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .foregroundStyle(on ? Color.signal : Color.dim).frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(t.title).accessibilityIdentifier("tab.\(t.rawValue)").accessibilityAddTraits(on ? .isSelected : [])
            }
        }.frame(width: vertical ? 58 : nil, height: vertical ? nil : 48).background(Color.panel)
    }
}

/// Actions for the timeline. What they work on is the selection, or everything under the playhead.
private struct ToolStrip: View {
    let editor: EditorModel
    @Binding var source: MediaSource?

    var body: some View {
        HStack(spacing: 0) {
            AddMenu(editor: editor, source: $source)
            Divide(vertical: true).frame(height: 22)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) { cutting; arranging }
            }
        }.frame(height: 40).background(Color.panel)
    }

    private var none: Bool { editor.selection.isEmpty }

    @ViewBuilder private var cutting: some View {
        IconButton("scissors", "Split at playhead", size: 14, width: 40) { editor.splitAtPlayhead() }.accessibilityIdentifier("split")
        IconButton("arrow.right.to.line.compact", "Trim the start to the playhead", size: 14, width: 38) { editor.trimToPlayhead(start: true) }.disabled(none).accessibilityIdentifier("trimStart")
        IconButton("arrow.left.to.line.compact", "Trim the end to the playhead", size: 14, width: 38) { editor.trimToPlayhead(start: false) }.disabled(none).accessibilityIdentifier("trimEnd")
        IconButton("plus.square.on.square", "Duplicate", size: 14, width: 38) { editor.duplicateSelected() }.disabled(none).accessibilityIdentifier("duplicateLayer")
        IconButton("trash", "Delete layer", size: 14, width: 38) { if editor.keys.isEmpty { editor.deleteSelected() } else { editor.deleteKeys() } }.disabled(none).accessibilityIdentifier("deleteLayer")
        Divide(vertical: true).frame(height: 22)
    }

    @ViewBuilder private var arranging: some View {
        IconButton(editor.isMultiSelecting ? "checkmark.circle.fill" : "checkmark.circle", "Select several layers", isOn: editor.isMultiSelecting, size: 14, width: 38) { editor.isMultiSelecting.toggle() }.accessibilityIdentifier("multiSelect")
        IconButton("bookmark", "Add a marker here", size: 13, width: 36) { editor.addMarker(at: editor.time) }.accessibilityIdentifier("addMarker")
        Menu {
            Button("Copy Layers", systemImage: "doc.on.doc") { editor.copyLayers() }.disabled(none)
            Button("Paste Layers", systemImage: "doc.on.clipboard") { editor.pasteLayers() }.disabled(Clipboard.layers.isEmpty)
            Divider()
            Button("Precompose", systemImage: "square.stack.3d.up") { editor.precomposeSelected() }.disabled(none)
            Button("Group", systemImage: "folder") { editor.groupSelected() }.disabled(editor.selection.count < 2)
            Button("Ungroup", systemImage: "folder.badge.minus") { editor.ungroupSelected() }.disabled(!editor.selected.contains { $0.groupID != nil })
            Divider()
            Button("Move to Playhead", systemImage: "arrow.right.to.line") { editor.moveToPlayhead() }.disabled(none)
            Button("Arrange in Sequence", systemImage: "rectangle.split.3x1") { editor.sequenceSelected(overlap: 0) }.disabled(editor.selection.count < 2)
            Button("Arrange with Overlap", systemImage: "square.on.square.intersection.dashed") {
                Ask.number(from: nil, title: "Overlap", detail: "Seconds that neighbouring clips share", value: 0.3, text: "0.3") { editor.sequenceSelected(overlap: max($0, 0)) }
            }.disabled(editor.selection.count < 2)
            Divider()
            Button("Work Area Starts Here") { editor.setWorkArea(start: editor.time) }
            Button("Work Area Ends Here") { editor.setWorkArea(end: editor.time + editor.comp.frameDuration) }
            Button("Clear Work Area") { editor.editComp("Clear Work Area") { $0.workArea = nil } }.disabled(editor.comp.workArea == nil)
            Button("Select All Layers") { editor.selection = Set(editor.comp.layers.map(\.id)) }
        } label: { Image(systemName: "ellipsis").font(.system(size: 15, weight: .medium)).foregroundStyle(Color.ink).frame(width: 40, height: 38).contentShape(Rectangle()) }
            .accessibilityLabel("More layer commands").accessibilityIdentifier("layerMore")
    }
}

/// Everything that can be put on the timeline.
struct AddMenu: View {
    let editor: EditorModel
    @Binding var source: MediaSource?

    var body: some View {
        Menu {
            Section("Media") {
                Button("Photos and Videos", systemImage: "photo.on.rectangle") { source = .photos }
                Button("Files", systemImage: "folder") { source = .files }
            }
            Section("Create") {
                Button("Text", systemImage: "textformat") { editor.addText() }
                Button("3D Text", systemImage: "cube") { editor.addText3D() }
                shapes
                Button("Solid", systemImage: "rectangle.fill") { editor.addSolid() }
                Menu("Particles", systemImage: "sparkles") { ForEach(ParticleContent.presets, id: \.name) { p in Button(p.name) { editor.addParticles(p) } } }
            }
            Section("Control") {
                Button("Adjustment", systemImage: "circle.lefthalf.filled") { editor.addAdjustment() }
                Button("Null", systemImage: "plus.viewfinder") { editor.addNull() }
                Button("Camera", systemImage: "video") { editor.addCamera() }
                Menu("Light", systemImage: "lightbulb") { ForEach(LightContent.Kind.allCases, id: \.self) { k in Button(k.title) { editor.addLight(k) } } }
                comps
            }
        } label: {
            HStack(spacing: 5) { Image(systemName: "plus").font(.system(size: 14, weight: .bold)); Text("Add").font(.uiBold) }
                .foregroundStyle(Color.signal).frame(width: 74, height: 38).contentShape(Rectangle())
        }.accessibilityLabel("Add a layer").accessibilityIdentifier("add")
    }

    private var size: Double { min(editor.comp.size.x, editor.comp.size.y) * 0.4 }

    private var shapes: some View {
        Menu("Shape", systemImage: "square.on.circle") {
            Button("Rectangle", systemImage: "rectangle") { editor.addShape(.rectangle(size: Property([size, size]), radius: Property(0)), name: "Rectangle") }
            Button("Rounded Rectangle", systemImage: "app") { editor.addShape(.rectangle(size: Property([size, size]), radius: Property(size * 0.15)), name: "Rounded Rectangle") }
            Button("Ellipse", systemImage: "circle") { editor.addShape(.ellipse(size: Property([size, size])), name: "Ellipse") }
            Button("Polygon", systemImage: "hexagon") { editor.addShape(.polygon(sides: Property(6), radius: Property(size / 2), roundness: Property(0)), name: "Polygon") }
            Button("Star", systemImage: "star") { editor.addShape(.star(points: Property(5), outer: Property(size / 2), inner: Property(size / 4), roundness: Property(0)), name: "Star") }
            Button("Draw with Pen", systemImage: "pencil.tip") { editor.drawShape() }
        }
    }

    @ViewBuilder private var comps: some View {
        let others = editor.project.compositions.filter { !editor.project.wouldCreateCycle(nesting: $0.id, in: editor.compID) }
        if !others.isEmpty { Menu("Composition", systemImage: "square.stack.3d.up") { ForEach(others) { c in Button(c.name) { editor.addComposition(c.id) } } } }
    }
}

extension EditorModel {
    /// Starts an empty path and hands the finger to the pen.
    func drawShape() {
        addShape(.path(AnimatedPath(BezierPath(vertices: [], isClosed: false))), name: "Drawing")
        guard let item = primary?.shapes.items.first else { return }
        editLayer(primaryID, "Add Shape") { l in
            l.shapes.items[0].fill = Paint(kind: .none)
            l.shapes.items[0].stroke = Stroke(paint: Paint(color: [1, 0.42, 0.24, 1]), width: 12)
        }
        pathTarget = .shape(item.id)
        tool = .pen
    }
}

/// Edits the words of a text layer, or a name.
private struct TextEntrySheet: View {
    let entry: TextEntry
    @State private var value = ""
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            VStack {
                if entry.hasLines {
                    TextEditor(text: $value).focused($focused).font(.system(size: 20, weight: .medium)).scrollContentBackground(.hidden).padding(6).background(Color.track).border(Color.line).accessibilityIdentifier("textEditor")
                } else {
                    TextField(entry.title, text: $value).focused($focused).font(.system(size: 18)).padding(10).background(Color.track).border(Color.line).onSubmit { done() }.accessibilityIdentifier("textEditor")
                    Spacer()
                }
            }
            .padding(14).background(Color.panel).navigationTitle(entry.title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { done() }.accessibilityIdentifier("textDone") }
            }
        }.presentationDetents([.medium, .large]).onAppear { value = entry.value; focused = true }
    }
    private func done() { entry.commit(value); dismiss() }
}
