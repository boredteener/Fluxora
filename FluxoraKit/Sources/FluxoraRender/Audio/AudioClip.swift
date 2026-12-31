import Accelerate
import AVFoundation
import Foundation
import FluxoraCore

public enum AudioFormat {
    /// Everything is mixed at this rate, whatever the source files use.
    public static let rate = 48000.0
    public static func frame(_ seconds: Double) -> Int { Int((seconds * rate).rounded()) }
}

/// Anything the mixer can read samples from. Positions outside the source are silent.
protocol SampleSource: AnyObject {
    var frames: Int { get }
    func read(_ start: Int, _ count: Int, _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>)
}

/// One decoded file: 16 bit stereo on disk, mapped into memory. The system can drop those pages at any time, so
/// long songs cost almost no RAM.
public final class AudioClip: SampleSource, @unchecked Sendable {
    public let frames: Int
    private let data: Data
    private let peakLock = NSLock()
    private var peaks: WaveformPeaks?

    init(file: URL) throws {
        data = try Data(contentsOf: file, options: .alwaysMapped)
        frames = data.count / 4
    }

    public var duration: Double { Double(frames) / AudioFormat.rate }

    func read(_ start: Int, _ count: Int, _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>) {
        guard count > 0 else { return }
        let a = min(max(start, 0), frames), b = min(max(start + count, 0), frames)
        guard b > a else { vDSP_vclr(left, 1, vDSP_Length(count)); vDSP_vclr(right, 1, vDSP_Length(count)); return }
        let before = a - start, n = b - a, after = count - before - n
        if before > 0 { vDSP_vclr(left, 1, vDSP_Length(before)); vDSP_vclr(right, 1, vDSP_Length(before)) }
        if after > 0 { vDSP_vclr(left + before + n, 1, vDSP_Length(after)); vDSP_vclr(right + before + n, 1, vDSP_Length(after)) }
        data.withUnsafeBytes { raw in
            guard let p = raw.bindMemory(to: Int16.self).baseAddress else { return }
            var k = Float(1) / 32768
            vDSP_vflt16(p + a * 2, 2, left + before, 1, vDSP_Length(n))
            vDSP_vflt16(p + a * 2 + 1, 2, right + before, 1, vDSP_Length(n))
            vDSP_vsmul(left + before, 1, &k, left + before, 1, vDSP_Length(n))
            vDSP_vsmul(right + before, 1, &k, right + before, 1, vDSP_Length(n))
        }
    }

    /// Loudest sample per slice, for drawing the waveform.
    public func waveform() -> WaveformPeaks {
        peakLock.lock(); defer { peakLock.unlock() }
        if let p = peaks { return p }
        let p = WaveformPeaks(self)
        peaks = p
        return p
    }
}

/// Waveform outline at several zoom levels.
public struct WaveformPeaks: Sendable {
    static let slice = 128
    /// Each level covers eight times more time per value than the one before.
    let levels: [[UInt8]]

    init(_ clip: AudioClip) {
        let chunk = Self.slice * 512, total = (clip.frames + Self.slice - 1) / Self.slice
        var first = [UInt8](repeating: 0, count: total), l = [Float](repeating: 0, count: chunk), r = l
        for start in stride(from: 0, to: clip.frames, by: chunk) {
            clip.read(start, chunk, &l, &r)
            for i in 0..<512 where start / Self.slice + i < total {
                var a: Float = 0, b: Float = 0
                l.withUnsafeBufferPointer { vDSP_maxmgv($0.baseAddress! + i * Self.slice, 1, &a, vDSP_Length(Self.slice)) }
                r.withUnsafeBufferPointer { vDSP_maxmgv($0.baseAddress! + i * Self.slice, 1, &b, vDSP_Length(Self.slice)) }
                first[start / Self.slice + i] = UInt8(min(max(a, b), 1) * 255)
            }
        }
        var all = [first]
        while let last = all.last, last.count > 64 { all.append(stride(from: 0, to: last.count, by: 8).map { last[$0..<min($0 + 8, last.count)].max() ?? 0 }) }
        levels = all
    }

    /// Loudest value 0...1 between two source times.
    public func peak(from a: Double, to b: Double) -> Float {
        let lo = min(a, b) * AudioFormat.rate / Double(Self.slice), hi = max(a, b) * AudioFormat.rate / Double(Self.slice)
        var level = 0, size = 1.0
        while level + 1 < levels.count, (hi - lo) / size > 16 { level += 1; size *= 8 }
        let values = levels[level], i = Int((lo / size).rounded(.down)), j = max(Int((hi / size).rounded(.up)), i + 1)
        guard i < values.count, j > 0 else { return 0 }
        return Float(values[max(i, 0)..<min(j, values.count)].max() ?? 0) / 255
    }
}

/// Decodes files once and keeps the result in the caches folder, where the system may clear it when space runs low.
public final class AudioStore: @unchecked Sendable {
    public static let shared = AudioStore()
    private let folder: URL
    private let lock = NSLock(), decoding = NSLock()
    private var open: [String: AudioClip] = [:]
    private var failed: [String: Error] = [:]
    private let limit: Int64 = 1_500_000_000

    init(folder: URL? = nil) {
        self.folder = folder ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Fluxora/Audio")
        try? FileManager.default.createDirectory(at: self.folder, withIntermediateDirectories: true)
    }

    private func key(_ url: URL) -> String {
        let a = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (a?[.size] as? NSNumber)?.int64Value ?? 0, date = (a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(url.lastPathComponent)-\(size)-\(Int(date))"
    }

    /// The clip if it can be used right away.
    public func ready(_ url: URL) -> AudioClip? {
        lock.lock(); defer { lock.unlock() }
        return open[key(url)]
    }

    /// Opens a file, decoding it first if needed. Call this away from the main thread.
    public func clip(_ url: URL) throws -> AudioClip {
        let k = key(url)
        func known() throws -> AudioClip? {
            lock.lock(); defer { lock.unlock() }
            if let e = failed[k] { throw e }
            return open[k]
        }
        if let c = try known() { return c }
        decoding.lock(); defer { decoding.unlock() }
        if let c = try known() { return c }
        let file = folder.appendingPathComponent(k + ".pcm")
        do {
            if !FileManager.default.fileExists(atPath: file.path) {
                trim()
                let part = folder.appendingPathComponent(k + ".part")
                try? FileManager.default.removeItem(at: part)
                do { try Self.decode(url, to: part) } catch { try? FileManager.default.removeItem(at: part); throw error }
                try FileManager.default.moveItem(at: part, to: file)
            }
            let c = try AudioClip(file: file)
            lock.lock(); open[k] = c; lock.unlock()
            return c
        } catch {
            lock.lock(); failed[k] = error; lock.unlock()
            throw error
        }
    }

    /// Forgets open files and earlier failures.
    public func reset() { lock.lock(); open.removeAll(); failed.removeAll(); lock.unlock() }

    /// Removes the oldest decoded files once they take too much room. Files in use stay readable until closed.
    private func trim() {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? []).compactMap { u -> (URL, Int64, Date)? in
            guard let v = try? u.resourceValues(forKeys: keys) else { return nil }
            return (u, Int64(v.fileSize ?? 0), v.contentModificationDate ?? .distantPast)
        }.sorted { $0.2 < $1.2 }
        var total = files.reduce(0) { $0 + $1.1 }
        for f in files where total > limit { try? FileManager.default.removeItem(at: f.0); total -= f.1 }
    }

    /// Converts the first audio track to 48 kHz stereo. Samples are placed by their time stamps, so sound that starts
    /// late or has gaps stays in step with the picture.
    private static func decode(_ url: URL, to file: URL) throws {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]), name = url.lastPathComponent
        let tracks = try waitFor { try await asset.loadTracks(withMediaType: .audio) }
        guard let track = tracks.first else { throw MediaError.noAudio(name) }
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: AudioFormat.rate, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false, AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size),
        ]
        let reader = try AVAssetReader(asset: asset), output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? MediaError.decoding(name) }
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else { throw MediaError.decoding(name) }
        let out = try FileHandle(forWritingTo: file)
        defer { try? out.close() }
        var written = 0
        while let sample = output.copyNextSampleBuffer() {
            try autoreleasepool {
                let n = CMSampleBufferGetNumSamples(sample), t = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                guard n > 0, let block = CMSampleBufferGetDataBuffer(sample) else { return }
                var bytes = Data(count: n * 4)
                let status = bytes.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: n * 4, destination: $0.baseAddress!) }
                guard status == noErr else { throw MediaError.decoding(name) }
                let place = t.isFinite ? AudioFormat.frame(t) : written
                if place > written + 32 {
                    // Silence is written in pieces, because a late start can be minutes long.
                    var gap = min(place - written, Int(AudioFormat.rate) * 7200)
                    while gap > 0 { let m = min(gap, 65536); try out.write(contentsOf: Data(count: m * 4)); gap -= m; written += m }
                } else if place < written - 32 {
                    let drop = min(written - place, n)
                    bytes = bytes.subdata(in: drop * 4..<n * 4)
                }
                try out.write(contentsOf: bytes)
                written += bytes.count / 4
            }
        }
        if reader.status == .failed { throw reader.error ?? MediaError.decoding(name) }
        guard written > 0 else { throw MediaError.noAudio(name) }
    }
}
