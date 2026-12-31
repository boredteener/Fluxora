import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Frame interpolation by Apple's own machine learning model. It exists from iOS 26 on phones the system supports, so
/// everything here can say no, and FlowMotion's own solver takes over.
public enum SystemInterpolation {
    /// Whether this device offers it at all. Used to explain the choice in the interface.
    public static var isAvailable: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        if #available(iOS 26.0, macOS 26.0, *) { return VTLowLatencyFrameInterpolationConfiguration.isSupported }
        return false
        #endif
    }
}

#if !targetEnvironment(simulator)
@available(iOS 26.0, macOS 26.0, *)
final class SystemInterpolator {
    let width: Int
    let height: Int
    private let processor = VTFrameProcessor()
    private let sourcePool: CVPixelBufferPool
    private let targetPool: CVPixelBufferPool
    private var transfer: VTPixelTransferSession?
    private var stamp: Int64 = 0

    init?(width: Int, height: Int) {
        guard VTLowLatencyFrameInterpolationConfiguration.isSupported,
              let c = VTLowLatencyFrameInterpolationConfiguration(frameWidth: width, frameHeight: height, numberOfInterpolatedFrames: 1) else { return nil }
        func pool(_ a: [String: any Sendable]) -> CVPixelBufferPool? {
            var p: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, a as CFDictionary, &p)
            return p
        }
        guard let s = pool(c.sourcePixelBufferAttributes), let t = pool(c.destinationPixelBufferAttributes) else { return nil }
        sourcePool = s; targetPool = t; self.width = width; self.height = height
        do { try processor.startSession(configuration: c) } catch { return nil }
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
    }

    deinit { processor.endSession() }

    /// Takes and returns BGRA pictures.
    func picture(from a: CVPixelBuffer, to b: CVPixelBuffer, at t: Double, into result: CVPixelBuffer) -> Bool {
        guard let transfer else { return false }
        func make(_ pool: CVPixelBufferPool) -> CVPixelBuffer? { var p: CVPixelBuffer?; CVPixelBufferPoolCreatePixelBuffer(nil, pool, &p); return p }
        guard let x = make(sourcePool), let y = make(sourcePool), let out = make(targetPool) else { return false }
        guard VTPixelTransferSessionTransferImage(transfer, from: a, to: x) == noErr, VTPixelTransferSessionTransferImage(transfer, from: b, to: y) == noErr else { return false }
        let base = stamp
        stamp += 1000
        func time(_ v: Int64) -> CMTime { CMTime(value: v, timescale: 30000) }
        guard let first = VTFrameProcessorFrame(buffer: x, presentationTimeStamp: time(base)), let second = VTFrameProcessorFrame(buffer: y, presentationTimeStamp: time(base + 1000)),
              let target = VTFrameProcessorFrame(buffer: out, presentationTimeStamp: time(base + Int64(t * 1000))),
              let p = VTLowLatencyFrameInterpolationParameters(sourceFrame: second, previousFrame: first, interpolationPhase: [Float(t)], destinationFrames: [target]) else { return false }
        let done = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var failed = false }
        let box = Box()
        processor.process(parameters: p) { _, error in box.failed = error != nil; done.signal() }
        guard done.wait(timeout: .now() + 5) == .success, !box.failed else { return false }
        return VTPixelTransferSessionTransferImage(transfer, from: out, to: result) == noErr
    }
}
#endif

extension Renderer {
    /// Picture `t` of the way between two frames, made by the system. Nil when it can't.
    func systemInterpolation(key: String, _ a: Surface, _ b: Surface, t: Double) throws -> Surface? {
        #if targetEnvironment(simulator)
        return nil
        #else
        guard #available(iOS 26.0, macOS 26.0, *), !interpolatorFailed else { return nil }
        let w = a.width & ~1, h = a.height & ~1
        if (interpolator as? SystemInterpolator).map({ $0.width != w || $0.height != h }) ?? true {
            guard let made = SystemInterpolator(width: w, height: h) else { note(problem: "FlowMotion ML does not support this picture size here, so FlowMotion is used instead."); return nil }
            interpolator = made
        }
        guard let session = interpolator as? SystemInterpolator, let x = try flow.readback(a, w, h, pass), let y = try flow.readback(b, w, h, pass), let out = try flow.readback(a, w, h, pass) else { return nil }
        try pass.sync()
        guard session.picture(from: x, to: y, at: t, into: out) else {
            interpolatorFailed = true
            note(problem: "FlowMotion ML stopped working on this device, so FlowMotion is used instead.")
            return nil
        }
        return try pass.convert(out, rotation: .none, width: a.width, height: a.height)
        #endif
    }
}
