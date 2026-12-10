// Guest audio: the engine's S16 stereo ring buffer is pulled by AVAudioEngine through a source
// node, which keeps playback in step with the emulation thread and needs no audio session hacks.
#if canImport(AVFoundation)
import AVFoundation
import Foundation

final class AudioOutput {
    private let engine = AVAudioEngine()
    private var source: AVAudioSourceNode?
    private weak var bridge: EngineBridge?
    private var format: AVAudioFormat?
    private(set) var running = false

    init(bridge: EngineBridge) {
        self.bridge = bridge
    }

    func start() {
        guard !running, let bridge else { return }
        let rate = Double(max(bridge.audioSampleRate(), 8000))
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else { return }
        self.format = format

        let node = AVAudioSourceNode(format: format) { [weak self] _, _, frameCount, bufferList in
            let frames = Int(frameCount)
            guard let self, let bridge = self.bridge,
                  let buffer = UnsafeMutableAudioBufferListPointer(bufferList).first,
                  let samples = buffer.mData?.assumingMemoryBound(to: Float.self)
            else { return noErr }
            bridge.readAudio(into: samples, frames: frames)
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        source = node
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default,
                                                            options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)
            try engine.start()
            running = true
        } catch {
            engine.detach(node)
            source = nil
        }
    }

    func stop() {
        guard running else { return }
        engine.stop()
        if let source { engine.detach(source) }
        source = nil
        running = false
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    deinit { stop() }
}
#endif
