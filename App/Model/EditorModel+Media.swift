import SwiftUI
import FluxoraCore
import FluxoraRender

extension EditorModel {
    // MARK: Importing

    /// Copies files into the project and, unless only collected, lines them up on the timeline from the playhead.
    func importFiles(_ files: [(url: URL, name: String?)], place: Bool, deletingOriginals: Bool = false, done: (([Asset]) -> Void)? = nil) {
        guard !files.isEmpty else { return }
        let id = project.id, store = app.store
        run(files.count == 1 ? "Importing" : "Importing \(files.count) files", { task -> ([Asset], [String]) in
            var assets: [Asset] = [], failed: [String] = []
            for (i, f) in files.enumerated() {
                guard task.report(Double(i) / Double(files.count)) else { break }
                let secured = f.url.startAccessingSecurityScopedResource()
                defer { if secured { f.url.stopAccessingSecurityScopedResource() }; if deletingOriginals { try? FileManager.default.removeItem(at: f.url) } }
                do { assets.append(try MediaImporter.importFile(f.url, name: f.name, into: id, store: store)) }
                catch { failed.append("\(f.name ?? f.url.lastPathComponent): \(error.localizedDescription)") }
            }
            return (assets, failed)
        }, done: { [weak self] result in
            guard let self else { return }
            if !result.1.isEmpty { self.app.message = Message(title: "Some files could not be imported", text: result.1.joined(separator: "\n")) }
            guard !result.0.isEmpty else { return }
            self.adopt(result.0, place: place)
            done?(result.0)
        })
    }

    private func adopt(_ assets: [Asset], place: Bool) {
        let id = compID, wasEmpty = comp.layers.isEmpty && project.compositions.count == 1
        var made: [UUID] = []
        edit(assets.count == 1 ? "Import \(assets[0].name)" : "Import Files") { p in
            p.assets += assets
            guard place else { return }
            var cursor = wasEmpty ? 0 : self.time
            for a in assets {
                guard let l = self.addAsset(a, at: cursor) else { continue }
                p.update(id) { c in c.insert(l) }
                made.append(l.id)
                if a.kind != .audio { cursor = l.outPoint }
            }
            let end = p.composition(id)?.layers.map(\.outPoint).max() ?? 0
            // The first clips decide how long an empty composition is. Later ones only make it longer.
            p.update(id) { c in if end > 0, wasEmpty || end > c.duration { c.duration = max(c.snapped(end), c.frameDuration) } }
        }
        if !made.isEmpty { selection = Set(made) }
        for a in assets where a.hasAudio || a.kind == .audio { prepareSound(a) }
        if UserDefaults.standard.object(forKey: Pref.proxies) as? Bool ?? true {
            for a in assets where a.kind == .video && min(a.width, a.height) > 1080 { makeProxy(a) }
        }
    }

    private func prepareSound(_ a: Asset) {
        let url = mediaFolder.appendingPathComponent(a.fileName)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            _ = try? AudioStore.shared.clip(url)
            Task { @MainActor in self?.frameListeners.values.forEach { $0() } }
        }
    }

    func makeProxy(_ a: Asset) {
        guard let gpu = app.gpu, a.kind == .video else { return }
        let folder = mediaFolder
        run("Making a small copy of \(a.name)", { task in try MediaImporter.makeProxy(a, in: folder, gpu: gpu, progress: { task.report($0) }) }, done: { [weak self] name in
            guard let self else { return }
            self.edit("Use Preview Copy") { p in if let i = p.assets.firstIndex(where: { $0.id == a.id }) { p.assets[i].proxyFileName = name } }
        })
    }
    func removeProxy(_ a: Asset) {
        edit("Remove Preview Copy") { p in if let i = p.assets.firstIndex(where: { $0.id == a.id }) { p.assets[i].proxyFileName = nil } }
    }

    /// Points an asset at another file, for replacing footage while keeping every edit.
    func replace(_ asset: UUID, with url: URL, name: String?, deletingOriginal: Bool) {
        let id = project.id, store = app.store
        run("Replacing footage", { _ in
            let secured = url.startAccessingSecurityScopedResource()
            defer { if secured { url.stopAccessingSecurityScopedResource() }; if deletingOriginal { try? FileManager.default.removeItem(at: url) } }
            return try MediaImporter.importFile(url, name: name, into: id, store: store)
        }, done: { [weak self] new in
            guard let self, let old = self.project.asset(asset) else { return }
            guard new.kind == old.kind else { self.app.message = Message(title: "This file cannot be used", text: "\(old.name) can only be replaced by the same kind of file."); return }
            self.edit("Replace Footage") { p in
                guard let i = p.assets.firstIndex(where: { $0.id == asset }) else { return }
                var n = new
                n.id = asset
                p.assets[i] = n
            }
            self.prepareSound(new)
        })
    }

    func removeAsset(_ id: UUID) {
        edit("Remove Media") { p in
            for i in p.compositions.indices { p.compositions[i].removeLayers(Set(p.compositions[i].layers.filter { $0.content.assetID == id }.map(\.id))) }
            p.assets.removeAll { $0.id == id }
        }
    }

    var missingAssets: [Asset] { app.store.missingMedia(in: project) }

    // MARK: Music

    func analyseBeats(_ layer: Layer, done: @escaping (BeatAnalysis) -> Void) {
        guard let a = project.asset(layer.content.assetID) else { return }
        let url = mediaFolder.appendingPathComponent(a.fileName)
        run("Finding the beat", { task in BeatDetector.analyse(try AudioStore.shared.clip(url), progress: { task.report($0) }) }, done: done)
    }

    /// Turns moments of a song into markers on the composition, following trims and speed changes of its layer.
    func addBeatMarkers(_ times: [Double], from layer: Layer, replacing: Bool = true) {
        let map = evaluator.retimeMap(layer), c = comp
        var out: [Marker] = []
        if layer.retime.mode == .off {
            for t in times { let at = t + layer.startTime; if at >= layer.inPoint, at < layer.outPoint { out.append(Marker(time: c.snapped(at), kind: .beat)) } }
        } else {
            // With a velocity curve one source moment can appear anywhere, so the layer is searched.
            let sorted = times.sorted(), step = c.frameDuration / 4
            var t = layer.inPoint, before = map.sourceTime(layer.localTime(t))
            while t < layer.outPoint {
                let next = map.sourceTime(layer.localTime(t + step)), low = min(before, next), high = max(before, next)
                if high > low, sorted.contains(where: { $0 > low && $0 <= high }) { out.append(Marker(time: c.snapped(t), kind: .beat)) }
                before = next; t += step
            }
        }
        var seen = Set<Int>()
        out = out.filter { seen.insert(c.frame(at: $0.time)).inserted }
        editComp("Add Beat Markers") { c in
            if replacing { c.markers.removeAll { $0.kind == .beat } }
            c.markers = (c.markers + out).sorted { $0.time < $1.time }
        }
        say(out.count == 1 ? "1 beat marker added" : "\(out.count) beat markers added")
    }

    /// Trims and moves clips so every cut lands on a beat.
    func cutToBeats(every n: Int) {
        let beats = comp.markers.filter { $0.kind == .beat }.map(\.time).sorted()
        let clips = selected.filter { $0.content.isVisual && !$0.isLocked }.sorted { $0.inPoint < $1.inPoint }
        guard beats.count > 1, !clips.isEmpty else { say("Add beat markers and select the clips to place."); return }
        let cuts = stride(from: beats.firstIndex { $0 >= clips[0].inPoint - 0.05 } ?? 0, to: beats.count, by: max(n, 1)).map { beats[$0] }
        guard cuts.count > 1 else { say("There are not enough beats after the first clip."); return }
        editComp("Cut to Beats") { c in
            for (i, l) in clips.enumerated() where i < cuts.count {
                guard let k = c.index(of: l.id) else { continue }
                let d = cuts[i] - c.layers[k].inPoint, end = i + 1 < cuts.count ? cuts[i + 1] : c.layers[k].outPoint + d
                c.moveLayers([l.id], by: d)
                c.trimOut(l.id, to: min(end, c.layers[k].outPoint))
            }
        }
        if clips.count > cuts.count - 1 { say("There were beats for \(cuts.count - 1) of \(clips.count) clips.") }
    }

    /// A keyframe pulse on every beat, for any single value.
    func pulseOnBeats(_ ref: PropRef, amount: Double, decay: Double) {
        guard let l = primary, let p = ref.get(l) else { return }
        let beats = comp.markers.filter { $0.kind == .beat && $0.time >= l.inPoint - 1e-6 && $0.time < l.outPoint }.map { l.localTime($0.time) }
        guard !beats.isEmpty else { say("Add beat markers first."); return }
        let rest = p.value(at: l.localTime(time)), rise = min(0.05, comp.frameDuration * 2)
        editProperty(ref, "Pulse on Beats") { p in
            var keys: [Keyframe] = []
            for (i, b) in beats.enumerated() {
                let next = i + 1 < beats.count ? beats[i + 1] : .infinity, settle = min(b + decay, next - rise * 1.5)
                keys.append(Keyframe(time: b - rise, value: rest, incoming: .bezier, outgoing: .bezier, easeIn: [.easy], easeOut: [.easy]))
                keys.append(Keyframe(time: b, value: rest.map { $0 + amount }, incoming: .bezier, outgoing: .bezier, easeIn: [.easy], easeOut: rest.map { _ in Ease(speed: -amount / max(settle - b, 0.02) * 2.4, influence: 0.25) }))
                if settle > b + 0.02 { keys.append(Keyframe(time: settle, value: rest, incoming: .bezier, outgoing: .bezier, easeIn: rest.map { _ in Ease(speed: 0, influence: 0.6) }, easeOut: [.easy])) }
            }
            p.replaceKeyframes(keys)
        }
    }

    // MARK: Tracking

    private func tracker(_ l: Layer) throws -> MotionTracker {
        guard let gpu = app.gpu else { throw FluxoraError.message("Tracking needs a GPU.") }
        return try MotionTracker(gpu: gpu, project: project, mediaFolder: mediaFolder, comp: compID, layer: l.id)
    }

    enum TrackResult { case null, layer(UUID) }

    /// Follows the marked spot and moves a new null, or an existing layer, with it.
    func trackPoint(forward: Bool, onto target: TrackResult) {
        guard let l = primary else { return }
        let d = trackDraft, from = time, to = forward ? l.outPoint - comp.frameDuration : l.inPoint
        guard let t = try? tracker(l) else { return }
        run("Tracking", { task in
            let samples = try t.trackPoint(d.point, pattern: d.pattern, search: d.search, from: from, to: to) { p, _ in task.report(p) }
            guard samples.count > 1 else { throw FluxoraError.message("The spot was lost straight away. Choose one with more contrast, such as a corner.") }
            return samples
        }, done: { [weak self] samples in self?.place(samples, of: l.id, onto: target, ending: t.ending) })
    }

    private func place(_ samples: [TrackSample], of source: UUID, onto target: TrackResult, ending: TrackEnd) {
        guard let l = comp.layer(source) else { return }
        let e = evaluator, camera = l.is3D ? e.camera(at: time) : nil
        // From the tracked layer's own pixels to where that spot is on screen.
        let points = samples.map { s -> (Double, Vec2) in (s.time, e.screenMatrix(l, at: s.time, camera: camera).project(s.position)) }.sorted { $0.0 < $1.0 }
        let weak = samples.filter { $0.confidence < 0.6 }.count
        func path(_ local: (Double) -> Double, offset: Vec2) -> Property {
            Property([points[0].1.x + offset.x, points[0].1.y + offset.y, 0], keyframes: points.map { Keyframe(time: local($0.0), value: [$0.1.x + offset.x, $0.1.y + offset.y, 0]) })
        }
        switch target {
        case .null:
            var n = Layer(name: "Track \(l.name)", content: .null, startTime: 0, duration: comp.duration, transform: Transform(anchor: [50, 50, 0], position: [points[0].1.x, points[0].1.y, 0]))
            n.colorLabel = 7
            n.transform.position = path({ $0 }, offset: .zero)
            add(n, name: "Track Motion")
        case .layer(let id):
            guard let other = comp.layer(id) else { return }
            // The layer keeps its distance from the spot at the current time.
            let now = points.min { abs($0.0 - time) < abs($1.0 - time) }!.1, at = e.position(other, at: time), offset = Vec2(at[0] - now.x, at[1] - now.y)
            editLayer(id, "Track Motion") { o in
                if o.transform.separatesPosition { o.transform.setSeparatesPosition(false, at: o.localTime(self.time)) }
                o.transform.position = path({ o.localTime($0) }, offset: offset)
            }
            select(id)
        }
        tool = .select
        switch ending {
        case .leftPicture: say("Tracked \(samples.count) frames, until the spot left the picture")
        case .lost: say("Tracked \(samples.count) frames, then the spot could no longer be found")
        default: say(weak > samples.count / 5 ? "Tracked \(samples.count) frames. \(weak) of them are uncertain, so check the result." : "Tracked \(samples.count) frames")
        }
    }

    /// Moves a mask with what is inside it.
    func trackMask(_ id: UUID, forward: Bool, perspective: Bool) {
        guard let l = primary, let m = l.masks.first(where: { $0.id == id }), let t = try? tracker(l) else { return }
        let from = time, to = forward ? l.outPoint - comp.frameDuration : l.inPoint, start = m.path.path(at: l.localTime(time)), outline = start.flattened(tolerance: 2)
        guard outline.count > 2 else { say("Draw the mask first."); return }
        run("Tracking mask", { task in
            let samples = try t.trackRegion(outline, perspective: perspective, from: from, to: to) { p, _ in task.report(p) }
            guard samples.count > 1 else { throw FluxoraError.message("There is not enough detail inside the mask to follow.") }
            return samples
        }, done: { [weak self] samples in
            self?.editLayer(l.id, "Track Mask") { l in
                guard let i = l.masks.firstIndex(where: { $0.id == id }) else { return }
                var p = l.masks[i].path
                if !p.isAnimated { p.startAnimating(at: l.localTime(from)) }
                for s in samples { p.set(start.warped { s.apply($0) }, at: l.localTime(s.time)) }
                l.masks[i].path = p
            }
            self?.say("Mask tracked over \(samples.count) frames")
        })
    }

    /// Follows a flat surface and pins another layer's corners to it.
    func trackCorners(pinning target: UUID, forward: Bool) {
        guard let l = primary, trackDraft.corners.count == 4, let t = try? tracker(l), let spec = EffectCatalog.spec("distort.corner") else { return }
        let corners = trackDraft.corners, from = time, to = forward ? l.outPoint - comp.frameDuration : l.inPoint
        run("Tracking surface", { task in
            let samples = try t.trackRegion(corners, perspective: true, from: from, to: to) { p, _ in task.report(p) }
            guard samples.count > 1 else { throw FluxoraError.message("There is not enough detail on this surface to follow.") }
            return samples
        }, done: { [weak self] samples in
            guard let self, let source = self.comp.layer(l.id) else { return }
            let e = self.evaluator, size = self.comp.size, center = [size.x / 2, size.y / 2, 0], sorted = samples.sorted { $0.time < $1.time }
            let placed = sorted.map { s in (s.time, corners.map { e.screenMatrix(source, at: s.time, camera: nil).project(s.apply($0)) / size }) }
            self.edit("Pin to Surface") { p in
                guard let own = p.composition(self.compID)?.layer(target), let comp = p.composition(self.compID) else { return }
                let layerSize = p.size(of: own, in: comp)
                p.updateLayer(target, in: self.compID) { o in
                    // The pinned layer fills the frame first, so the corner positions are fractions of the frame.
                    o.transform = Transform(anchor: [layerSize.x / 2, layerSize.y / 2, 0], position: center)
                    o.transform.scale = Property([size.x / layerSize.x * 100, size.y / layerSize.y * 100, 100])
                    var fx = spec.makeInstance()
                    fx.name = "Surface Pin"
                    let names = spec.params.filter { if case .point = $0.kind { return true }; return false }.prefix(4).map(\.id)
                    // Both lists go clockwise from the top left.
                    for (k, name) in names.enumerated() {
                        fx.params[name] = Property([placed[0].1[k].x, placed[0].1[k].y], keyframes: placed.map { Keyframe(time: o.localTime($0.0), value: [$0.1[k].x, $0.1[k].y]) })
                    }
                    o.effects.append(fx)
                }
            }
            self.tool = .select
            self.select(target)
            self.say("Surface tracked over \(samples.count) frames")
        })
    }

    func stabilize(_ options: StabilizeOptions) {
        guard let l = primary, let t = try? tracker(l) else { return }
        let c = comp, size = project.size(of: l, in: c), from = l.inPoint, to = l.outPoint - c.frameDuration
        run("Stabilizing", { task in Stabilizer.solve(try t.cameraMotion(from: from, to: to) { task.report($0) }, size: size, fps: c.fps, options) }, done: { [weak self] frames in
            guard !frames.isEmpty else { return }
            self?.editLayer(l.id, "Stabilize") { l in
                guard let e = Stabilizer.effect(frames, layer: l, size: size, options) else { return }
                l.effects.removeAll { $0.name == "Stabilize" && $0.typeID == e.typeID }
                // Footage is steadied before anything else is done to it.
                l.effects.insert(e, at: 0)
                if let s = l.transformStage { l.transformStage = s + 1 }
            }
            self?.tab = .effects
            self?.say("Stabilized \(frames.count) frames")
        })
    }

    // MARK: Retiming

    func setRetimeMode(_ mode: RetimeMode) {
        let p = project
        editSelected("Time Mode") { l in
            guard l.content.canRetime else { return }
            l.retime.setMode(mode, layerDuration: l.outPoint - l.startTime, sourceDuration: p.sourceDuration(of: l))
        }
        graphProp = mode == .speed ? "retime.speed" : mode == .timeRemap ? "retime.remap" : graphProp
    }

    /// Same footage, played at one speed. Negative values play it backwards.
    func setSpeed(_ percent: Double) {
        let p = project
        editSelected(percent < 0 ? "Reverse" : "Speed \(Int(percent)) %") { l in l.setConstantSpeed(percent, sourceDuration: p.sourceDuration(of: l), sourceFrame: p.asset(l.content.assetID)?.frameDuration ?? 0) }
        extendToFit()
        graphProp = "retime.speed"
    }

    func applyVelocity(_ shape: Retime.VelocityShape) {
        let p = project
        editSelected(shape.title) { l in l.applyVelocity(shape, sourceDuration: p.sourceDuration(of: l)) }
        graphProp = "retime.speed"
    }

    /// Slides the source so a velocity curve that ends too early or late uses the clip from its beginning.
    func setLayerSpan(toUseAll: Bool) {
        guard let l = primary, let d = project.sourceDuration(of: l) else { return }
        let map = evaluator.retimeMap(l), step = comp.frameDuration
        var t = l.localTime(l.inPoint)
        while t < 3600, map.rawSourceTime(t) < d - 1e-3, map.rawSourceTime(t) >= -1e-3 { t += step }
        let end = l.startTime + t
        editLayer(l.id, "Fit Length to Clip") { $0.outPoint = max(end, $0.inPoint + step) }
        extendToFit()
    }

    /// Holds the current frame from here to the end of the layer.
    func freezeFrame(for seconds: Double) {
        guard let l = primary, l.content.canRetime else { return }
        let t = l.localTime(time), source = project.sourceDuration(of: l)
        editLayer(l.id, "Freeze Frame") { l in
            if l.retime.mode != .timeRemap { l.retime.setMode(.timeRemap, layerDuration: l.outPoint - l.startTime, sourceDuration: source) }
            var p = l.retime.remap
            let here = p.scalar(at: t), later = Set(p.keyframes.filter { $0.time > t + 1e-4 }.map(\.id))
            p.moveKeyframes(later, by: seconds)
            p.addKeyframe(at: t, value: [here]); p.addKeyframe(at: t + seconds, value: [here])
            for at in [t, t + seconds] { if let k = p.keyframe(near: at) { p.updateKeyframe(k.id) { k in if at == t { k.outgoing = .hold } else { k.incoming = .linear } } } }
            l.retime.remap = p
            l.outPoint += seconds
        }
        extendToFit()
    }

    // MARK: Stills

    func exportFrame(done: @escaping (URL) -> Void) {
        let name = AppModel.fileName(project.name) + " " + comp.timecode(time).replacingOccurrences(of: ":", with: "-") + ".png"
        preview.snapshot(compID, at: time, scale: 1, isFinal: true, keepsAlpha: showsTransparency) { [weak self] r in
            switch r {
            case .success(let image):
                let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
                if let data = UIImage(cgImage: image).pngData(), (try? data.write(to: url)) != nil { done(url) }
            case .failure(let e): self?.app.message = Message(title: "The frame could not be saved", text: e.localizedDescription)
            }
        }
    }
}

extension BezierPath {
    /// Moves points and handles through any mapping, including perspective.
    func warped(_ f: (Vec2) -> Vec2) -> BezierPath {
        BezierPath(vertices: vertices.map { v in
            let p = f(v.point)
            return PathVertex(p, in: f(v.point + v.inTangent) - p, out: f(v.point + v.outTangent) - p)
        }, isClosed: isClosed)
    }
}
