import AVFoundation
import Foundation

enum MusicIOError: LocalizedError {
    case unreadable(String)
    var errorDescription: String? {
        switch self { case let .unreadable(m): "Couldn't read the audio: \(m)" }
    }
}

/// Stereo decoding for music (AudioIO is mono, which is right for voice but flattens a music bed).
enum MusicIO {
    /// Any file AVFoundation can decode, as stereo at `rate` (mono files are duplicated, more than two channels are
    /// folded down). `maxSeconds` caps long files.
    static func loadStereo(_ url: URL, rate: Double, maxSeconds: Double? = nil) throws -> StereoBuffer {
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false) }
        catch { throw MusicIOError.unreadable(error.localizedDescription) }
        let fmt = file.processingFormat
        let chs = Int(fmt.channelCount)
        let cap = AVAudioFrameCount(min(Double(file.length), (maxSeconds ?? .infinity) * fmt.sampleRate))
        guard cap > 0, let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: min(cap, 1 << 20)) else {
            return StereoBuffer(silence: 0, sampleRate: rate)
        }
        var l: [Float] = [], r: [Float] = []
        l.reserveCapacity(Int(cap)); r.reserveCapacity(Int(cap))
        // Read until EOF: one read can stop short of the end.
        while file.framePosition < file.length && l.count < Int(cap) {
            try file.read(into: buf, frameCount: min(buf.frameCapacity, AVAudioFrameCount(Int(cap) - l.count)))
            let n = Int(buf.frameLength)
            guard n > 0, let d = buf.floatChannelData else { break }
            if chs == 1 {
                l.append(contentsOf: UnsafeBufferPointer(start: d[0], count: n))
                r.append(contentsOf: UnsafeBufferPointer(start: d[0], count: n))
            } else if chs == 2 {
                l.append(contentsOf: UnsafeBufferPointer(start: d[0], count: n))
                r.append(contentsOf: UnsafeBufferPointer(start: d[1], count: n))
            } else {
                for i in 0..<n {
                    var a: Float = 0, b: Float = 0
                    for c in 0..<chs { if c % 2 == 0 { a += d[c][i] } else { b += d[c][i] } }
                    l.append(a / Float((chs + 1) / 2)); r.append(b / Float(chs / 2))
                }
            }
        }
        let src = fmt.sampleRate
        if abs(src - rate) > 0.5 {
            l = AudioIO.resample(AudioBuffer(samples: l, sampleRate: src), to: rate).samples
            r = AudioIO.resample(AudioBuffer(samples: r, sampleRate: src), to: rate).samples
            let m = min(l.count, r.count)
            l = Array(l.prefix(m)); r = Array(r.prefix(m))
        }
        return StereoBuffer(left: l, right: r, sampleRate: rate)
    }

    static func duration(_ url: URL) -> Double? {
        guard let f = try? AVAudioFile(forReading: url) else { return nil }
        return Double(f.length) / f.processingFormat.sampleRate
    }

    static func saveWAV(_ b: StereoBuffer, to url: URL, format: WavWriter.Format = .pcm24) throws {
        let w = try WavWriter(url: url, sampleRate: Int(b.sampleRate.rounded()), channels: 2, format: format)
        try w.write(b.interleaved)
        try w.close()
    }
}
