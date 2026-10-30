import AVFoundation

/// Change the speed of audio without changing its pitch: AVAudioUnitTimePitch run offline in a manual-rendering
/// engine. Used for clips played faster or slower than recorded, so a 2× clip sounds like quick speech, not chipmunks.
enum TimeStretch {
    /// `samples` (mono, `rate` Hz) played at `speed` (2 = twice as fast, half as long).
    static func stretch(_ samples: [Float], rate: Double, speed: Double) throws -> [Float] {
        guard abs(speed - 1) > 1e-6, !samples.isEmpty else { return samples }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let pitch = AVAudioUnitTimePitch()
        pitch.rate = Float(speed)
        pitch.overlap = 16
        engine.attach(player)
        engine.attach(pitch)
        engine.connect(player, to: pitch, format: format)
        engine.connect(pitch, to: engine.mainMixerNode, format: format)
        let chunk: AVAudioFrameCount = 4096
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: chunk)
        try engine.start()

        guard let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return samples }
        input.frameLength = input.frameCapacity
        samples.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: $0.count) }
        player.scheduleBuffer(input, at: nil, options: [], completionHandler: nil)
        player.play()

        let want = Int((Double(samples.count) / speed).rounded())
        // The time-pitch unit has latency; render a little extra and drop the lead-in it adds.
        let latency = Int((pitch.latency * rate).rounded())
        var out: [Float] = []
        out.reserveCapacity(want + latency + Int(chunk))
        let buf = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: chunk)!
        while out.count < want + latency {
            let n = min(chunk, AVAudioFrameCount(want + latency - out.count))
            let status = try engine.renderOffline(n, to: buf)
            guard status == .success else { break }
            out.append(contentsOf: UnsafeBufferPointer(start: buf.floatChannelData![0], count: Int(buf.frameLength)))
        }
        engine.stop()
        let trimmed = Array(out.dropFirst(min(latency, out.count)))
        if trimmed.count >= want { return Array(trimmed.prefix(want)) }
        return trimmed + [Float](repeating: 0, count: want - trimmed.count)
    }
}
