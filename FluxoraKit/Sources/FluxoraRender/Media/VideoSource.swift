import AVFoundation
import CoreVideo
import Foundation

public enum MediaError: LocalizedError {
    case unreadable(String)
    case noVideo(String)
    case noAudio(String)
    case decoding(String)

    public var errorDescription: String? {
        switch self {
        case .unreadable(let n): return "\(n) can't be opened. The file may be damaged or in a format this device doesn't support."
        case .noVideo(let n): return "\(n) has no video track."
        case .noAudio(let n): return "\(n) has no sound."
        case .decoding(let m): return "The video could not be decoded: \(m)"
        }
    }
}

/// Turns times inside a file into times on its track. The two differ when frames are stored out of order, which most encoders do,
/// and when a clip was trimmed without encoding it again, as Photos does.
struct TrackClock {
    /// Stretch of the file and where it plays.
    private let parts: [(from: CMTimeRange, to: CMTimeRange)]

    init(_ track: AVAssetTrack) throws {
        let maps: [CMTimeMapping] = try waitFor { try await track.load(.segments).filter { !$0.isEmpty }.map(\.timeMapping) }
        parts = maps.map { ($0.source, $0.target) }.filter { $0.0.duration.seconds > 0 }
    }

    /// Distance from file time to track time where playback starts.
    var offset: CMTime { parts.first.map { $0.to.start - $0.from.start } ?? .zero }

    /// When a frame that lasts from `a` to `b` inside the file is on screen. Empty for frames that were trimmed away.
    func shown(_ a: Double, _ b: Double) -> [ClosedRange<Double>] {
        guard !parts.isEmpty else { return [a...max(a, b)] }
        return parts.compactMap { p in
            let s = p.from.start.seconds, e = p.from.end.seconds, t = p.to.start.seconds, k = p.to.duration.seconds / p.from.duration.seconds
            guard b > s + 1e-5, a < e - 1e-5 else { return nil }
            let low = t + (max(a, s) - s) * k
            return low...max(low, t + (min(b, e) - s) * k)
        }
    }
}

/// What a video file contains. Read once when it is imported and stored next to it.
public struct VideoInfo: Codable, Sendable {
    /// Start of every frame in seconds, in order. Handles variable frame rate without drift.
    public var times: [Double]
    public var duration: Double
    public var width: Int
    public var height: Int
    public var rotation: FrameRotation
    public var fps: Double
    public var hasAudio: Bool
    public var isHDR: Bool
    public var hasAlpha: Bool

    public static func read(_ url: URL) throws -> VideoInfo {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]), name = url.lastPathComponent
        guard let track = try waitFor({ try await asset.loadTracks(withMediaType: .video) }).first else { throw MediaError.noVideo(name) }
        let (size, transform, rate, formats) = try waitFor { try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate, .formatDescriptions) }
        let hasAudio = try !waitFor { try await asset.loadTracks(withMediaType: .audio) }.isEmpty
        let turn = FrameRotation(transform), w = Int(abs(size.width).rounded()), h = Int(abs(size.height).rounded())

        // Reading packets without decoding them gives exact times quickly, even for long clips.
        let reader = try AVAssetReader(asset: asset), output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw MediaError.unreadable(name) }
        reader.add(output)
        guard reader.startReading() else { throw MediaError.unreadable(name) }
        var inFile: [(Double, Double)] = []
        while let s = output.copyNextSampleBuffer() {
            let n = CMSampleBufferGetNumSamples(s)
            guard n > 0 else { continue }
            var infos = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: n), count = 0
            CMSampleBufferGetSampleTimingInfoArray(s, entryCount: n, arrayToFill: &infos, entriesNeededOut: &count)
            for i in infos.prefix(count) where i.presentationTimeStamp.isNumeric {
                inFile.append((i.presentationTimeStamp.seconds, i.duration.isNumeric ? i.duration.seconds : 0))
            }
        }
        inFile.sort { $0.0 < $1.0 }
        let clock = try TrackClock(track)
        var times: [Double] = [], end = 0.0
        for (i, f) in inFile.enumerated() {
            // A frame stays on screen until the next one starts.
            let next = i + 1 < inFile.count ? inFile[i + 1].0 : f.0 + max(f.1, rate > 0 ? 1 / Double(rate) : 1.0 / 30)
            for s in clock.shown(f.0, max(next, f.0 + 1e-4)) { times.append(s.lowerBound); end = max(end, s.upperBound) }
        }
        times = Array(Set(times)).sorted().filter { $0 > -1e-4 }
        guard let first = times.first else { throw MediaError.unreadable(name) }
        let step = rate > 0 ? 1 / Double(rate) : 1.0 / 30
        // The median gap is the frame rate people expect to see, whatever a few odd frames do.
        let gaps = zip(times.dropFirst(), times).map { $0 - $1 }.sorted(), gap = gaps.isEmpty ? step : gaps[gaps.count / 2]
        let transfer = formats.first.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String }
        let hdr = transfer == String(kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG) || transfer == String(kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ)
        let alpha = formats.first.map { d -> Bool in
            let type = CMFormatDescriptionGetMediaSubType(d)
            return type == kCMVideoCodecType_AppleProRes4444 || type == kCMVideoCodecType_AppleProRes4444XQ || type == kCMVideoCodecType_HEVCWithAlpha
                || (CMFormatDescriptionGetExtension(d, extensionKey: kCMFormatDescriptionExtension_ContainsAlphaChannel) as? Bool ?? false)
        } ?? false
        return VideoInfo(times: times, duration: max(end, times.last! + gap) - min(first, 0), width: turn.isSideways ? h : w, height: turn.isSideways ? w : h, rotation: turn,
                         fps: gap > 0 ? 1 / gap : Double(rate), hasAudio: hasAudio, isHDR: hdr, hasAlpha: alpha)
    }

    /// Frame on screen at a time.
    public func index(at time: Double) -> Int {
        var lo = 0, hi = times.count
        while lo < hi { let m = (lo + hi) / 2; if times[m] <= time + 1e-5 { lo = m + 1 } else { hi = m } }
        return max(0, lo - 1)
    }
}

private final class ResultBox<T>: @unchecked Sendable { var result: Result<T, Error>? }

/// Runs async work from a background thread that has to wait for it.
func waitFor<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
    let box = ResultBox<T>(), done = DispatchSemaphore(value: 0)
    Task.detached(priority: .userInitiated) {
        do { box.result = .success(try await work()) } catch { box.result = .failure(error) }
        done.signal()
    }
    done.wait()
    return try box.result!.get()
}

/// Decodes one file. Playing forwards keeps one decoder running; playing backwards decodes short pieces and hands them
/// out in reverse, so reversed clips play as smoothly as normal ones.
final class VideoSource {
    let url: URL
    let info: VideoInfo
    private let asset: AVURLAsset
    private let track: AVAssetTrack
    private let upright: CGAffineTransform
    private var reader: AVAssetReader?
    private var output: AVAssetReaderOutput?
    private var next = 0
    private var frames: [Int: CVPixelBuffer] = [:]
    private var signatures: [Int: FrameSignature] = [:]
    private var recent: [Int] = []
    private var last = 0
    /// Frames kept in memory.
    let capacity: Int

    init(url: URL, info: VideoInfo) throws {
        self.url = url; self.info = info
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        self.asset = asset
        guard let t = try waitFor({ try await asset.loadTracks(withMediaType: .video) }).first else { throw MediaError.noVideo(url.lastPathComponent) }
        track = t
        upright = try waitFor { try await t.load(.preferredTransform) }
        // About 100 MB at most, whatever the resolution.
        capacity = min(24, max(8, 100_000_000 / max(info.width * info.height * 3 / 2, 1)))
    }

    var count: Int { info.times.count }

    func frame(_ requested: Int) throws -> CVPixelBuffer {
        let i = min(max(requested, 0), count - 1)
        defer { last = i }
        if let f = frames[i] { touch(i); return f }
        let backwards = i < last
        if output == nil || i < next || i > next + 20 {
            // For reverse playback, start early enough to decode a whole piece at once.
            try open(at: backwards && last - i < 30 ? max(0, i - capacity + 3) : i)
        }
        while next <= i {
            guard let s = output?.copyNextSampleBuffer() else {
                if let e = reader?.error { close(); throw MediaError.decoding(e.localizedDescription) }
                break
            }
            guard let b = CMSampleBufferGetImageBuffer(s) else { continue }
            let k = info.index(at: CMSampleBufferGetPresentationTimeStamp(s).seconds + 1e-4)
            next = k + 1
            store(b, k)
        }
        if let f = frames[i] { return f }
        // Some files list more frames than they hold. The nearest decoded one stands in.
        guard let near = frames.keys.min(by: { abs($0 - i) < abs($1 - i) }), let f = frames[near] else { throw MediaError.decoding(url.lastPathComponent) }
        return f
    }

    func signature(_ i: Int) throws -> FrameSignature? {
        if let s = signatures[i] { return s }
        let s = FrameSignature(try frame(i))
        if signatures.count > 600 { signatures.removeAll() }
        signatures[i] = s
        return s
    }

    private func store(_ b: CVPixelBuffer, _ i: Int) {
        frames[i] = b
        touch(i)
        while recent.count > capacity { frames[recent.removeFirst()] = nil }
    }

    private func touch(_ i: Int) { recent.removeAll { $0 == i }; recent.append(i) }

    private func open(at i: Int) throws {
        close()
        let r = try AVAssetReader(asset: asset)
        var settings: [String: Any] = [kCVPixelBufferMetalCompatibilityKey as String: true, kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]]
        let o: AVAssetReaderOutput
        if info.isHDR {
            // The system maps high dynamic range footage to the working color space the same way Photos does.
            settings[kCVPixelBufferPixelFormatTypeKey as String] = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            let c = AVAssetReaderVideoCompositionOutput(videoTracks: [track], videoSettings: settings)
            let v = AVMutableVideoComposition(), step = AVMutableVideoCompositionInstruction(), layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
            v.renderSize = info.rotation.isSideways ? CGSize(width: info.height, height: info.width) : CGSize(width: info.width, height: info.height)
            v.frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(info.fps.rounded(), 1)))
            v.sourceTrackIDForFrameTiming = track.trackID
            v.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2; v.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2; v.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
            step.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: info.duration + 1, preferredTimescale: 60000))
            layer.setTransform(upright, at: .zero)
            step.layerInstructions = [layer]
            v.instructions = [step]
            c.videoComposition = v
            o = c
        } else {
            settings[kCVPixelBufferPixelFormatTypeKey as String] = info.hasAlpha ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            o = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        }
        o.alwaysCopiesSampleData = false
        guard r.canAdd(o) else { throw MediaError.unreadable(url.lastPathComponent) }
        r.add(o)
        let start = max(0, info.times[i] - 0.25 / max(info.fps, 1))
        r.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 60000), duration: .positiveInfinity)
        guard r.startReading() else { throw MediaError.decoding(r.error?.localizedDescription ?? url.lastPathComponent) }
        reader = r; output = o; next = i
    }

    func close() { reader?.cancelReading(); reader = nil; output = nil }

    /// Frees decoded frames when memory is short.
    func trim() { frames.removeAll(); recent.removeAll(); close() }
    deinit { reader?.cancelReading() }
}
