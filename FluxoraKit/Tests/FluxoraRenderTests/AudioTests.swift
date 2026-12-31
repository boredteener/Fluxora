import AVFoundation
import XCTest
@testable import FluxoraCore
@testable import FluxoraRender

final class AudioTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("audio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    /// Writes a sound file. `f` gets the time in seconds and returns left and right.
    private func file(_ name: String, rate: Double = 44100, seconds: Double, aac: Bool = false, _ f: (Double) -> (Float, Float)) throws -> Asset {
        let url = folder.appendingPathComponent(name), n = AVAudioFrameCount(seconds * rate)
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!, b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n)!
        b.frameLength = n
        for i in 0..<Int(n) { let v = f(Double(i) / rate); b.floatChannelData![0][i] = v.0; b.floatChannelData![1][i] = v.1 }
        let settings: [String: Any] = aac ? [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192000] : [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false]
        try AVAudioFile(forWriting: url, settings: settings).write(from: b)
        var a = Asset(name: name, kind: .audio, fileName: name)
        a.duration = seconds; a.hasAudio = true
        return a
    }

    private func mixer(_ layers: [Layer], _ assets: [Asset], duration: Double = 4) -> (AudioMixer, UUID) {
        var c = Composition(name: "Main", width: 100, height: 100, fps: 30, duration: duration)
        c.layers = layers
        var p = Project(name: "Audio", composition: c)
        p.assets = assets
        return (AudioMixer(project: p, mediaFolder: folder, store: AudioStore(folder: folder.appendingPathComponent("cache"))), c.id)
    }

    private func tone(_ hz: Double, _ level: Double = 0.5) -> (Double) -> (Float, Float) { { t in let v = Float(level * sin(2 * .pi * hz * t)); return (v, v) } }
    private func rms(_ x: ArraySlice<Float>) -> Double { (x.reduce(0.0) { $0 + Double($1 * $1) } / Double(x.count)).squareRoot() }

    /// Main frequency by counting rising zero crossings.
    private func pitch(_ x: [Float]) -> Double {
        var first = -1.0, last = 0.0, n = 0
        for i in 1..<x.count where x[i - 1] <= 0 && x[i] > 0 { let t = Double(i) - Double(x[i]) / Double(x[i] - x[i - 1]); if first < 0 { first = t } else { n += 1 }; last = t }
        return n == 0 ? 0 : Double(n) / (last - first) * AudioFormat.rate
    }

    func testLevelPanAndFades() throws {
        let a = try file("tone.wav", seconds: 4, tone(440))
        var l = Layer(name: "A", content: .audio(a.id), duration: 4)
        var (m, id) = mixer([l], [a])
        let plain = m.mix(id, from: 48000, count: 9600), full = rms(plain.left[...])
        XCTAssertEqual(full, 0.5 / 2.0.squareRoot(), accuracy: 0.004)
        XCTAssertEqual(pitch(plain.left), 440, accuracy: 0.5)
        l.audio.level = Property(-6.0206); l.audio.pan = Property(100)
        (m, id) = mixer([l], [a])
        let right = m.mix(id, from: 48000, count: 9600)
        XCTAssertEqual(rms(right.left[...]), 0, accuracy: 1e-4)
        XCTAssertEqual(rms(right.right[...]), full / 2, accuracy: 0.003)
        l.audio = AudioSettings(); l.audio.fadeIn = 1; l.audio.fadeOut = 1
        (m, id) = mixer([l], [a])
        XCTAssertLessThan(rms(m.mix(id, from: 0, count: 2400).left[...]), 0.03)
        XCTAssertEqual(rms(m.mix(id, from: 24000 - 1200, count: 2400).left[...]), full * sin(.pi / 4), accuracy: 0.01)
        XCTAssertLessThan(rms(m.mix(id, from: 48000 * 4 - 2400, count: 2400).left[...]), 0.03)
        l.audio = AudioSettings(); l.audio.isMuted = true
        (m, id) = mixer([l], [a])
        XCTAssertEqual(rms(m.mix(id, from: 48000, count: 4800).left[...]), 0)
    }

    func testAnyPieceEqualsTheWhole() throws {
        let a = try file("tone.wav", seconds: 4, tone(330))
        for keepsPitch in [false, true] {
            var l = Layer(name: "A", content: .audio(a.id), duration: 4)
            l.retime.mode = .speed; l.retime.preservesPitch = keepsPitch
            l.retime.speed = Property([100], keyframes: [Keyframe(time: 0, value: [150]), Keyframe(time: 2, value: [40]), Keyframe(time: 4, value: [120])])
            let (whole, id) = mixer([l], [a]), all = whole.mix(id, from: 0, count: 144000).left
            let (parts, id2) = mixer([l], [a])
            // Starting in the middle must give the same samples as playing there.
            for start in [96000, 0, 50001, 131] { let p = parts.mix(id2, from: start, count: 5000).left; for i in p.indices { XCTAssertEqual(p[i], all[start + i], accuracy: 1e-5); if abs(p[i] - all[start + i]) > 1e-5 { return } } }
        }
    }

    func testSplitClipSoundsTheSame() throws {
        let a = try file("tone.wav", seconds: 4, tone(440))
        let l = Layer(name: "A", content: .audio(a.id), duration: 4)
        var x = l, y = l
        x.outPoint = 1.5; y.id = UUID(); y.inPoint = 1.5
        let (m, id) = mixer([l], [a]), (s, id2) = mixer([x, y], [a])
        let one = m.mix(id, from: 70000, count: 4000).left, two = s.mix(id2, from: 70000, count: 4000).left
        for i in one.indices { XCTAssertEqual(one[i], two[i], accuracy: 2e-4) }
    }

    func testSpeedChangesPitchOnlyWhenAsked() throws {
        let a = try file("tone.wav", seconds: 8, tone(440))
        for speed in [50.0, 75, 150, 200, -100] {
            for keep in [true, false] {
                var l = Layer(name: "A", content: .audio(a.id), duration: 3)
                l.retime.mode = .speed; l.retime.speed = Property(speed); l.retime.preservesPitch = keep
                // Backwards playback starts from the middle of the file.
                if speed < 0 { l.retime.mode = .timeRemap; l.retime.remap = Property([6], keyframes: [Keyframe(time: 0, value: [6]), Keyframe(time: 3, value: [3])]) }
                let (m, id) = mixer([l], [a]), x = m.mix(id, from: 24000, count: 48000).left, hz = pitch(x)
                metric("tone 440 at \(speed)% \(keep ? "pitch kept" : "tape")", String(format: "%.2f Hz, level %.3f", hz, rms(x[...])))
                XCTAssertEqual(hz, keep ? 440 : 440 * abs(speed) / 100, accuracy: keep ? 4 : 1)
                XCTAssertEqual(rms(x[...]), 0.3536, accuracy: 0.03)
            }
        }
    }

    /// A click must come out exactly where it was, also after AAC compression and rate conversion.
    func testClicksStayInPlace() throws {
        for (aac, name) in [(false, "click.wav"), (true, "click.m4a")] {
            let a = try file(name, seconds: 3, aac: aac) { t in abs(t - 1.5) < 0.0005 ? (0.9, 0.9) : (0, 0) }
            var l = Layer(name: "A", content: .audio(a.id), startTime: 0.5, duration: 3)
            var (m, id) = mixer([l], [a])
            func place() -> Double { let x = m.mix(id, from: 0, count: 192000).left; return Double(x.indices.max { abs(x[$0]) < abs(x[$1]) }!) / AudioFormat.rate }
            metric("click placement \(name)", String(format: "%.4f s, expected 2.0000", place()))
            XCTAssertEqual(place(), 2, accuracy: 0.002)
            l.retime.mode = .speed; l.retime.speed = Property(150); l.retime.preservesPitch = false
            (m, id) = mixer([l], [a])
            XCTAssertEqual(place(), 1.5, accuracy: 0.002)
            // Pitch keeping may shift a click by at most one search step.
            l.retime.preservesPitch = true
            (m, id) = mixer([l], [a])
            XCTAssertEqual(place(), 1.5, accuracy: 0.03)
        }
    }

    func testNestedCompositionsAndLimiter() throws {
        let a = try file("tone.wav", seconds: 4, tone(440, 0.9)), layer = Layer(name: "A", content: .audio(a.id), duration: 4)
        var inner = Composition(name: "Inner", width: 100, height: 100, fps: 30, duration: 4)
        inner.layers = [layer]
        var outer = Composition(name: "Outer", width: 100, height: 100, fps: 30, duration: 4)
        outer.layers = [Layer(name: "N", content: .composition(inner.id), startTime: 0.5, duration: 3)]
        var p = Project(name: "Nested", composition: outer)
        p.compositions.append(inner); p.assets = [a]
        let m = AudioMixer(project: p, mediaFolder: folder), direct = m.mix(inner.id, from: 20000, count: 20000).left, through = m.mix(outer.id, from: 44000, count: 20000).left
        for i in stride(from: 0, to: direct.count, by: 7) { XCTAssertEqual(direct[i], through[i], accuracy: 1e-5) }
        var loud = Composition(name: "Loud", width: 100, height: 100, fps: 30, duration: 4)
        loud.layers = (0..<4).map { _ in var l = layer; l.id = UUID(); return l }
        p.compositions.append(loud); m.project = p
        let x = m.mix(loud.id, from: 48000, count: 48000).left
        XCTAssertLessThanOrEqual(x.map { abs($0) }.max()!, 1)
    }

    /// Synthetic drums at known tempos.
    func testBeatDetection() throws {
        for bpm in [84.0, 100, 128, 140, 174] {
            let beat = 60 / bpm, offset = 0.21
            var seed: UInt32 = 5
            func noise() -> Double { seed = seed &* 1664525 &+ 1013904223; return Double(seed >> 8) / Double(1 << 23) - 1 }
            let a = try file("drums\(Int(bpm)).wav", seconds: 24) { t in
                guard t >= offset else { return (0, 0) }
                let k = ((t - offset) / beat).rounded(.down), x = t - offset - k * beat, h = (t - offset).truncatingRemainder(dividingBy: beat / 2)
                let kick = Int(k) % 2 == 0 ? sin(2 * .pi * (50 * x + 6 * (1 - exp(-x * 30)))) * exp(-x * 14) : 0, snare = Int(k) % 2 == 1 ? noise() * exp(-x * 22) * 0.5 : 0
                let hat = noise() * exp(-h * 90) * 0.12, pad = 0.06 * sin(2 * .pi * 220 * t), v = Float(0.7 * kick + snare + hat + pad)
                return (v, v)
            }
            let start = Date(), r = BeatDetector.analyse(try AudioStore(folder: folder.appendingPathComponent("cache")).clip(folder.appendingPathComponent(a.fileName)))
            let errors = r.beats.map { t -> Double in let q = ((t - offset) / beat).rounded(); return t - offset - q * beat }.sorted()
            let median = errors.isEmpty ? 9 : errors[errors.count / 2]
            metric("beats at \(bpm)", String(format: "found %.2f bpm, %d beats, median offset %.1f ms, confidence %.2f, %.0f ms", r.bpm, r.beats.count, median * 1000, r.confidence, Date().timeIntervalSince(start) * 1000))
            // Half and double time are the same pulse to a listener, but the common range should give the real one.
            XCTAssertEqual(r.bpm, bpm, accuracy: 0.6, "\(bpm)")
            XCTAssertLessThan(abs(median), 0.012, "\(bpm)")
            XCTAssertGreaterThan(r.beats.count, Int(22 / beat * 0.9))
        }
    }

    func testMeterFollowsTheSound() throws {
        let a = try file("bass.wav", seconds: 4) { t in t < 2 ? (Float(0.8 * sin(2 * .pi * 60 * t)), Float(0.8 * sin(2 * .pi * 60 * t))) : (Float(0.8 * sin(2 * .pi * 8000 * t)), Float(0.8 * sin(2 * .pi * 8000 * t))) }
        let (m, id) = mixer([Layer(name: "A", content: .audio(a.id), duration: 4)], [a])
        let low = m.spectrum(at: 1, bands: 24, comp: id, layer: nil), high = m.spectrum(at: 3, bands: 24, comp: id, layer: nil)
        XCTAssertGreaterThan(low[1], 0.8); XCTAssertLessThan(low[20], 0.2)
        XCTAssertGreaterThan(high[21], 0.8); XCTAssertLessThan(high[2], 0.2)
        XCTAssertGreaterThan(m.amplitude(at: 1, comp: id, layer: nil), 0.8)
        XCTAssertEqual(m.waveform(at: 1, count: 100, comp: id, layer: nil).count, 100)
        let peaks = try AudioStore(folder: folder.appendingPathComponent("cache")).clip(folder.appendingPathComponent("bass.wav")).waveform()
        XCTAssertEqual(peaks.peak(from: 0.5, to: 1.5), 0.8, accuracy: 0.02)
        XCTAssertEqual(peaks.peak(from: 5, to: 6), 0)
    }
}
