import AVFoundation
import Foundation
import FluxoraCore

/// Plays a composition's mix. Its position is the clock for the preview, so the picture follows the sound.
public final class AudioPlayer {
    private static let chunk = 4096
    private static let ahead = 5
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: AudioFormat.rate, channels: 2)!
    private let queue = DispatchQueue(label: "fluxora.audio", qos: .userInteractive)
    private let lock = NSLock()
    /// Raised whenever playback starts or stops, so late callbacks of an earlier run do nothing.
    private var run = 0
    private var active = false
    private var range = 0..<1
    private var origin = 0
    private var loops = false
    private var observer: NSObjectProtocol?
    /// Called on the main queue when the system stops the sound, for example when headphones are unplugged.
    public var onInterruption: (() -> Void)?

    public init() {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self, self.isPlaying else { return }
            self.stop()
            self.onInterruption?()
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) }; node.stop(); engine.stop() }

    public var isPlaying: Bool { lock.lock(); defer { lock.unlock() }; return active }
    public var volume: Float { get { engine.mainMixerNode.outputVolume } set { engine.mainMixerNode.outputVolume = newValue } }

    public func play(_ mixer: AudioMixer, comp: UUID, from time: Double, in part: ClosedRange<Double>, loops: Bool) throws {
        stop()
        let a = AudioFormat.frame(part.lowerBound), b = max(AudioFormat.frame(part.upperBound), a + 1)
        let start = min(max(AudioFormat.frame(time), a), b - 1)
        if !engine.isRunning { engine.prepare(); try engine.start() }
        lock.lock()
        run += 1; active = true; range = a..<b; origin = start; self.loops = loops
        let mine = run
        lock.unlock()
        // The first pieces are ready before the clock starts.
        queue.sync { for i in 0..<Self.ahead { self.schedule(mixer, comp, i, mine) } }
        node.play()
    }

    public func stop() {
        lock.lock()
        run += 1; active = false
        lock.unlock()
        node.stop()
    }

    /// Closes the audio device while nothing plays, which saves power.
    public func rest() { if !isPlaying { engine.pause() } }

    private func isCurrent(_ mine: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return run == mine && active }

    private func schedule(_ mixer: AudioMixer, _ comp: UUID, _ index: Int, _ mine: Int) {
        guard isCurrent(mine), let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Self.chunk)), let out = buffer.floatChannelData else { return }
        buffer.frameLength = AVAudioFrameCount(Self.chunk)
        var i = 0
        while i < Self.chunk {
            let p = origin + index * Self.chunk + i, inside = loops ? range.lowerBound + (p - range.lowerBound) % range.count : p
            let n = min(Self.chunk - i, inside < range.upperBound ? range.upperBound - inside : Self.chunk - i)
            if inside < range.upperBound {
                let part = mixer.mix(comp, from: inside, count: n)
                for j in 0..<n { out[0][i + j] = part.left[j]; out[1][i + j] = part.right[j] }
            } else { for j in 0..<n { out[0][i + j] = 0; out[1][i + j] = 0 } }
            i += n
        }
        guard isCurrent(mine) else { return }
        node.scheduleBuffer(buffer, completionCallbackType: .dataConsumed) { [weak self, weak mixer] _ in
            guard let self, let mixer else { return }
            self.queue.async { self.schedule(mixer, comp, index + Self.ahead, mine) }
        }
    }

    /// Composition time of the sound leaving the speaker right now, and whether the end has been reached.
    public var position: (time: Double, ended: Bool)? {
        lock.lock(); let on = active, r = range, o = origin, wraps = loops; lock.unlock()
        guard on else { return nil }
        var played = 0.0
        if let t = node.lastRenderTime, t.isSampleTimeValid, let p = node.playerTime(forNodeTime: t) { played = Double(p.sampleTime) / p.sampleRate }
        #if os(iOS)
        played -= AVAudioSession.sharedInstance().outputLatency
        #endif
        let frame = o + Int(max(played, 0) * AudioFormat.rate)
        if wraps { return (Double(r.lowerBound + (frame - r.lowerBound) % r.count) / AudioFormat.rate, false) }
        return (Double(min(frame, r.upperBound)) / AudioFormat.rate, frame >= r.upperBound)
    }
}
