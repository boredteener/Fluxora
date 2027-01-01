import SwiftUI
import FluxoraCore
import FluxoraRender

/// Level, fades and everything that lines pictures up with music.
struct AudioPanel: View {
    let editor: EditorModel
    @State private var use = BeatUse.every
    @State private var sensitivity = 50.0
    @State private var cutEvery = 1
    @State private var pulse = 12.0
    @State private var decay = 0.25

    enum BeatUse: Int, CaseIterable {
        case every, second, bars, hits
        var title: String { ["Every beat", "Every second beat", "First beat of each bar", "Loud hits"][rawValue] }
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if let l = editor.primary, l.hasSound {
                    mix(l)
                    if l.content.assetID != nil { beats(l) }
                } else { Text("Select a layer with sound to change its level or find its beat.").font(.ui).foregroundStyle(Color.dim).multilineTextAlignment(.center).padding(20).frame(maxWidth: .infinity); Divide() }
                sync
            }.padding(.bottom, 24)
        }.accessibilityIdentifier("audioPanel")
    }

    // MARK: Mix

    private func mix(_ l: Layer) -> some View {
        Section2("Sound", id: "sound") {
            Row("Mute") { Check(isOn: l.audio.isMuted, name: "Mute") { v in editor.editSelected(v ? "Mute" : "Unmute") { $0.audio.isMuted = v } } }
            ParamList(editor: editor, refs: PropIndex.audio(), layer: l)
            Row("Fade in") { fade("Fade In", l, \.fadeIn) }
            Row("Fade out") { fade("Fade Out", l, \.fadeOut) }
            if case .video = l.content {
                HStack { Button("Separate Sound from Video") { editor.separateSound() }.buttonStyle(.panel).accessibilityIdentifier("separateSound"); Spacer() }.padding(.horizontal, 12).padding(.vertical, 4)
            }
        }
    }

    private func fade(_ name: String, _ l: Layer, _ path: WritableKeyPath<AudioSettings, Double>) -> some View {
        Scrub(name: name, value: l.audio[keyPath: path], range: 0...max(l.duration, 0.1), isBar: true, step: 0.02, unit: "s", rest: 0) { v, g in editor.editSelected(name, gesture: g) { $0.audio[keyPath: path] = min(v, $0.duration) } }.frame(width: 170)
    }

    // MARK: Beats

    private func chosen(_ b: BeatAnalysis) -> [Double] {
        switch use {
        case .every: return b.beats
        case .second: return b.beats.enumerated().filter { ($0.offset - b.firstDownbeat) % 2 == 0 }.map(\.element)
        case .bars: return b.beats.enumerated().filter { ($0.offset - b.firstDownbeat) % 4 == 0 }.map(\.element)
        case .hits: return b.hits(sensitivity: sensitivity / 100)
        }
    }

    private func beats(_ l: Layer) -> some View {
        Section2("Beats", id: "beats") {
            if let id = l.content.assetID, let b = editor.beats[id] {
                Row("Tempo") {
                    Text(b.bpm > 0 ? String(format: "%.1f BPM", b.bpm) : "No steady beat").font(.number).foregroundStyle(Color.ink).accessibilityIdentifier("bpm")
                    if b.bpm > 0, b.confidence < 0.35 { Text("uncertain").font(.small).foregroundStyle(Color.key) }
                }
                Row("Markers on") { ChoiceMenu(options: BeatUse.allCases.map { ($0, $0.title) }, value: use, name: "Markers on") { use = $0 } }
                if use == .hits { Row("Sensitivity", help: "Higher values also mark quieter hits.") { Scrub(name: "Sensitivity", value: sensitivity, range: 0...100, isBar: true, step: 0.5, unit: "%", rest: 50) { v, _ in sensitivity = v }.frame(width: 170) } }
                HStack(spacing: 6) {
                    Button("Add \(chosen(b).count) Markers") { editor.addBeatMarkers(chosen(b), from: l) }.buttonStyle(.primaryPanel).disabled(chosen(b).isEmpty).accessibilityIdentifier("addBeatMarkers")
                    Button("Analyse Again") { analyse(l) }.buttonStyle(.panel)
                    Spacer(minLength: 0)
                }.padding(.horizontal, 12).padding(.vertical, 6)
            } else {
                HStack { Button("Find the Beat") { analyse(l) }.buttonStyle(.primaryPanel).accessibilityIdentifier("findBeat"); Text("Listens to the whole file once.").font(.small).foregroundStyle(Color.dim); Spacer(minLength: 0) }.padding(.horizontal, 12).padding(.vertical, 6)
            }
        }
    }

    private func analyse(_ l: Layer) {
        guard let id = l.content.assetID else { return }
        editor.analyseBeats(l) { editor.beats[id] = $0 }
    }

    // MARK: Sync

    private var sync: some View {
        let count = editor.comp.markers.filter { $0.kind == .beat }.count, clips = editor.selected.filter { $0.content.isVisual }.count
        return Section2("Cut and Animate to Beats", id: "sync") {
            if count == 0 { Text("Add beat markers first. Then clips can be cut to them and values can pulse with them. Any marker also works as a snapping point.").font(.small).foregroundStyle(Color.dim).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 4) } else {
                Row("Beat markers") { Text("\(count)").font(.number).foregroundStyle(Color.ink); Button("Remove") { editor.editComp("Remove Beat Markers") { $0.markers.removeAll { $0.kind == .beat } } }.buttonStyle(.panel) }
                Row("New clip every") { ChoiceMenu(options: [(1, "1 marker"), (2, "2 markers"), (4, "4 markers"), (8, "8 markers")], value: cutEvery, name: "New clip every") { cutEvery = $0 } }
                HStack { Button(clips > 1 ? "Place \(clips) Clips on Beats" : "Place Clips on Beats") { editor.cutToBeats(every: cutEvery) }.buttonStyle(.panel).disabled(clips == 0).accessibilityIdentifier("cutToBeats"); Spacer() }.padding(.horizontal, 12).padding(.bottom, 8)
                if let l = editor.primary, l.content.hasPicture {
                    Row("Scale pulse", help: "Adds scale keyframes that jump on each marker and settle again.") { Scrub(name: "Pulse Amount", value: pulse, range: -60...200, step: 0.5, unit: "%") { v, _ in pulse = v }.frame(width: 80); Scrub(name: "Pulse Decay", value: decay, range: 0.05...2, step: 0.01, unit: "s") { v, _ in decay = v }.frame(width: 80) }
                    HStack { Button("Pulse on Beats") { if let r = PropIndex.find("transform.scale", in: l) { editor.pulseOnBeats(r, amount: pulse, decay: decay) } }.buttonStyle(.panel).accessibilityIdentifier("pulseOnBeats"); Spacer() }.padding(.horizontal, 12).padding(.bottom, 4)
                }
            }
        }
    }
}

extension EditorModel {
    /// Puts the sound of each selected video on its own layer, right below it, with the same timing.
    func separateSound() {
        let ids = selection
        var made: [UUID] = []
        edit("Separate Sound") { p in
            guard let c = p.composition(self.compID) else { return }
            for l in c.layers where ids.contains(l.id) && !l.audio.isMuted {
                guard case .video(let a) = l.content, p.asset(a)?.hasAudio == true else { continue }
                var s = Layer(name: l.name + " Sound", content: .audio(a), startTime: l.startTime, duration: l.duration, transform: Transform())
                s.inPoint = l.inPoint; s.outPoint = l.outPoint; s.retime = l.retime; s.audio = l.audio; s.colorLabel = 5
                // Settings that only matter for pictures stay with the picture.
                s.retime.footageBlur = Property(0)
                p.update(self.compID) { c in
                    guard let i = c.index(of: l.id) else { return }
                    c.layers[i].audio.isMuted = true
                    c.layers.insert(s, at: i + 1)
                }
                made.append(s.id)
            }
        }
        if made.isEmpty { say("This video has no sound.") } else { selection = Set(made) }
    }
}
