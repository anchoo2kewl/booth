import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

enum RecorderError: LocalizedError {
    case osStatus(String, OSStatus)
    var errorDescription: String? {
        switch self { case let .osStatus(what, s): return "\(what) failed (OSStatus \(s))" }
    }
}

/// Context touched by the real-time input callback. Everything is preallocated.
final class CaptureContext: @unchecked Sendable {
    var unit: AudioUnit?
    let bufferList: UnsafeMutableAudioBufferListPointer
    let channelBuffers: [UnsafeMutablePointer<Float>]
    let maxFrames: Int
    let channel: Int
    let ring: RingBuffer
    let peakBits = Atomic<UInt32>(0)
    let recording = Atomic<Bool>(false)
    /// Host time (mach units) of the first sample written to the take; 0 until it arrives.
    let firstHostTime = Atomic<UInt64>(0)

    init(channels: Int, channel: Int, maxFrames: Int, ring: RingBuffer) {
        self.maxFrames = maxFrames
        self.channel = channel
        self.ring = ring
        bufferList = AudioBufferList.allocate(maximumBuffers: channels)
        channelBuffers = (0..<channels).map { _ in .allocate(capacity: maxFrames) }
        for i in 0..<channels {
            bufferList[i] = CoreAudioTypes.AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(maxFrames * 4),
                                        mData: UnsafeMutableRawPointer(channelBuffers[i]))
        }
    }

    deinit {
        channelBuffers.forEach { $0.deallocate() }
        free(bufferList.unsafeMutablePointer)
    }
}

private let inputCallback: AURenderCallback = { refCon, flags, timeStamp, bus, frames, _ in
    let ctx = Unmanaged<CaptureContext>.fromOpaque(refCon).takeUnretainedValue()
    guard let unit = ctx.unit, Int(frames) <= ctx.maxFrames else { return noErr }
    for i in 0..<ctx.bufferList.count {
        ctx.bufferList[i].mDataByteSize = frames * 4
    }
    let status = AudioUnitRender(unit, flags, timeStamp, bus, frames, ctx.bufferList.unsafeMutablePointer)
    guard status == noErr else { return status }
    let src = ctx.channelBuffers[ctx.channel]
    var peak: Float = 0
    for i in 0..<Int(frames) { peak = max(peak, abs(src[i])) }
    // Meter keeps the running max until the UI reads (and clears) it.
    let prev = Float(bitPattern: ctx.peakBits.load(ordering: .relaxed))
    if peak > prev { ctx.peakBits.store(peak.bitPattern, ordering: .relaxed) }
    if ctx.recording.load(ordering: .relaxed) {
        if ctx.firstHostTime.load(ordering: .relaxed) == 0 {
            ctx.firstHostTime.store(timeStamp.pointee.mHostTime, ordering: .relaxed)
        }
        ctx.ring.write(src, count: Int(frames))
    }
    return noErr
}

/// Input-only AUHAL bound to one device. Monitoring (meter) runs whenever the unit is started;
/// recording additionally drains audio to disk on a writer thread.
final class Recorder: @unchecked Sendable {
    let device: InputDevice
    let channel: Int
    private(set) var sampleRate: Double = 48000
    private var unit: AudioUnit?
    private var ctx: CaptureContext?
    private var writerThread: Thread?
    private let stopFlag = Atomic<Bool>(false)
    private let framesWritten = Atomic<Int>(0)
    private var writerError: Error?

    init(device: InputDevice, channel: Int) {
        self.device = device
        self.channel = channel
    }

    deinit { stopMonitoring() }

    var seconds: Double { Double(framesWritten.load(ordering: .relaxed)) / sampleRate }
    var droppedFrames: Int { ctx?.ring.droppedFrames ?? 0 }
    /// Host time of the take's first sample (mach absolute units), or 0 before the first buffer lands.
    var firstSampleHostTime: UInt64 { ctx?.firstHostTime.load(ordering: .relaxed) ?? 0 }

    /// Returns and resets the peak since the last call.
    func takePeak() -> Float {
        guard let ctx else { return 0 }
        return Float(bitPattern: ctx.peakBits.exchange(0, ordering: .relaxed))
    }

    func startMonitoring() throws {
        guard unit == nil else { return }
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { throw RecorderError.osStatus("Find AUHAL", -1) }
        var au: AudioUnit?
        try check(AudioComponentInstanceNew(comp, &au), "Create AUHAL")
        guard let au else { throw RecorderError.osStatus("Create AUHAL", -1) }

        do {
            var one: UInt32 = 1, zero: UInt32 = 0
            try check(AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, 4), "Enable input")
            try check(AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &zero, 4), "Disable output")
            var dev = device.id
            try check(AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                           &dev, UInt32(MemoryLayout<AudioDeviceID>.size)), "Set device")

            var hwFormat = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try check(AudioUnitGetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hwFormat, &size), "Get format")
            let channels = Int(hwFormat.mChannelsPerFrame)
            sampleRate = hwFormat.mSampleRate > 0 ? hwFormat.mSampleRate : device.sampleRate

            var client = AudioStreamBasicDescription(
                mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
            try check(AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &client, size), "Set client format")

            var maxFrames: UInt32 = 4096
            size = 4
            AudioUnitGetProperty(au, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, &size)

            // 20 seconds of headroom: the writer thread would have to stall that long to drop audio.
            let ring = RingBuffer(capacity: Int(sampleRate) * 20)
            let ctx = CaptureContext(channels: channels, channel: min(channel, channels - 1),
                                     maxFrames: Int(max(maxFrames, 4096)), ring: ring)
            ctx.unit = au
            self.ctx = ctx

            var cb = AURenderCallbackStruct(inputProc: inputCallback,
                                            inputProcRefCon: Unmanaged.passUnretained(ctx).toOpaque())
            try check(AudioUnitSetProperty(au, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                           &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "Set callback")
            try check(AudioUnitInitialize(au), "Initialize")
            try check(AudioOutputUnitStart(au), "Start")
            unit = au
        } catch {
            AudioComponentInstanceDispose(au)
            ctx = nil
            throw error
        }
    }

    func stopMonitoring() {
        if ctx?.recording.load(ordering: .relaxed) == true { _ = try? stopRecording() }
        guard let au = unit else { return }
        AudioOutputUnitStop(au)
        AudioUnitUninitialize(au)
        AudioComponentInstanceDispose(au)
        unit = nil
        ctx = nil
    }

    func startRecording(to url: URL) throws {
        try startMonitoring()
        guard let ctx else { return }
        let writer = try WavWriter(url: url, sampleRate: Int(sampleRate.rounded()), format: .float32)
        stopFlag.store(false, ordering: .relaxed)
        framesWritten.store(0, ordering: .relaxed)
        writerError = nil
        // Drain anything left from monitoring so the take starts now.
        let junk = UnsafeMutablePointer<Float>.allocate(capacity: 65536)
        while ctx.ring.read(into: junk, max: 65536) > 0 {}
        junk.deallocate()
        ctx.firstHostTime.store(0, ordering: .relaxed)
        ctx.recording.store(true, ordering: .releasing)

        let rate = Int(sampleRate)
        let thread = Thread { [weak self] in
            guard let self else { return }
            let chunk = 16384
            let buf = UnsafeMutablePointer<Float>.allocate(capacity: chunk)
            defer { buf.deallocate() }
            var sinceSync = 0
            func drain() -> Int {
                var total = 0
                while true {
                    let n = ctx.ring.read(into: buf, max: chunk)
                    if n == 0 { break }
                    do { try writer.write(UnsafeBufferPointer(start: buf, count: n)) } catch { self.writerError = error }
                    total += n
                }
                return total
            }
            while !self.stopFlag.load(ordering: .acquiring) {
                let n = drain()
                self.framesWritten.add(n, ordering: .relaxed)
                sinceSync += n
                if sinceSync >= rate { try? writer.sync(); sinceSync = 0 }
                if n == 0 { usleep(10_000) }
            }
            self.framesWritten.add(drain(), ordering: .relaxed)
            do { try writer.close() } catch { self.writerError = error }
        }
        thread.qualityOfService = .userInitiated
        thread.name = "Booth.writer"
        writerThread = thread
        thread.start()
    }

    /// Stops recording, waits for the file to be finalized. Returns duration in seconds.
    @discardableResult
    func stopRecording() throws -> Double {
        ctx?.recording.store(false, ordering: .releasing)
        stopFlag.store(true, ordering: .releasing)
        while let t = writerThread, !t.isFinished { usleep(2_000) }
        writerThread = nil
        if let writerError { throw writerError }
        return seconds
    }

    private func check(_ status: OSStatus, _ what: String) throws {
        if status != noErr { throw RecorderError.osStatus(what, status) }
    }
}
