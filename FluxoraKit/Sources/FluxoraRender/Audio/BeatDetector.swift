import Accelerate
import Foundation

public struct BeatAnalysis: Codable, Hashable, Sendable {
    public struct Onset: Codable, Hashable, Sendable { public var time: Double; public var strength: Double }
    public var bpm = 0.0
    /// 0...1. How clearly the music repeats at this tempo.
    public var confidence = 0.0
    /// Source times of a steady beat.
    public var beats: [Double] = []
    /// Index of the first beat that starts a bar of four.
    public var firstDownbeat = 0
    /// Every sudden sound, strongest scaled to 1.
    public var onsets: [Onset] = []

    /// Onsets left after hiding the weaker ones. 0 keeps only the strongest hits, 1 keeps all.
    public func hits(sensitivity: Double) -> [Double] { onsets.filter { $0.strength >= pow(1 - min(max(sensitivity, 0), 1), 1.5) * 0.9 }.map(\.time) }
}

/// Finds the beat of a song on the device. Sudden rises in loudness across the spectrum give the hits, their repetition
/// gives the tempo, and a search for the best evenly spaced path through the hits gives the beats (after D. Ellis, 2007).
public enum BeatDetector {
    private static let hop = 480
    private static let perSecond = AudioFormat.rate / Double(hop)

    public static func analyse(_ clip: AudioClip, progress: ((Double) -> Bool)? = nil) -> BeatAnalysis {
        var out = BeatAnalysis()
        let count = clip.frames / hop
        guard count > 100 else { return out }
        let fft = SpectrumAnalyser(log2n: 11), n = fft.size, width = AudioFormat.rate / Double(n), bands = 36
        let edges = (0...bands).map { max(1, Int((30 * pow(16000.0 / 30, Double($0) / Double(bands)) / width).rounded())) }
        var flux = [Float](repeating: 0, count: count), bass = flux, before = [Float](repeating: 0, count: bands)
        var l = [Float](repeating: 0, count: n), r = l
        for i in 0..<count {
            if i % 500 == 0, progress?(Double(i) / Double(count)) == false { return out }
            clip.read(i * hop - n / 2, n, &l, &r)
            vDSP_vadd(l, 1, r, 1, &l, 1, vDSP_Length(n))
            let m = fft.magnitudes(l)
            var sum: Float = 0, low: Float = 0
            for b in 0..<bands {
                let a = edges[b], z = min(max(edges[b + 1], a + 1), m.count)
                var energy: Float = 0
                for k in a..<z { energy += m[k] }
                let v = log1p(energy * 300), rise = max(v - before[b], 0)
                before[b] = v
                sum += rise
                if b < 8 { low += rise }
            }
            flux[i] = i == 0 ? 0 : sum
            bass[i] = i == 0 ? 0 : low
        }

        // Only what stands out from its surroundings counts, so quiet and loud parts of a song are treated alike.
        let around = Int(perSecond * 0.4)
        var total = [Float](repeating: 0, count: count + 1)
        for i in 0..<count { total[i + 1] = total[i] + flux[i] }
        var env = (0..<count).map { i -> Float in
            let a = max(0, i - around), b = min(count, i + around + 1)
            return max(flux[i] - (total[b] - total[a]) / Float(b - a), 0)
        }
        var mean: Float = 0, deviation: Float = 0
        vDSP_normalize(env, 1, nil, 1, &mean, &deviation, vDSP_Length(count))
        guard deviation > 1e-5 else { return out }
        for i in env.indices { env[i] /= deviation }

        out.onsets = onsets(env)
        guard var (period, clarity) = tempo(env) else { return out }
        out.confidence = clarity
        var path = track(env, period)
        guard path.count > 3 else { return out }
        // Fast music is easily heard at half its tempo. When the moments halfway are hit about as hard as the beats, they are beats.
        if 60 * perSecond / (period / 2) <= 190 {
            func hit(_ i: Int) -> Double { Double(env[max(0, i - 3)..<min(count, i + 4)].max() ?? 0) }
            let strong = path.reduce(0) { $0 + hit($1) } / Double(path.count), middle = zip(path, path.dropFirst()).reduce(0) { $0 + hit(($1.0 + $1.1) / 2) } / Double(path.count - 1)
            if middle > strong * 0.55 { period /= 2; path = track(env, period) }
        }
        out.beats = path.map { refine(env, $0) }
        // The straight line that fits all beats gives a more exact tempo than any single gap.
        let k = Double(out.beats.count), mx = (k - 1) / 2, my = out.beats.reduce(0, +) / k
        var top = 0.0, bottom = 0.0
        for (i, t) in out.beats.enumerated() { top += (Double(i) - mx) * (t - my); bottom += (Double(i) - mx) * (Double(i) - mx) }
        out.bpm = 60 / (top / bottom)
        out.firstDownbeat = (0..<4).max { a, b in weight(bass, path, a) < weight(bass, path, b) } ?? 0
        return out
    }

    /// Analysis windows notice a sound a little before its attack reaches the middle.
    private static let lead = 0.008
    private static func refine(_ env: [Float], _ i: Int) -> Double {
        var x = Double(i)
        if i > 0, i < env.count - 1 {
            let a = Double(env[i - 1]), b = Double(env[i]), c = Double(env[i + 1]), d = a - 2 * b + c
            if d < -1e-9 { x += min(max(0.5 * (a - c) / d, -0.5), 0.5) }
        }
        return max(0, x / perSecond + lead)
    }

    private static func weight(_ bass: [Float], _ beats: [Int], _ phase: Int) -> Double {
        let picked = stride(from: phase, to: beats.count, by: 4).map { i in Double(bass[max(0, beats[i] - 2)..<min(bass.count, beats[i] + 3)].max() ?? 0) }
        return picked.isEmpty ? 0 : picked.reduce(0, +) / Double(picked.count)
    }

    private static func onsets(_ env: [Float]) -> [BeatAnalysis.Onset] {
        var found: [(Int, Float)] = []
        for i in 2..<(env.count - 2) where env[i] > 0.35 && env[i] >= env[i - 1] && env[i] > env[i + 1] && env[i] >= env[i - 2] && env[i] >= env[i + 2] {
            if let last = found.last, i - last.0 < 8 { if env[i] > last.1 { found[found.count - 1] = (i, env[i]) } } else { found.append((i, env[i])) }
        }
        let sorted = found.map(\.1).sorted(), top = sorted.isEmpty ? 1 : sorted[min(sorted.count - 1, sorted.count * 95 / 100)]
        return found.map { BeatAnalysis.Onset(time: refine(env, $0.0), strength: Double(min($0.1 / top, 1))) }
    }

    /// Frames between beats, preferring common tempos when several fit.
    private static func tempo(_ env: [Float]) -> (Double, Double)? {
        let longest = Int(perSecond * 2.2), n = env.count
        guard n > longest * 2 else { return nil }
        var r = [Double](repeating: 0, count: longest + 1)
        env.withUnsafeBufferPointer { p in
            for lag in 0...longest {
                var v: Float = 0
                vDSP_dotpr(p.baseAddress!, 1, p.baseAddress! + lag, 1, &v, vDSP_Length(n - lag))
                r[lag] = Double(v) / Double(n - lag)
            }
        }
        let mean = env.reduce(0) { $0 + Double($1) } / Double(n), floor = mean * mean
        func at(_ x: Double) -> Double { let i = Int(x), f = x - Double(i); return i + 1 <= longest ? r[i] * (1 - f) + r[i + 1] * f - floor : 0 }
        var best = 0.0, score = -Double.infinity
        for x in stride(from: perSecond * 0.27, through: perSecond * 1.1, by: 0.1) {
            let octaves = log2(x / (perSecond * 0.5)), prior = exp(-0.5 * octaves * octaves / 0.64), v = (at(x) + 0.5 * at(2 * x) + 0.25 * at(x / 2)) * prior
            if v > score { score = v; best = x }
        }
        guard best > 0, score > 0 else { return nil }
        return (best, min(max(at(best) / max(r[0] - floor, 1e-9) * 1.4, 0), 1))
    }

    private static func track(_ env: [Float], _ period: Double) -> [Int] {
        let n = env.count, reach = 100.0
        // A little blur lets a beat match hits that are played slightly early or late.
        let sigma = period / 32, half = Int((sigma * 3).rounded(.up)), kernel = (-half...half).map { Float(exp(-0.5 * Double($0 * $0) / (sigma * sigma))) }
        var soft = [Float](repeating: 0, count: n)
        for i in 0..<n { var s: Float = 0; for k in -half...half where i + k >= 0 && i + k < n { s += env[i + k] * kernel[k + half] }; soft[i] = s }
        let near = Int((period / 2).rounded()), far = Int((period * 2).rounded()), cost = (near...far).map { d -> Double in let q = log(Double(d) / period); return -reach * q * q }
        var score = [Double](repeating: 0, count: n), from = [Int](repeating: -1, count: n)
        for i in 0..<n {
            var top = 0.0, at = -1
            if i >= near { for d in near...min(far, i) { let v = score[i - d] + cost[d - near]; if v > top { top = v; at = i - d } } }
            score[i] = Double(soft[i]) + top; from[i] = at
        }
        guard var i = (max(0, n - far)..<n).max(by: { score[$0] < score[$1] }) else { return [] }
        var beats = [i]
        while from[i] >= 0 { i = from[i]; beats.append(i) }
        beats.reverse()
        // Silence before and after the music has no beat.
        let typical = beats.map { Double(soft[$0]) }.reduce(0, +) / Double(beats.count) * 0.25
        while let f = beats.first, Double(soft[f]) < typical { beats.removeFirst() }
        while let l = beats.last, Double(soft[l]) < typical { beats.removeLast() }
        return beats
    }
}
