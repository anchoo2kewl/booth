import Foundation

/// Streaming WAV writer. Float32 for raw capture (crash-safe: header is patched periodically),
/// or 24-bit PCM for rendered output.
final class WavWriter {
    enum Format { case float32, pcm24 }

    private let handle: FileHandle
    private let format: Format
    private let sampleRate: Int
    private let channels: Int
    private(set) var frames = 0
    private var scratch = Data()

    init(url: URL, sampleRate: Int, channels: Int = 1, format: Format = .float32) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
        self.format = format
        self.sampleRate = sampleRate
        self.channels = channels
        try handle.write(contentsOf: header(dataBytes: 0))
    }

    private var bytesPerSample: Int { format == .float32 ? 4 : 3 }

    private func header(dataBytes: Int) -> Data {
        var d = Data(capacity: 44)
        func u32(_ v: Int) { var x = UInt32(truncatingIfNeeded: v).littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: Int) { var x = UInt16(truncatingIfNeeded: v).littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16)
        u16(format == .float32 ? 3 : 1); u16(channels); u32(sampleRate)
        u32(sampleRate * channels * bytesPerSample); u16(channels * bytesPerSample); u16(bytesPerSample * 8)
        d.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        return d
    }

    /// Interleaved samples.
    func write(_ samples: UnsafeBufferPointer<Float>) throws {
        guard !samples.isEmpty else { return }
        switch format {
        case .float32:
            try handle.write(contentsOf: Data(buffer: samples))
        case .pcm24:
            scratch.removeAll(keepingCapacity: true)
            scratch.reserveCapacity(samples.count * 3)
            for s in samples {
                let v = Int32(max(-1, min(1, s)) * 8_388_607)
                scratch.append(UInt8(truncatingIfNeeded: v))
                scratch.append(UInt8(truncatingIfNeeded: v >> 8))
                scratch.append(UInt8(truncatingIfNeeded: v >> 16))
            }
            try handle.write(contentsOf: scratch)
        }
        frames += samples.count / channels
    }

    func write(_ samples: [Float]) throws { try samples.withUnsafeBufferPointer { try write($0) } }

    /// Patch header sizes so the file is valid even if we crash later.
    func sync() throws {
        let end = try handle.offset()
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: header(dataBytes: frames * channels * bytesPerSample))
        try handle.seek(toOffset: end)
    }

    func close() throws {
        try sync()
        try handle.close()
    }
}

/// Mono float buffer + rate. Loading goes through AVAudioFile so any format works.
struct AudioBuffer {
    var samples: [Float]
    var sampleRate: Double
    var duration: Double { Double(samples.count) / sampleRate }
}

import AVFoundation

enum AudioIO {
    /// Load any audio file as mono float (channels averaged).
    static func load(_ url: URL) throws -> AudioBuffer {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let fmt = file.processingFormat
        let total = AVAudioFrameCount(file.length)
        guard total > 0, let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: total) else {
            return AudioBuffer(samples: [], sampleRate: fmt.sampleRate)
        }
        let chs = Int(fmt.channelCount)
        var out: [Float] = []
        out.reserveCapacity(Int(total))
        // One read can stop short of the end (seen: 779 frames on a 74 s float WAV), so read until EOF.
        while file.framePosition < file.length {
            try file.read(into: buf)
            let n = Int(buf.frameLength)
            guard n > 0, let data = buf.floatChannelData else { break }
            if chs == 1 {
                out.append(contentsOf: UnsafeBufferPointer(start: data[0], count: n))
            } else {
                let g = 1 / Float(chs)
                for i in 0..<n {
                    var v: Float = 0
                    for c in 0..<chs { v += data[c][i] }
                    out.append(v * g)
                }
            }
        }
        return AudioBuffer(samples: out, sampleRate: fmt.sampleRate)
    }

    static func save(_ buf: AudioBuffer, to url: URL, format: WavWriter.Format = .pcm24) throws {
        let w = try WavWriter(url: url, sampleRate: Int(buf.sampleRate.rounded()), format: format)
        try w.write(buf.samples)
        try w.close()
    }

    /// High-quality sample rate conversion via AVAudioConverter.
    static func resample(_ buf: AudioBuffer, to rate: Double) -> AudioBuffer {
        guard abs(buf.sampleRate - rate) > 0.5, !buf.samples.isEmpty else { return buf }
        let inFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: buf.sampleRate, channels: 1, interleaved: false)!
        let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        guard let conv = AVAudioConverter(from: inFmt, to: outFmt) else { return buf }
        conv.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        conv.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
        let inBuf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: AVAudioFrameCount(buf.samples.count))!
        inBuf.frameLength = inBuf.frameCapacity
        buf.samples.withUnsafeBufferPointer { inBuf.floatChannelData![0].update(from: $0.baseAddress!, count: $0.count) }
        let cap = AVAudioFrameCount(Double(buf.samples.count) * rate / buf.sampleRate) + 4096
        let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: cap)!
        var fed = false
        var err: NSError?
        conv.convert(to: outBuf, error: &err) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true
            status.pointee = .haveData
            return inBuf
        }
        let n = Int(outBuf.frameLength)
        let out = Array(UnsafeBufferPointer(start: outBuf.floatChannelData![0], count: n))
        return AudioBuffer(samples: out, sampleRate: rate)
    }
}
