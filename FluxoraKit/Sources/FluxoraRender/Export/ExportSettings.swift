import AVFoundation
import Foundation
import VideoToolbox
import FluxoraCore

public enum ExportCodec: String, Codable, CaseIterable, Sendable {
    case h264, hevc, hevc10, hevcAlpha, proRes422, proRes422HQ, proRes4444, png
    public var title: String {
        switch self {
        case .h264: return "H.264"
        case .hevc: return "H.265"
        case .hevc10: return "H.265 10-bit"
        case .hevcAlpha: return "H.265 with alpha"
        case .proRes422: return "ProRes 422"
        case .proRes422HQ: return "ProRes 422 HQ"
        case .proRes4444: return "ProRes 4444 with alpha"
        case .png: return "PNG sequence"
        }
    }
    public var explanation: String {
        switch self {
        case .h264: return "Plays everywhere. The safe choice for uploads."
        case .hevc: return "Same quality at about 60% of the size."
        case .hevc10: return "Smoother gradients. Some older devices can't play it."
        case .hevcAlpha: return "Keeps transparency in a small file. Works in Apple apps."
        case .proRes422: return "Large file for further editing."
        case .proRes422HQ: return "Very large file with the least loss."
        case .proRes4444: return "Very large file that keeps transparency."
        case .png: return "One picture per frame with transparency, in a folder. No sound."
        }
    }
    public var hasAlpha: Bool { self == .hevcAlpha || self == .proRes4444 || self == .png }
    public var isProRes: Bool { self == .proRes422 || self == .proRes422HQ || self == .proRes4444 }
    public var usesBitrate: Bool { !isProRes && self != .png }
    /// MP4 cannot carry ProRes, and transparency is only recognised in QuickTime files.
    public var containers: [ExportContainer] { isProRes || self == .hevcAlpha ? [.mov] : self == .png ? [] : [.mp4, .mov] }
}

public enum ExportContainer: String, Codable, CaseIterable, Sendable {
    case mp4, mov
    public var fileType: AVFileType { self == .mp4 ? .mp4 : .mov }
}

public struct ExportSettings: Codable, Hashable, Sendable {
    public enum Quality: Int, Codable, CaseIterable, Sendable {
        case small, standard, high, maximum
        public var title: String { ["Small", "Standard", "High", "Maximum"][rawValue] }
        var factor: Double { [0.45, 0.8, 1.5, 3][rawValue] }
    }
    public var codec: ExportCodec = .h264
    public var container: ExportContainer = .mp4
    /// Pixels along the shorter side. Nil keeps the composition's size.
    public var shortSide: Int?
    /// Nil keeps the composition's rate.
    public var fps: Double?
    public var quality: Quality = .high
    /// Megabits per second. Replaces the quality setting.
    public var megabits: Double?
    public var includesAudio = true
    public var audioKilobits = 256
    public var losslessAudio = false
    /// Nil keeps what is set on each clip.
    public var flowQuality: Int?
    /// Multiplies the motion blur samples.
    public var blurQuality = 1.0
    public var workAreaOnly = false
    public init() {}

    public static let sizes: [(title: String, shortSide: Int)] = [("540p", 540), ("720p", 720), ("1080p", 1080), ("1440p", 1440), ("4K", 2160)]
    public static let frameRates: [Double] = [23.976, 24, 25, 29.97, 30, 48, 50, 59.94, 60, 90, 120]

    /// Encoders need even sizes. The longest side stays within what the hardware takes.
    public func size(for c: Composition) -> (width: Int, height: Int) {
        var k = shortSide.map { Double($0) / Double(min(c.width, c.height)) } ?? 1
        k = min(k, 4096 / Double(max(c.width, c.height)))
        func even(_ v: Double) -> Int { max(16, Int((v / 2).rounded()) * 2) }
        return (even(Double(c.width) * k), even(Double(c.height) * k))
    }

    public func rate(for c: Composition) -> Double { fps ?? c.fps }
    public func range(for c: Composition) -> ClosedRange<Double> { workAreaOnly ? c.playRange : 0...c.duration }
    public func frameCount(for c: Composition) -> Int { let r = range(for: c); return max(1, Int(((r.upperBound - r.lowerBound) * rate(for: c) - 1e-6).rounded(.up))) }

    /// Video bits per second.
    public func bitrate(for c: Composition) -> Int {
        if let m = megabits { return Int(min(max(m, 0.5), 400) * 1_000_000) }
        let s = size(for: c), pixels = Double(s.width * s.height) / 2_073_600
        let base: Double = codec == .h264 ? 14 : codec == .hevcAlpha ? 12 : 9
        let speed = pow(max(rate(for: c), 1) / 30, 0.65)
        return Int(base * quality.factor * pow(pixels, 0.85) * speed * 1_000_000)
    }

    /// Rough size of the finished file in bytes.
    public func estimatedBytes(for c: Composition) -> Int64 {
        let r = range(for: c), seconds = r.upperBound - r.lowerBound, s = size(for: c), pixels = Double(s.width * s.height), frames = Double(frameCount(for: c))
        let video: Double
        switch codec {
        case .proRes422: video = pixels * frames * 0.297
        case .proRes422HQ: video = pixels * frames * 0.442
        case .proRes4444: video = pixels * frames * 0.663
        case .png: video = pixels * frames * 1.6
        default: video = Double(bitrate(for: c)) / 8 * seconds
        }
        let audio = codec == .png || !includesAudio ? 0 : losslessAudio ? 192_000 * seconds : Double(audioKilobits) * 125 * seconds
        return Int64(video + audio)
    }

    func videoSettings(for c: Composition) -> [String: Any] {
        let s = size(for: c), fps = rate(for: c)
        var out: [String: Any] = [AVVideoWidthKey: s.width, AVVideoHeightKey: s.height,
                                  AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]]
        var more: [String: Any] = [AVVideoAverageBitRateKey: bitrate(for: c), AVVideoExpectedSourceFrameRateKey: Int(fps.rounded()), AVVideoMaxKeyFrameIntervalDurationKey: 2]
        switch codec {
        case .h264: out[AVVideoCodecKey] = AVVideoCodecType.h264; more[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel; more[AVVideoH264EntropyModeKey] = AVVideoH264EntropyModeCABAC
        case .hevc: out[AVVideoCodecKey] = AVVideoCodecType.hevc
        case .hevc10: out[AVVideoCodecKey] = AVVideoCodecType.hevc; more[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
        case .hevcAlpha: out[AVVideoCodecKey] = AVVideoCodecType.hevcWithAlpha; more[kVTCompressionPropertyKey_TargetQualityForAlpha as String] = 0.9
        case .proRes422: out[AVVideoCodecKey] = AVVideoCodecType.proRes422
        case .proRes422HQ: out[AVVideoCodecKey] = AVVideoCodecType.proRes422HQ
        case .proRes4444: out[AVVideoCodecKey] = AVVideoCodecType.proRes4444
        case .png: break
        }
        if codec.usesBitrate { out[AVVideoCompressionPropertiesKey] = more }
        return out
    }

    /// Half float input keeps every shade for formats with more than eight bits.
    var pixelFormat: OSType { codec.isProRes || codec == .hevc10 ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA }

    var audioSettings: [String: Any] {
        if losslessAudio, container == .mov {
            return [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: AudioFormat.rate, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
        }
        return [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: AudioFormat.rate, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: min(max(audioKilobits, 64), 320) * 1000]
    }

    /// Codecs this device can encode. ProRes needs an iPhone 13 Pro or later.
    public static let supportedCodecs: [ExportCodec] = {
        var list: CFArray?
        VTCopyVideoEncoderList(nil, &list)
        let types = Set(((list as? [[CFString: Any]]) ?? []).compactMap { ($0[kVTVideoEncoderList_CodecType] as? NSNumber)?.uint32Value })
        func has(_ t: CMVideoCodecType) -> Bool { types.contains(t) }
        return ExportCodec.allCases.filter { c in
            switch c {
            case .h264, .png: return true
            case .hevc, .hevc10: return has(kCMVideoCodecType_HEVC)
            case .hevcAlpha: return has(kCMVideoCodecType_HEVCWithAlpha)
            case .proRes422: return has(kCMVideoCodecType_AppleProRes422)
            case .proRes422HQ: return has(kCMVideoCodecType_AppleProRes422HQ)
            case .proRes4444: return has(kCMVideoCodecType_AppleProRes4444)
            }
        }
    }()
}
