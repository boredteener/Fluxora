import Accelerate
import Foundation
import FluxoraCore

/// Mixes the sound of a composition. Preview, export and audio reactive effects all read from here, and any part can be
/// asked for in any order with the same result, so what you hear while editing is what gets exported.
public final class AudioMixer: AudioMeter {
    private static let join = 64
    private static let block = 256
    private let lock = NSRecursiveLock()
    private let store: AudioStore
    private var mediaFolder: URL
    private var current: Project
    private lazy var engine = ExpressionEngine()
    private var evaluators: [UUID: Evaluator] = [:]
    private var nested: [UUID: CompositionSource] = [:]
    private var stretchers: [String: Stretcher] = [:]
    private var levels: [String: Double] = [:]
    private var bands: [String: [Float]] = [:]
    private lazy var analyser = SpectrumAnalyser(log2n: 11)
    private var failures: [UUID: String] = [:]

    public init(project: Project, mediaFolder: URL, store: AudioStore = .shared) { current = project; self.mediaFolder = mediaFolder; self.store = store }

    public var project: Project {
        get { lock.lock(); defer { lock.unlock() }; return current }
        set {
            lock.lock(); defer { lock.unlock() }
            current = newValue
            evaluators.removeAll(); nested.removeAll(); levels.removeAll(); bands.removeAll()
            if stretchers.count > 24 { stretchers.removeAll() }
        }
    }

    /// Files whose sound could not be read, with the reason.
    public var problems: [UUID: String] { lock.lock(); defer { lock.unlock() }; return failures }

    /// Decodes everything a composition needs, so playback can start without a pause.
    public func prepare(_ comp: UUID) {
        var visited = Set<UUID>(), stack = [comp]
        let p = project
        while let id = stack.popLast() {
            guard visited.insert(id).inserted, let c = p.composition(id) else { continue }
            for layer in c.layers where !layer.audio.isMuted {
                if case .composition(let next) = layer.content { stack.append(next) }
                else if let asset = Self.soundAsset(layer, p) { _ = try? store.clip(mediaFolder.appendingPathComponent(asset.fileName)) }
            }
        }
    }

    private static func soundAsset(_ layer: Layer, _ p: Project) -> Asset? {
        switch layer.content {
        case .audio(let id): return p.asset(id)
        case .video(let id): return p.asset(id).flatMap { $0.hasAudio ? $0 : nil }
        default: return nil
        }
    }

    // MARK: Mixing

    /// The finished mix, limited so that loud passages bend instead of clipping.
    public func mix(_ comp: UUID, from start: Int, count: Int) -> (left: [Float], right: [Float]) {
        var l = [Float](repeating: 0, count: count), r = l
        guard count > 0 else { return (l, r) }
        lock.lock()
        l.withUnsafeMutableBufferPointer { a in r.withUnsafeMutableBufferPointer { b in add(comp, start, count, a.baseAddress!, b.baseAddress!, depth: 0, only: nil) } }
        lock.unlock()
        for i in 0..<count { l[i] = Self.limited(l[i]); r[i] = Self.limited(r[i]) }
        return (l, r)
    }

    @inline(__always) static func limited(_ x: Float) -> Float {
        let a = abs(x)
        return a <= 0.9 ? x : (x < 0 ? -1 : 1) * (0.9 + 0.1 * tanh((a - 0.9) * 10))
    }

    private func evaluator(_ id: UUID) -> Evaluator? {
        if let e = evaluators[id] { return e }
        guard let c = current.composition(id) else { return nil }
        let e = Evaluator(project: current, comp: c, engine: engine)
        evaluators[id] = e
        return e
    }

    fileprivate func add(_ comp: UUID, _ start: Int, _ count: Int, _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, depth: Int, only: UUID?) {
        guard depth < 8, let ev = evaluator(comp) else { return }
        let c = ev.comp, from = max(start, 0), to = min(start + count, AudioFormat.frame(c.duration))
        guard to > from else { return }
        let solo = c.layers.contains(where: \.isSolo)
        for layer in c.layers {
            if let only { guard layer.id == only else { continue } } else if layer.audio.isMuted || (solo && !layer.isSolo) { continue }
            guard let source = source(layer, depth) else { continue }
            add(layer, source, ev, from, to, l + (from - start), r + (from - start))
        }
    }

    private func source(_ layer: Layer, _ depth: Int) -> SampleSource? {
        if case .composition(let id) = layer.content {
            if let s = nested[id] { return s }
            guard let c = current.composition(id) else { return nil }
            let s = CompositionSource(self, id, frames: AudioFormat.frame(c.duration), depth: depth + 1)
            nested[id] = s
            return s
        }
        guard let asset = Self.soundAsset(layer, current) else { return nil }
        do { return try store.clip(mediaFolder.appendingPathComponent(asset.fileName)) } catch { failures[asset.id] = error.localizedDescription; return nil }
    }

    private func add(_ layer: Layer, _ source: SampleSource, _ ev: Evaluator, _ start: Int, _ end: Int, _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>) {
        // Each clip runs a moment past its end while the next one fades in. Two halves of a split clip add up to the
        // original exactly, and cuts between different sounds do not click.
        let first = AudioFormat.frame(layer.inPoint), last = AudioFormat.frame(layer.outPoint), from = max(start, first), to = min(end, last + Self.join)
        guard to > from, last > first else { return }
        let n = to - from, origin = AudioFormat.frame(layer.startTime), map = ev.retimeMap(layer)
        var a = [Float](repeating: 0, count: n), b = a
        a.withUnsafeMutableBufferPointer { pa in b.withUnsafeMutableBufferPointer { pb in
            let x = pa.baseAddress!, y = pb.baseAddress!
            if layer.retime.mode == .off { source.read(from - origin, n, x, y) }
            else if layer.retime.preservesPitch { stretcher(layer, source, map, first: first - origin).read(from - origin, n, x, y) }
            else { Varispeed.read(source, map, from - origin, n, x, y) }

            var i = from
            while i < to {
                let k = i.quotient(Self.block), next = min((k + 1) * Self.block, to), g0 = gain(layer, ev, k * Self.block), g1 = gain(layer, ev, (k + 1) * Self.block)
                let step = 1 / Float(Self.block)
                for j in i..<next {
                    let f = Float(j - k * Self.block) * step
                    var m: Float = 1
                    if j < first + Self.join { m = (Float(j - first) + 0.5) / Float(Self.join) }
                    if j >= last { m *= 1 - (Float(j - last) + 0.5) / Float(Self.join) }
                    l[j - start] += x[j - from] * m * (g0.left + (g1.left - g0.left) * f)
                    r[j - start] += y[j - from] * m * (g0.right + (g1.right - g0.right) * f)
                }
                i = next
            }
        } }
    }

    private func gain(_ layer: Layer, _ ev: Evaluator, _ frame: Int) -> (left: Float, right: Float) {
        let t = Double(frame) / AudioFormat.rate, s = layer.audio, db = ev.scalar(s.level, layer, at: t)
        var g = db <= -60 ? 0 : pow(10, min(db, 24) / 20)
        if s.fadeIn > 0 { g *= sin(min(max((t - layer.inPoint) / s.fadeIn, 0), 1) * .pi / 2) }
        if s.fadeOut > 0 { g *= sin(min(max((layer.outPoint - t) / s.fadeOut, 0), 1) * .pi / 2) }
        // Turning towards one side fades the other, and the middle leaves the sound untouched.
        let p = min(max(ev.scalar(s.pan, layer, at: t) / 100, -1), 1)
        return (Float(g * (p > 0 ? cos(p * .pi / 2) : 1)), Float(g * (p < 0 ? cos(p * .pi / 2) : 1)))
    }

    private func stretcher(_ layer: Layer, _ source: SampleSource, _ map: RetimeMap, first: Int) -> Stretcher {
        let key = "\(layer.id)|\(layer.retime.hashValue)|\(layer.content.hashValue)|\(first)"
        if let s = stretchers[key], s.source === source { return s }
        let s = Stretcher(source, map, first: first)
        stretchers[key] = s
        return s
    }

    // MARK: Measuring

    /// Samples of one layer, or of the whole mix, in mono.
    private func mono(_ comp: UUID, _ layer: UUID?, _ start: Int, _ count: Int) -> [Float] {
        var l = [Float](repeating: 0, count: count), r = l, half = Float(0.5)
        l.withUnsafeMutableBufferPointer { a in r.withUnsafeMutableBufferPointer { b in add(comp, start, count, a.baseAddress!, b.baseAddress!, depth: 0, only: layer) } }
        vDSP_vasm(l, 1, r, 1, &half, &l, 1, vDSP_Length(count))
        return l
    }

    public func amplitude(at time: Double, comp: UUID, layer: UUID?) -> Double {
        lock.lock(); defer { lock.unlock() }
        let start = AudioFormat.frame(time) - 1024, key = "\(comp)|\(layer?.uuidString ?? "")|\(start)"
        if let v = levels[key] { return v }
        var rms: Float = 0
        let x = mono(comp, layer, start, 2048)
        vDSP_rmsqv(x, 1, &rms, 2048)
        let v = min(Double(rms) * 2.8, 1)
        if levels.count > 4000 { levels.removeAll() }
        levels[key] = v
        return v
    }

    public func spectrum(at time: Double, bands count: Int, comp: UUID, layer: UUID?) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        guard count > 0 else { return [] }
        let start = AudioFormat.frame(time) - 1024, key = "\(comp)|\(layer?.uuidString ?? "")|\(start)|\(count)"
        if let v = bands[key] { return v }
        let m = analyser.magnitudes(mono(comp, layer, start, 2048)), width = AudioFormat.rate / 2048
        let v = (0..<count).map { i -> Float in
            let lo = 40 * pow(400, Double(i) / Double(count)), hi = 40 * pow(400, Double(i + 1) / Double(count))
            let a = max(1, Int((lo / width).rounded())), b = min(max(Int((hi / width).rounded()), a + 1), m.count)
            let top = Double(m[a..<b].max() ?? 0), tilt = 3 * log2(max((lo * hi).squareRoot(), 60) / 200)
            // Music gets quieter towards the top, so higher bands are lifted to move as much as the bass.
            return Float(min(max((20 * log10(top + 1e-7) + tilt + 50) / 44, 0), 1))
        }
        if bands.count > 600 { bands.removeAll() }
        bands[key] = v
        return v
    }

    public func waveform(at time: Double, count: Int, comp: UUID, layer: UUID?) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        guard count > 0 else { return [] }
        let window = 2048, x = mono(comp, layer, AudioFormat.frame(time) - window, window * 2)
        // Starting on a rising edge keeps the drawn wave from jumping around, like the trigger of an oscilloscope.
        var begin = window / 2
        for i in 1..<window where x[i - 1] <= 0 && x[i] > 0 { begin = i; break }
        return (0..<count).map { x[min(begin + $0 * window / count, x.count - 1)] }
    }
}

private extension Int {
    /// Division that rounds down for negative numbers too.
    func quotient(_ d: Int) -> Int { self >= 0 ? self / d : -((-self + d - 1) / d) }
}

/// A composition used as a layer inside another one.
private final class CompositionSource: SampleSource {
    private static let chunk = 8192
    let frames: Int
    private unowned let mixer: AudioMixer
    private let id: UUID
    private let depth: Int
    private var chunks: [Int: (left: [Float], right: [Float])] = [:]
    private var order: [Int] = []

    init(_ mixer: AudioMixer, _ id: UUID, frames: Int, depth: Int) { self.mixer = mixer; self.id = id; self.frames = frames; self.depth = depth }

    private func samples(_ k: Int) -> (left: [Float], right: [Float]) {
        if let c = chunks[k] { return c }
        var l = [Float](repeating: 0, count: Self.chunk), r = l
        l.withUnsafeMutableBufferPointer { a in r.withUnsafeMutableBufferPointer { b in mixer.add(id, k * Self.chunk, Self.chunk, a.baseAddress!, b.baseAddress!, depth: depth, only: nil) } }
        chunks[k] = (l, r); order.append(k)
        if order.count > 64 { chunks[order.removeFirst()] = nil }
        return (l, r)
    }

    func read(_ start: Int, _ count: Int, _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>) {
        var i = 0
        while i < count {
            let p = start + i
            guard p >= 0, p < frames else { left[i] = 0; right[i] = 0; i += 1; continue }
            let k = p / Self.chunk, o = p - k * Self.chunk, n = min(count - i, Self.chunk - o, frames - p), c = samples(k)
            for j in 0..<n { left[i + j] = c.left[o + j]; right[i + j] = c.right[o + j] }
            i += n
        }
    }
}

/// Speed changes that also change the pitch, like a tape machine.
enum Varispeed {
    private static let grid = 64

    static func read(_ source: SampleSource, _ map: RetimeMap, _ start: Int, _ count: Int, _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>) {
        var i = 0
        while i < count {
            let p = start + i, k = p.quotient(grid), next = min((k + 1) * grid - start, count)
            let s0 = map.rawSourceTime(Double(k * grid) / AudioFormat.rate) * AudioFormat.rate, s1 = map.rawSourceTime(Double((k + 1) * grid) / AudioFormat.rate) * AudioFormat.rate
            let rate = (s1 - s0) / Double(grid), width = max(abs(rate), 1), reach = Int(width.rounded(.up)) + 2
            let low = Int(min(s0, s1).rounded(.down)) - reach, n = Int(abs(s1 - s0).rounded(.up)) + reach * 2 + 2
            // Nothing moves, so there is nothing to hear.
            let x = min(max(abs(rate) / 0.05, 0), 1), quiet = Float(x * x * (3 - 2 * x))
            guard quiet > 0, n < 1 << 20 else { for j in i..<next { l[j] = 0; r[j] = 0 }; i = next; continue }
            var a = [Float](repeating: 0, count: n), b = a
            source.read(low, n, &a, &b)
            for j in i..<next {
                let q = s0 + rate * Double(start + j - k * grid) - Double(low), c = Int(q), f = Float(q - Double(c))
                if width <= 1 {
                    l[j] = curve(a[c - 1], a[c], a[c + 1], a[c + 2], f) * quiet
                    r[j] = curve(b[c - 1], b[c], b[c + 1], b[c + 2], f) * quiet
                } else {
                    // Fast playback averages neighbouring samples, otherwise high tones would fold back as noise.
                    var sl: Float = 0, sr: Float = 0, sum: Float = 0
                    let m = reach - 1
                    for o in -m...m where c + o >= 0 && c + o < n {
                        let w = 1 - abs(Float(o) - f) / Float(width)
                        if w > 0 { sl += a[c + o] * w; sr += b[c + o] * w; sum += w }
                    }
                    l[j] = sl / max(sum, 1e-6) * quiet; r[j] = sr / max(sum, 1e-6) * quiet
                }
            }
            i = next
        }
    }

    /// Catmull-Rom curve through four samples.
    @inline(__always) private static func curve(_ a: Float, _ b: Float, _ c: Float, _ d: Float, _ t: Float) -> Float {
        let p = c - a, q = 2 * a - 5 * b + 4 * c - d, s = 3 * (b - c) + d - a
        return b + 0.5 * t * (p + t * (q + t * s))
    }
}

/// Speed changes that keep the pitch. The sound is cut into short overlapping grains, and each grain is moved slightly
/// to where its wave lines up with the one before (WSOLA). Grain positions are remembered, so jumping around in time gives the same
/// result as playing through.
final class Stretcher {
    private static let hop = 1024
    private static let search = 600
    private static let step = 4
    private struct Grain { var center: Int; var direction: Int; var gain: Float }

    let source: SampleSource
    private let map: RetimeMap
    private let firstGrain: Int
    private var grains: [Grain] = []
    private let window: [Float]

    init(_ source: SampleSource, _ map: RetimeMap, first: Int) {
        self.source = source; self.map = map
        firstGrain = first.quotient(Self.hop) - 1
        // Neighbouring windows add up to exactly one.
        window = (0..<Self.hop * 2).map { Float(0.5 - 0.5 * cos(Double($0) * .pi / Double(Stretcher.hop))) }
    }

    private func grain(_ n: Int) -> Grain {
        while grains.count <= n - firstGrain {
            let k = firstGrain + grains.count, t = Double(k * Self.hop) / AudioFormat.rate, rate = map.rate(t), wanted = Int((map.rawSourceTime(t) * AudioFormat.rate).rounded())
            let x = min(max(abs(rate) / 0.12, 0), 1), d = rate < 0 ? -1 : 1
            var g = Grain(center: wanted, direction: d, gain: Float(x * x * (3 - 2 * x)))
            if let last = grains.last, last.direction == d, last.gain > 0, g.gain > 0 { g.center = best(near: wanted, following: last.center + d * Self.hop, d) }
            grains.append(g)
        }
        return grains[n - firstGrain]
    }

    /// Position near `wanted` whose sound continues most naturally from the grain before.
    private func best(near wanted: Int, following natural: Int, _ d: Int) -> Int {
        if abs(natural - wanted) <= 2 { return natural }
        let s = Self.search, h = Self.hop
        // The overlapping half lies before the centre in playing direction.
        let low = d > 0 ? wanted - h - s : wanted - s, other = d > 0 ? natural - h : natural
        let area = mono(low, h + 2 * s), model = mono(other, h)
        func correlate(_ stride: Int, _ offsets: StrideThrough<Int>) -> Int {
            var top = -Float.infinity, at = s
            for o in offsets {
                var dot: Float = 0, energy: Float = 0
                let n = vDSP_Length(h / stride)
                area.withUnsafeBufferPointer { p in
                    vDSP_dotpr(p.baseAddress! + o, stride, model, stride, &dot, n)
                    vDSP_svesq(p.baseAddress! + o, stride, &energy, n)
                }
                let score = dot / (energy + 1e-4).squareRoot()
                if score > top { top = score; at = o }
            }
            return at
        }
        let rough = correlate(Self.step, stride(from: 0, through: 2 * s, by: Self.step))
        return wanted - s + correlate(1, stride(from: max(rough - 3, 0), through: min(rough + 3, 2 * s), by: 1))
    }

    private func mono(_ start: Int, _ n: Int) -> [Float] {
        var a = [Float](repeating: 0, count: n), b = a
        source.read(start, n, &a, &b)
        vDSP_vadd(a, 1, b, 1, &a, 1, vDSP_Length(n))
        return a
    }

    func read(_ start: Int, _ count: Int, _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>) {
        let h = Self.hop
        vDSP_vclr(l, 1, vDSP_Length(count)); vDSP_vclr(r, 1, vDSP_Length(count))
        var a = [Float](repeating: 0, count: h * 2), b = a
        for n in max(start.quotient(h), firstGrain)...max((start + count - 1).quotient(h) + 1, firstGrain) {
            let g = grain(n)
            guard g.gain > 0 else { continue }
            // Grain n covers one hop on either side of its centre.
            let begin = (n - 1) * h, from = max(start, begin), to = min(start + count, begin + 2 * h)
            guard to > from else { continue }
            if g.direction > 0 { source.read(g.center - h, 2 * h, &a, &b) } else { source.read(g.center - h + 1, 2 * h, &a, &b) }
            for i in from..<to {
                let k = i - begin, w = window[k] * g.gain, q = g.direction > 0 ? k : 2 * h - 1 - k
                l[i - start] += a[q] * w
                r[i - start] += b[q] * w
            }
        }
    }
}

/// Frequency content of a short piece of sound.
final class SpectrumAnalyser {
    let size: Int
    private let log2n: vDSP_Length
    private let setup: FFTSetup
    private var window: [Float]

    init(log2n: Int) {
        size = 1 << log2n
        self.log2n = vDSP_Length(log2n)
        setup = vDSP_create_fftsetup(vDSP_Length(log2n), FFTRadix(kFFTRadix2))!
        window = [Float](repeating: 0, count: size)
        vDSP_hann_window(&window, vDSP_Length(size), Int32(vDSP_HANN_DENORM))
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    /// Strength of each frequency. A full scale tone gives about 1.
    func magnitudes(_ x: [Float]) -> [Float] {
        let half = size / 2
        var input = [Float](repeating: 0, count: size), re = [Float](repeating: 0, count: half), im = re, out = re
        vDSP_vmul(x, 1, window, 1, &input, 1, vDSP_Length(min(size, x.count)))
        re.withUnsafeMutableBufferPointer { a in im.withUnsafeMutableBufferPointer { b in
            var split = DSPSplitComplex(realp: a.baseAddress!, imagp: b.baseAddress!)
            input.withUnsafeBytes { vDSP_ctoz($0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(half)) }
            vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
            // The first slot also carries the highest frequency, which is not needed.
            split.imagp[0] = 0
            vDSP_zvabs(&split, 1, &out, 1, vDSP_Length(half))
        } }
        // The transform doubles its result, and the window halves the level.
        var k = 2 / Float(size)
        vDSP_vsmul(out, 1, &k, &out, 1, vDSP_Length(half))
        return out
    }
}
