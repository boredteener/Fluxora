import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import FluxoraCore

public enum ExportError: LocalizedError {
    case cancelled
    case noSpace(needed: Int64)
    case writing(String)
    case missingMedia([String])

    public var errorDescription: String? {
        switch self {
        case .cancelled: return "The export was cancelled."
        case .noSpace(let n): return "There isn't enough free space. This export needs about \(ByteCountFormatter.string(fromByteCount: n, countStyle: .file))."
        case .writing(let m): return "The file could not be written: \(m)"
        case .missingMedia(let names): return "These files are missing from the project: \(names.joined(separator: ", "))"
        }
    }
}

/// Renders one composition to a file. Runs on a background thread from start to finish.
///
/// iOS does not let an app draw while it is off screen, so `suspend()` closes the current file cleanly and `resume()` starts
/// another one. The pieces are joined at the end without encoding them again.
public final class Exporter: @unchecked Sendable {
    public struct Progress: Sendable {
        public var frame: Int
        public var total: Int
        public var isJoining = false
        public var fraction: Double { Double(frame) / Double(max(total, 1)) }
    }

    public let project: Project
    public let compID: UUID
    public let settings: ExportSettings
    public let output: URL
    public var onProgress: ((Progress) -> Void)?
    /// Small picture of the frame being written, about once a second.
    public var onPreview: ((CGImage) -> Void)?
    private let mediaFolder: URL
    private let gpu: GPU
    private let state = NSCondition()
    private var isCancelled = false
    private var isSuspended = false
    private var isIdle = true

    public init(gpu: GPU, project: Project, compID: UUID, mediaFolder: URL, settings: ExportSettings, output: URL) {
        self.gpu = gpu; self.project = project; self.compID = compID; self.mediaFolder = mediaFolder; self.settings = settings; self.output = output
    }

    public func cancel() { state.lock(); isCancelled = true; state.broadcast(); state.unlock() }

    /// Stops drawing. Returns once no GPU work is running and the file so far is safe, or after the time limit.
    public func suspend(limit: TimeInterval = 20) {
        state.lock(); defer { state.unlock() }
        isSuspended = true
        let end = Date().addingTimeInterval(limit)
        while !isIdle, state.wait(until: end) {}
    }

    public func resume() { state.lock(); isSuspended = false; state.broadcast(); state.unlock() }

    private var wantsPause: Bool { state.lock(); defer { state.unlock() }; return isSuspended }
    private func check() throws { state.lock(); defer { state.unlock() }; if isCancelled { throw ExportError.cancelled } }

    /// Blocks while suspended.
    private func waitForTurn() throws {
        state.lock(); defer { state.unlock() }
        while isSuspended, !isCancelled { isIdle = true; state.broadcast(); state.wait() }
        if isCancelled { throw ExportError.cancelled }
        isIdle = false
    }

    private func rest() { state.lock(); isIdle = true; state.broadcast(); state.unlock() }

    /// Writes the file, and removes anything unfinished if it cannot.
    public func run() throws {
        defer { rest() }
        guard let comp = project.composition(compID) else { throw ExportError.writing("The composition no longer exists.") }
        let fm = FileManager.default, folder = output.deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let missing = project.assets.filter { project.usedAssetIDs.contains($0.id) && !fm.fileExists(atPath: mediaFolder.appendingPathComponent($0.fileName).path) }
        guard missing.isEmpty else { throw ExportError.missingMedia(missing.map(\.name)) }
        let need = settings.estimatedBytes(for: comp), free = (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity).flatMap { $0 }
        if let free, Int64(free) < need + 80_000_000 { throw ExportError.noSpace(needed: need) }
        try? fm.removeItem(at: output)
        let work = folder.appendingPathComponent(".export-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: work) }
        do {
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            if settings.codec == .png { try writePictures(comp) } else { try writeMovie(comp, work) }
        } catch {
            try? fm.removeItem(at: output)
            throw error
        }
    }

    private func makeRenderer(_ comp: Composition) -> (Renderer, AudioMixer) {
        let r = Renderer(gpu: gpu, project: project, mediaFolder: mediaFolder), m = AudioMixer(project: project, mediaFolder: mediaFolder), s = settings.size(for: comp)
        r.settings = .final(scale: max(Double(s.width) / Double(comp.width), Double(s.height) / Double(comp.height)))
        r.settings.flowQuality = settings.flowQuality
        r.settings.blurQuality = settings.blurQuality
        r.audio = m
        return (r, m)
    }

    private func time(_ i: Int, _ comp: Composition) -> Double { settings.range(for: comp).lowerBound + Double(i) / settings.rate(for: comp) }

    // MARK: Pictures

    private func writePictures(_ comp: Composition) throws {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let (renderer, mixer) = makeRenderer(comp), total = settings.frameCount(for: comp), digits = max(4, String(total).count)
        mixer.prepare(compID)
        for i in 0..<total {
            try waitForTurn()
            try autoreleasepool {
                let image = try renderer.straightImage(compID, at: time(i, comp), size: settings.size(for: comp))
                let url = output.appendingPathComponent(String(format: "%0\(digits)d.png", i + 1))
                guard let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { throw ExportError.writing(url.lastPathComponent) }
                CGImageDestinationAddImage(d, image, nil)
                guard CGImageDestinationFinalize(d) else { throw ExportError.writing(url.lastPathComponent) }
            }
            onProgress?(Progress(frame: i + 1, total: total))
        }
    }

    // MARK: Movies

    private func writeMovie(_ comp: Composition, _ work: URL) throws {
        let (renderer, mixer) = makeRenderer(comp), total = settings.frameCount(for: comp)
        let hasSound = settings.includesAudio && Self.hasSound(project, compID)
        if hasSound { mixer.prepare(compID) }
        var parts: [(url: URL, first: Int, count: Int)] = [], done = 0, failures = 0
        while done < total {
            try waitForTurn()
            let url = work.appendingPathComponent("part\(parts.count).\(settings.container.rawValue)")
            try? FileManager.default.removeItem(at: url)
            do {
                let n = try writePart(comp, url, from: done, total: total, renderer, hasSound ? mixer : nil)
                if n > 0 { parts.append((url, done, n)); done += n; failures = 0 }
            } catch let e as ExportError { throw e } catch {
                // The system may close the encoder while the app is off screen. That piece is simply written again.
                failures += 1
                guard wantsPause || failures < 3 else { throw error }
                renderer.releaseMemory()
                onProgress?(Progress(frame: done, total: total))
            }
        }
        if parts.count == 1 { try FileManager.default.moveItem(at: parts[0].url, to: output) }
        else { onProgress?(Progress(frame: total, total: total, isJoining: true)); try join(parts, comp, total, hasSound ? mixer : nil) }
    }

    static func hasSound(_ p: Project, _ id: UUID) -> Bool {
        var visited = Set<UUID>(), stack = [id]
        while let c = stack.popLast().flatMap({ p.composition($0) }) {
            guard visited.insert(c.id).inserted else { continue }
            for l in c.layers where !l.audio.isMuted {
                switch l.content {
                case .audio: return true
                case .video(let a): if p.asset(a)?.hasAudio == true { return true }
                case .composition(let next): stack.append(next)
                default: break
                }
            }
        }
        return false
    }

    /// Writes frames until the end or until suspended, and returns how many are in the file.
    private func writePart(_ comp: Composition, _ url: URL, from first: Int, total: Int, _ renderer: Renderer, _ mixer: AudioMixer?) throws -> Int {
        let writer = try AVAssetWriter(outputURL: url, fileType: settings.container.fileType), size = settings.size(for: comp), fps = settings.rate(for: comp)
        writer.shouldOptimizeForNetworkUse = true
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: settings.videoSettings(for: comp))
        video.expectsMediaDataInRealTime = false
        video.mediaTimeScale = Self.timescale(fps)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: settings.pixelFormat, kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height,
            kCVPixelBufferMetalCompatibilityKey as String: true, kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ])
        guard writer.canAdd(video) else { throw ExportError.writing("\(settings.codec.title) at \(size.width) × \(size.height) isn't supported on this device.") }
        writer.add(video)
        var sound: SoundFeed?
        if let mixer {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings.audioSettings), start = AudioFormat.frame(time(first, comp))
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { throw ExportError.writing("The sound settings aren't supported.") }
            writer.add(input)
            sound = SoundFeed(mixer, compID, input, from: start, to: AudioFormat.frame(settings.range(for: comp).upperBound))
        }
        guard writer.startWriting() else { throw writer.error ?? ExportError.writing("The file could not be opened.") }
        writer.startSession(atSourceTime: .zero)
        var finished = false
        defer { if !finished { writer.cancelWriting() } }
        let patience = Patience(writer)

        var i = first, shown = Date.distantPast
        while i < total {
            try check()
            if wantsPause { break }
            try autoreleasepool {
                // Both tracks have to advance together, or the writer waits for the one that lags behind.
                patience.start()
                while !video.isReadyForMoreMediaData {
                    if try sound?.feed(upTo: .max) == true { patience.start() } else { try check(); try patience.wait("pictures") }
                }
                guard let pool = adaptor.pixelBufferPool else { throw writer.error ?? ExportError.writing("The encoder isn't ready.") }
                var b: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &b)
                guard let b else { throw RenderError.outOfMemory }
                try renderer.render(compID, at: time(i, comp), into: b, keepsAlpha: settings.codec.hasAlpha)
                guard adaptor.append(b, withPresentationTime: Self.stamp(i - first, fps)) else { throw writer.error ?? ExportError.writing("A frame could not be encoded.") }
                _ = try sound?.feed(upTo: AudioFormat.frame(time(i, comp) + 0.5))
                if let onPreview, Date().timeIntervalSince(shown) > 1 { shown = Date(); if let small = Self.thumbnail(b) { onPreview(small) } }
            }
            i += 1
            onProgress?(Progress(frame: i, total: total))
        }
        guard i > first else { return 0 }
        video.markAsFinished()
        // A piece that ends early only needs sound for its own length; joining replaces it anyway.
        if let sound { if i < total { sound.end = min(sound.end, AudioFormat.frame(time(i, comp))) }; try sound.finish(writer) }
        writer.endSession(atSourceTime: Self.stamp(i - first, fps))
        try Self.close(writer)
        finished = true
        return i - first
    }

    private static func close(_ writer: AVAssetWriter) throws {
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        guard done.wait(timeout: .now() + 300) == .success else { writer.cancelWriting(); throw ExportError.writing("The file could not be completed in time.") }
        guard writer.status == .completed else { throw writer.error ?? ExportError.writing("The file could not be completed.") }
    }

    /// Rates like 29.97 are fractions with 1001 below the line. Using them exactly keeps long videos in sync.
    static func ratio(_ fps: Double) -> (frames: Int64, seconds: Int64) {
        let whole = fps.rounded()
        if abs(fps - whole) > 0.005, abs(fps - whole * 1000 / 1001) < 0.01 { return (Int64(whole) * 1000, 1001) }
        return abs(fps - whole) < 0.005 ? (Int64(whole), 1) : (Int64((fps * 1000).rounded()), 1000)
    }
    static func timescale(_ fps: Double) -> CMTimeScale { let r = ratio(fps); return CMTimeScale(r.frames < 1000 ? r.frames * 100 : r.frames) }
    static func stamp(_ i: Int, _ fps: Double) -> CMTime {
        let r = ratio(fps), k: Int64 = r.frames < 1000 ? 100 : 1
        return CMTime(value: Int64(i) * r.seconds * k, timescale: CMTimeScale(r.frames * k))
    }

    /// Puts pieces behind each other. Pictures are copied as they are, and the sound is written once in full so no seam can be heard.
    private func join(_ parts: [(url: URL, first: Int, count: Int)], _ comp: Composition, _ total: Int, _ mixer: AudioMixer?) throws {
        let writer = try AVAssetWriter(outputURL: output, fileType: settings.container.fileType), fps = settings.rate(for: comp)
        writer.shouldOptimizeForNetworkUse = true
        var video: AVAssetWriterInput?, sound: SoundFeed?, decoded = CMTime.negativeInfinity
        for part in parts {
            let asset = AVURLAsset(url: part.url), track = try waitFor { try await asset.loadTracks(withMediaType: .video) }.first
            guard let track else { throw ExportError.writing("A finished piece could not be read.") }
            if video == nil {
                let formats = try waitFor { try await track.load(.formatDescriptions) }, input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: formats.first)
                input.expectsMediaDataInRealTime = false
                input.mediaTimeScale = Self.timescale(fps)
                guard writer.canAdd(input) else { throw ExportError.writing("The pieces could not be joined.") }
                writer.add(input); video = input
                if let mixer {
                    let a = AVAssetWriterInput(mediaType: .audio, outputSettings: settings.audioSettings)
                    a.expectsMediaDataInRealTime = false
                    writer.add(a)
                    let r = settings.range(for: comp)
                    sound = SoundFeed(mixer, compID, a, from: AudioFormat.frame(r.lowerBound), to: AudioFormat.frame(r.upperBound))
                }
                guard writer.startWriting() else { throw writer.error ?? ExportError.writing("The file could not be opened.") }
                writer.startSession(atSourceTime: .zero)
            }
            let patience = Patience(writer)
            let reader = try AVAssetReader(asset: asset), out = AVAssetReaderTrackOutput(track: track, outputSettings: nil), shift = Self.stamp(part.first, fps) + (try TrackClock(track)).offset
            reader.add(out)
            guard reader.startReading() else { throw reader.error ?? ExportError.writing("A finished piece could not be read.") }
            while let s = out.copyNextSampleBuffer() {
                try check()
                guard CMSampleBufferGetNumSamples(s) > 0 else { continue }
                patience.start()
                while !video!.isReadyForMoreMediaData {
                    if try sound?.feed(upTo: .max) == true { patience.start() } else { try check(); try patience.wait("joined pictures") }
                }
                var n = 0
                CMSampleBufferGetSampleTimingInfoArray(s, entryCount: 0, arrayToFill: nil, entriesNeededOut: &n)
                var times = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: n)
                CMSampleBufferGetSampleTimingInfoArray(s, entryCount: n, arrayToFill: &times, entriesNeededOut: &n)
                for k in times.indices {
                    times[k].presentationTimeStamp = times[k].presentationTimeStamp + shift
                    guard times[k].decodeTimeStamp.isNumeric else { continue }
                    // Decoding order has to move forwards across the seam too.
                    times[k].decodeTimeStamp = CMTimeMaximum(times[k].decodeTimeStamp + shift, decoded.isNumeric ? decoded + CMTime(value: 1, timescale: 90000) : times[k].decodeTimeStamp + shift)
                    decoded = times[k].decodeTimeStamp
                }
                var moved: CMSampleBuffer?
                CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: s, sampleTimingEntryCount: n, sampleTimingArray: &times, sampleBufferOut: &moved)
                guard let moved, video!.append(moved) else { throw writer.error ?? ExportError.writing("The pieces could not be joined.") }
                _ = try sound?.feed(upTo: AudioFormat.frame(settings.range(for: comp).lowerBound + times[0].presentationTimeStamp.seconds + 0.5))
            }
            if reader.status == .failed { throw reader.error ?? ExportError.writing("A finished piece could not be read.") }
        }
        video?.markAsFinished()
        try sound?.finish(writer)
        writer.endSession(atSourceTime: Self.stamp(total, fps))
        try Self.close(writer)
    }

    /// Reads every few pixels, which is plenty for a progress picture.
    private static func thumbnail(_ b: CVPixelBuffer) -> CGImage? {
        guard CVPixelBufferGetPixelFormatType(b) == kCVPixelFormatType_32BGRA else { return nil }
        CVPixelBufferLockBaseAddress(b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b), row = CVPixelBufferGetBytesPerRow(b), step = max(1, max(w, h) / 320), tw = w / step, th = h / step
        guard let base = CVPixelBufferGetBaseAddress(b)?.assumingMemoryBound(to: UInt32.self), tw > 0, th > 0 else { return nil }
        var small = [UInt32](repeating: 0, count: tw * th)
        for y in 0..<th { let line = base + y * step * row / 4; for x in 0..<tw { small[y * tw + x] = line[x * step] } }
        return small.withUnsafeMutableBytes { p in
            CGContext(data: p.baseAddress, width: tw, height: th, bitsPerComponent: 8, bytesPerRow: tw * 4, space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)?.makeImage()
        }
    }
}

/// Waits for the encoder in small steps, and gives up with a reason instead of waiting forever.
private final class Patience {
    private let writer: AVAssetWriter
    private var since = ProcessInfo.processInfo.systemUptime
    init(_ w: AVAssetWriter) { writer = w }
    func start() { since = ProcessInfo.processInfo.systemUptime }
    func wait(_ what: String) throws {
        guard writer.status == .writing else { throw writer.error ?? ExportError.writing("The encoder stopped.") }
        guard ProcessInfo.processInfo.systemUptime - since < 45 else { throw ExportError.writing("The encoder stopped taking \(what).") }
        Thread.sleep(forTimeInterval: 0.002)
    }
}

/// Hands mixed sound to a writer in small pieces.
private final class SoundFeed {
    private static let chunk = 4800
    private let mixer: AudioMixer
    private let comp: UUID
    private let input: AVAssetWriterInput
    private let start: Int
    private var next: Int
    private var isDone = false
    private let format: CMAudioFormatDescription
    var end: Int

    init(_ mixer: AudioMixer, _ comp: UUID, _ input: AVAssetWriterInput, from: Int, to: Int) {
        self.mixer = mixer; self.comp = comp; self.input = input; start = from; next = from; end = to
        var d = AudioStreamBasicDescription(mSampleRate: AudioFormat.rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var f: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &d, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &f)
        format = f!
    }

    /// Writes one piece if there is room and it is wanted. True when something was written.
    func feed(upTo limit: Int) throws -> Bool {
        guard !isDone, next < end, next < limit, input.isReadyForMoreMediaData else { return false }
        let n = min(Self.chunk, end - next), part = mixer.mix(comp, from: next, count: n)
        var both = [Float](repeating: 0, count: n * 2)
        for i in 0..<n { both[i * 2] = part.left[i]; both[i * 2 + 1] = part.right[i] }
        var block: CMBlockBuffer?, sample: CMSampleBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: n * 8, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: n * 8, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard let block else { throw RenderError.outOfMemory }
        CMBlockBufferReplaceDataBytes(with: both, blockBuffer: block, offsetIntoDestination: 0, dataLength: n * 8)
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: n,
                                                             presentationTimeStamp: CMTime(value: CMTimeValue(next - start), timescale: CMTimeScale(AudioFormat.rate)), packetDescriptions: nil, sampleBufferOut: &sample)
        guard let sample, input.append(sample) else { throw ExportError.writing("The sound could not be encoded.") }
        next += n
        // The writer holds pictures back for as long as it expects more sound, so it has to be told at once.
        if next >= end { close() }
        return true
    }

    func finish(_ writer: AVAssetWriter) throws {
        let patience = Patience(writer)
        while !isDone, next < end { if try feed(upTo: .max) { patience.start() } else { try patience.wait("sound") } }
        close()
    }

    private func close() { if !isDone { isDone = true; input.markAsFinished() } }
}

extension Renderer {
    /// Picture with ordinary, not premultiplied, transparency for PNG files.
    func straightImage(_ compID: UUID, at time: Double, size: (width: Int, height: Int)) throws -> CGImage {
        let s = try frame(compID, at: time), p = try Pass(gpu, pool: pool), out = try p.surface(size.width, size.height, .rgba8Unorm), row = (size.width * 4 + 255) & ~255
        try p.writeOutput(s, to: out.texture, background: .zero, dither: true, straighten: true)
        guard let b = gpu.device.makeBuffer(length: row * size.height, options: .storageModeShared) else { throw RenderError.outOfMemory }
        p.blit { $0.copy(from: out.texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: size.width, height: size.height, depth: 1), to: b, destinationOffset: 0, destinationBytesPerRow: row, destinationBytesPerImage: row * size.height) }
        try p.finish()
        guard let data = CGDataProvider(data: Data(bytes: b.contents(), count: row * size.height) as CFData),
              let image = CGImage(width: size.width, height: size.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: row, space: sRGB, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: data, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { throw RenderError.outOfMemory }
        return image
    }
}
