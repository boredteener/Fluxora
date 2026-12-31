import XCTest
import simd
@testable import FluxoraCore

final class ProjectTests: XCTestCase {
    private var root: URL!
    private var store: ProjectStore!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("flux-\(UUID().uuidString)")
        store = try ProjectStore(root: root)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func sample() -> Project {
        var c = Composition(name: "Main", width: 1080, height: 1920, fps: 30, duration: 10)
        c.insert(Layer(name: "Back", content: .solid(SolidContent(width: 1080, height: 1920, color: [1, 0, 0, 1])), duration: 10,
                       transform: Transform(anchor: [540, 960, 0], position: [540, 960, 0])))
        var text = Layer(name: "Title", content: .text(TextContent(string: "Hello")), startTime: 1, duration: 4,
                         transform: Transform(anchor: [540, 960, 0], position: [300, 400, 0]))
        text.transform.rotation = Property([0], keyframes: [Keyframe(time: 0, value: [0]), Keyframe(time: 2, value: [90])])
        text.masks = [Mask(name: "Mask 1", path: .rectangle(x: 0, y: 0, width: 100, height: 100))]
        text.effects = [EffectInstance(typeID: "blur.gaussian", name: "Gaussian Blur", params: ["radius": Property(20)])]
        c.insert(text)
        c.insert(Layer(name: "Null", content: .null, duration: 10, transform: Transform(anchor: [50, 50, 0], position: [100, 200, 0])))
        return Project(name: "Sample", composition: c)
    }

    // MARK: Storage

    func testSaveAndReopenIsLossless() throws {
        let p = sample()
        try store.create(p)
        let loaded = try store.load(p.id)
        XCTAssertEqual(loaded.project.compositions, p.compositions)
        XCTAssertFalse(loaded.wasRecovered)
        XCTAssertEqual(store.list().map(\.name), ["Sample"])
    }

    func testCrashRecoveryPrefersAutosave() throws {
        var p = sample()
        try store.create(p)
        p.name = "Edited before crash"
        try store.autosave(p)
        let relaunched = try ProjectStore(root: root)
        XCTAssertTrue(relaunched.list()[0].hasRecovery)
        let loaded = try relaunched.load(p.id)
        XCTAssertTrue(loaded.wasRecovered)
        XCTAssertEqual(loaded.project.name, "Edited before crash")
        try relaunched.save(loaded.project)
        XCTAssertFalse(try relaunched.load(p.id).wasRecovered)
    }

    func testDamagedFilesFallBack() throws {
        var p = sample()
        try store.create(p)
        p.name = "Second"
        try store.save(p)
        try Data("{ broken".utf8).write(to: store.directory(p.id).appendingPathComponent("project.json"))
        try Data("half".utf8).write(to: store.directory(p.id).appendingPathComponent("autosave.json"))
        let loaded = try store.load(p.id)
        XCTAssertTrue(loaded.usedBackup)
        XCTAssertEqual(loaded.project.name, "Sample")
        XCTAssertEqual(store.list().count, 1, "A damaged project still appears so it can be opened")
    }

    func testDuplicateRenameDeleteRestore() throws {
        let p = sample()
        try store.create(p)
        let source = root.appendingPathComponent("clip.mov")
        try Data(repeating: 7, count: 5000).write(to: source)
        let stored = try store.importMedia(source, into: p.id)
        let copy = try store.duplicate(p.id)
        XCTAssertEqual(copy.name, "Sample copy")
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.media(copy.id).appendingPathComponent(stored).path))
        try store.rename(copy.id, to: "Renamed")
        XCTAssertEqual(Set(store.list().map(\.name)), ["Sample", "Renamed"])
        try store.delete(p.id)
        XCTAssertEqual(store.list().map(\.name), ["Renamed"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "Deleting a project must leave the original file alone")
        try store.restore(p.id)
        XCTAssertEqual(store.list().count, 2)
        try store.delete(p.id)
        store.purgeTrash(now: Date().addingTimeInterval(31 * 24 * 3600))
        XCTAssertTrue(store.listTrash().isEmpty)
    }

    func testShareRoundTrip() throws {
        var p = sample()
        try store.create(p)
        let clip = root.appendingPathComponent("clip.bin"), bytes = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try bytes.write(to: clip)
        p.assets = [Asset(name: "Clip", kind: .video, fileName: try store.importMedia(clip, into: p.id))]
        try store.save(p)
        let file = root.appendingPathComponent("Shared.fluxora")
        try store.export(p.id, to: file)
        let imported = try store.importProject(file)
        XCTAssertNotEqual(imported.id, p.id)
        XCTAssertEqual(imported.compositions, p.compositions)
        XCTAssertEqual(try Data(contentsOf: store.url(for: imported.assets[0], in: imported.id)), bytes)
    }

    func testCraftedArchivesAreRejected() throws {
        func archive(_ path: String, size: Int64, body: Data) throws -> URL {
            let index = try JSONEncoder().encode(Archive.Index(format: 1, kind: "project", entries: [.init(path: path, size: size)]))
            var data = Archive.magic, n = UInt32(index.count).littleEndian
            data.append(Data(bytes: &n, count: 4)); data.append(index); data.append(body)
            let url = root.appendingPathComponent("\(UUID().uuidString).fluxora")
            try data.write(to: url)
            return url
        }
        let body = Data("x".utf8)
        for path in ["../escape.txt", "/etc/escape", "a/../../b", "a//b", "./a"] {
            XCTAssertThrowsError(try store.importProject(try archive(path, size: 1, body: body)), path)
        }
        XCTAssertThrowsError(try store.importProject(try archive("project.json", size: 1 << 40, body: body)), "Size past the end")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("escape.txt").path))
        let junk = root.appendingPathComponent("junk.fluxora")
        try Data("not a project".utf8).write(to: junk)
        XCTAssertThrowsError(try store.importProject(junk)) { XCTAssertEqual($0 as? FluxoraError, .notAFluxoraFile) }
        XCTAssertTrue(store.list().isEmpty)
    }

    func testUnusedMediaCleanup() throws {
        var p = sample()
        try store.create(p)
        let clip = root.appendingPathComponent("a.mov")
        try Data(count: 100).write(to: clip)
        let used = Asset(name: "Used", kind: .video, fileName: try store.importMedia(clip, into: p.id))
        let unused = Asset(name: "Unused", kind: .video, fileName: try store.importMedia(clip, into: p.id))
        p.assets = [used, unused]
        p.update(p.mainCompositionID) { $0.insert(Layer(name: "V", content: .video(used.id), duration: 1)) }
        XCTAssertEqual(store.removeUnusedMedia(&p), 100)
        XCTAssertEqual(p.assets.map(\.name), ["Used"])
        XCTAssertTrue(store.missingMedia(in: p).isEmpty)
    }

    // MARK: History

    func testUndoRedoAndGestures() {
        var h = History(), p = sample()
        let original = p
        for i in 0..<10 { h.record(p, name: "Move", gesture: "drag"); p.name = "step \(i)" }
        h.endGesture()
        h.record(p, name: "Rename"); p.name = "final"
        XCTAssertEqual(h.undoSteps.count, 2, "A drag is one step")
        p = h.undo(p)!; XCTAssertEqual(p.name, "step 9")
        p = h.undo(p)!; XCTAssertEqual(p, original)
        XCTAssertNil(h.undo(p))
        p = h.redo(p)!; p = h.redo(p)!; XCTAssertEqual(p.name, "final")
        XCTAssertFalse(h.canRedo)
    }

    // MARK: Layer operations

    func testSplitKeepsMotionContinuous() {
        var p = sample()
        let id = p.mainComposition.layers.first { $0.name == "Title" }!.id
        let before = p
        p.update(p.mainCompositionID) { $0.splitLayers([id], at: 2.5) }
        let c = p.mainComposition, halves = c.layers.filter { $0.name.hasPrefix("Title") }
        XCTAssertEqual(halves.count, 2)
        for t in stride(from: 1.0, to: 5.0, by: 1.0 / 30) {
            let active = halves.filter { $0.isActive(at: t) }
            XCTAssertEqual(active.count, 1, "Exactly one half shows at \(t)")
            let a = Evaluator(project: p, comp: c).worldMatrix(active[0], at: t)
            let b = Evaluator(project: before, comp: before.mainComposition).worldMatrix(before.mainComposition.layer(id)!, at: t)
            XCTAssertEqual(simd_distance(a.columns.0, b.columns.0), 0, accuracy: 1e-9)
        }
    }

    func testParentingDoesNotMoveLayer() {
        var p = sample()
        let comp = p.mainCompositionID
        let null = p.mainComposition.layers.first { $0.name == "Null" }!.id, title = p.mainComposition.layers.first { $0.name == "Title" }!.id
        p.updateLayer(null, in: comp) { $0.transform.rotation = Property(35); $0.transform.scale = Property([150, 150, 100]) }
        func corner() -> Vec2 { let c = p.mainComposition; return Evaluator(project: p, comp: c).worldMatrix(c.layer(title)!, at: 2.3).project(Vec2(10, 20)) }
        let before = corner()
        p.setParent(null, for: title, in: comp, at: 2.3)
        XCTAssertEqual(simd_distance(before, corner()), 0, accuracy: 1e-6)
        p.updateLayer(null, in: comp) { $0.transform.position = Property([200, 200, 0]) }
        XCTAssertEqual(corner().x - before.x, 100, accuracy: 1e-6, "Child follows its parent")
        p.setParent(title, for: null, in: comp, at: 0)
        XCTAssertNil(p.mainComposition.layer(null)!.parentID, "Loops are refused")
    }

    func testPrecomposeKeepsTimingAndPreventsCycles() {
        var p = sample()
        let comp = p.mainCompositionID, ids = Set(p.mainComposition.layers.filter { $0.name != "Back" }.map(\.id))
        let holder = p.precompose(ids, in: comp, name: "Nested")!
        XCTAssertEqual(p.mainComposition.layers.map(\.name), ["Nested", "Back"])
        guard case .composition(let nested) = p.mainComposition.layer(holder)!.content else { return XCTFail() }
        XCTAssertEqual(p.composition(nested)!.layers.count, 2)
        XCTAssertTrue(p.wouldCreateCycle(nesting: comp, in: nested))
        XCTAssertFalse(p.wouldCreateCycle(nesting: nested, in: comp))
    }

    func testDuplicatedLayersLinkToEachOther() {
        var c = sample().mainComposition
        let a = c.layers[0].id, b = c.layers[1].id
        c.layers[1].parentID = a
        c.layers[1].matte = MatteLink(layerID: a)
        let copies = c.duplicateLayers([a, b])
        let copy = c.layers.first { copies.contains($0.id) && $0.parentID != nil }!
        XCTAssertTrue(copies.contains(copy.parentID!))
        XCTAssertTrue(copies.contains(copy.matte!.layerID))
        c.removeLayers([copy.parentID!])
        XCTAssertNil(c.layer(copy.id)!.parentID)
        XCTAssertNil(c.layer(copy.id)!.matte)
    }

    func testAnchorChangeKeepsPicture() {
        var p = sample()
        let id = p.mainComposition.layers.first { $0.name == "Title" }!.id
        func corner() -> Vec2 { let c = p.mainComposition; return Evaluator(project: p, comp: c).worldMatrix(c.layer(id)!, at: 2).project(Vec2(0, 0)) }
        let before = corner()
        p.setAnchor(Vec2(12, 700), for: id, in: p.mainCompositionID, at: 2)
        XCTAssertEqual(simd_distance(before, corner()), 0, accuracy: 1e-6)
    }

    // MARK: Presets

    func testPresetCarriesAnimationToAnotherLayer() throws {
        var source = Layer(name: "A", content: .null, startTime: 2, duration: 2)
        source.effects = [EffectInstance(typeID: "x", name: "X", params: ["amount": Property([0], keyframes: [Keyframe(time: 0, value: [0]), Keyframe(time: 1, value: [100])])])]
        let presets = try PresetStore(folder: store.presets)
        try presets.save(.capture(source, name: "My Look", kind: .effects))
        let file = try presets.export(presets.list()[0], to: root)
        XCTAssertEqual(file.lastPathComponent, "My Look.fluxpreset")
        let imported = try presets.importPreset(file)
        var target = Layer(name: "B", content: .null, startTime: 5, duration: 4)
        target.inPoint = 6
        imported.apply(to: &target)
        XCTAssertEqual(target.effects[0].params["amount"]!.keyframes.map(\.time), [1, 2], "Animation starts at the new layer's in point")
        XCTAssertNotEqual(target.effects[0].id, source.effects[0].id)
    }

    // MARK: Expressions

    private func run(_ code: String, value: [Double] = [10], keys: [Keyframe] = [], time: Double = 1.5) -> ([Double], String?) {
        var p = sample()
        let id = p.mainComposition.layers.first { $0.name == "Title" }!.id
        var prop = Property(value, keyframes: keys)
        prop.expression = code; prop.isExpressionEnabled = true
        p.updateLayer(id, in: p.mainCompositionID) { $0.transform.opacity = prop }
        let engine = ExpressionEngine(), c = p.mainComposition
        let v = Evaluator(project: p, comp: c, engine: engine).value(prop, c.layer(id)!, at: time + 1)
        return (v, engine.errors[code])
    }

    func testExpressions() {
        XCTAssertEqual(run("time * 2").0, [3])
        XCTAssertEqual(run("value + 5;").0, [15])
        XCTAssertEqual(run("var a = 4; a * a").0, [16])
        XCTAssertEqual(run("[value[0] * 2, 7]", value: [1, 2]).0, [2, 7])
        XCTAssertEqual(run("linear(time, 1, 2, 0, 100)").0[0], 50, accuracy: 1e-9)
        XCTAssertEqual(run("thisComp.layer(\"Null\").position[0]").0, [100])
        XCTAssertEqual(run("effect(\"none\")(1)").1 != nil, true)
        let keys = [Keyframe(time: 0, value: [0]), Keyframe(time: 1, value: [10])]
        XCTAssertEqual(run("loopOut(\"cycle\")", keys: keys, time: 2.25).0[0], 2.5, accuracy: 1e-6)
        XCTAssertEqual(run("loopOut(\"pingpong\")", keys: keys, time: 1.25).0[0], 7.5, accuracy: 1e-6)
        XCTAssertEqual(run("loopOut(\"offset\")", keys: keys, time: 2.5).0[0], 25, accuracy: 1e-6)
    }

    func testWiggleIsBoundedRepeatableAndSmooth() {
        var previous: Double?
        for i in 0..<200 {
            let t = Double(i) / 200, a = run("wiggle(3, 40)", value: [0], time: t).0[0]
            XCTAssertEqual(a, run("wiggle(3, 40)", value: [0], time: t).0[0])
            XCTAssertLessThanOrEqual(abs(a), 40)
            if let p = previous { XCTAssertLessThan(abs(a - p), 6) }
            previous = a
        }
    }

    func testBadExpressionsKeepTheValueAndExplain() {
        for code in ["1 +", "nothing.here", "\"text\"", "while (true) { }"] {
            let (v, error) = run(code)
            XCTAssertEqual(v, [10], code)
            XCTAssertNotNil(error, code)
        }
    }

    func testFrameMathAtFractionalRates() {
        for fps in CompositionPreset.frameRates {
            let c = Composition(name: "", width: 10, height: 10, fps: fps, duration: 600)
            for f in stride(from: 0, to: 36000, by: 997) where f < c.frameCount { XCTAssertEqual(c.frame(at: c.time(ofFrame: f)), f) }
        }
        XCTAssertEqual(Composition(name: "", width: 1, height: 1, fps: 30, duration: 90).timecode(61.5), "01:01:15")
    }
}
