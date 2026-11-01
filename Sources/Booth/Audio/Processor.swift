import Foundation

enum ProcessorError: LocalizedError {
    case enhancerMissing
    case enhancerFailed(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .enhancerMissing: return "DeepFilterNet isn't installed. Run scripts/install-models.sh, or turn the enhancer off."
        case let .enhancerFailed(msg): return "DeepFilterNet failed: \(msg)"
        case .cancelled: return "Cancelled"
        }
    }
}

/// Runs the full cleanup chain. Pure function of (input, settings); safe to call from any thread.
enum Processor {
    /// Bumped when the chain itself changes (not its settings), so a take processed by an older chain is redone.
    static let version = 2

    static let outputRate = 48000.0

    static var supportDir: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Booth", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var deepFilterURL: URL? {
        let candidates = [supportDir.appendingPathComponent("deep-filter"),
                          URL(fileURLWithPath: "/opt/homebrew/bin/deep-filter"),
                          URL(fileURLWithPath: "/usr/local/bin/deep-filter")]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// `progress` gets (0…1, stage name). `isCancelled` is polled between stages.
    static func run(_ input: AudioBuffer, settings s: ChainSettings,
                    progress: ((Double, String) -> Void)? = nil,
                    isCancelled: () -> Bool = { false }) throws -> AudioBuffer {
        func step(_ p: Double, _ name: String) throws {
            if isCancelled() { throw ProcessorError.cancelled }
            progress?(p, name)
        }
        try step(0, "Resampling")
        var buf = AudioIO.resample(input, to: outputRate)
        let fs = outputRate
        var x = buf.samples

        if s.inputGainDb != 0 { DSP.applyGain(&x, db: s.inputGainDb) }
        if s.autoGainEnabled, let speech = DSP.blockLevels(x, fs: fs).percentile(0.95) {
            DSP.applyGain(&x, db: max(-20, min(s.autoGainMaxDb, s.autoGainTargetDb - speech)))
        }

        if s.toneRemovalEnabled {
            try step(0.03, "Removing whine and hum")
            DSP.removeTones(&x, fs: fs, tones: DSP.findTones(x, fs: fs, minExcessDb: s.toneMinExcessDb))
        }
        if s.enhancer == .deepFilterNet {
            try step(0.05, "Enhancing (DeepFilterNet)")
            x = try deepFilter(x, attenDb: s.enhanceAttenDb)
        }
        if s.hpfEnabled {
            try step(0.3, "High-pass")
            DSP.highPass(&x, fs: fs, hz: s.hpfHz)
        }
        if s.plosiveEnabled {
            try step(0.31, "Reducing plosives")
            Plosives.reduce(&x, fs: fs, reductionDb: s.plosiveReductionDb, sensitivity: s.plosiveSensitivity)
        }
        if s.denoiseEnabled {
            try step(0.32, "Denoising")
            x = DSP.denoise(x, fs: fs, reductionDb: s.denoiseReductionDb, strength: s.denoiseStrength) {
                progress?(0.32 + 0.4 * $0, "Denoising")
            }
        }
        if s.gateEnabled {
            try step(0.72, "Gate")
            var thr = s.gateThresholdDb
            if s.gateAuto {
                let levels = DSP.blockLevels(x, fs: fs)
                if let floor = levels.percentile(0.1), let speech = levels.percentile(0.95) {
                    // The gate follows sample peaks, which ride ~6 dB over the RMS these levels are measured in.
                    thr = min(floor + s.gateAboveFloorDb + 6, speech - 15)
                }
            }
            DSP.gate(&x, fs: fs, thresholdDb: thr, rangeDb: s.gateRangeDb, releaseMs: s.gateReleaseMs)
        }
        if s.eqEnabled {
            try step(0.76, "EQ")
            DSP.eq(&x, fs: fs, bands: s.eq)
        }
        if s.deessEnabled {
            try step(0.8, "De-essing")
            DSP.deess(&x, fs: fs, freq: s.deessFreq, thresholdDb: s.deessThresholdDb, maxDb: s.deessMaxDb)
        }
        if s.compEnabled {
            try step(0.84, "Compressing")
            DSP.compress(&x, fs: fs, thresholdDb: s.compThresholdDb, ratio: s.compRatio, attackMs: s.compAttackMs,
                         releaseMs: s.compReleaseMs, kneeDb: s.compKneeDb, makeupDb: s.compMakeupDb)
        }
        // where the words are, measured on the voice as compressed (its consonants as bright as they'll be heard)
        // and before any room is added; the gaps are silenced last
        var gapMask: [Bool]?
        if s.gapSilence > 0.01 {
            try step(0.85, "Finding the gaps between words")
            gapMask = Gaps.speechMask(x, fs: fs)
        }
        // Loudness and the limiter, last.
        func level(_ x: inout [Float]) {
            if s.loudnessEnabled {
                let lufs = Loudness.integrated(x, fs: fs)
                if lufs.isFinite {
                    // Cap the boost so a near-silent take doesn't turn into a wall of noise.
                    var gain = min(s.targetLUFS - lufs, 30)
                    if s.limiterEnabled {
                        // The limiter shaves loudness off the peaks, so measure after it and top up toward the target.
                        // The top-up is capped at 6 dB: past that the limiter is squashing speech and it distorts,
                        // so a very loud target lands as loud as it can go cleanly instead.
                        let base = x, first = gain
                        var prev: (gain: Double, lufs: Double)?
                        for _ in 0..<8 {
                            x = base
                            DSP.applyGain(&x, db: gain)
                            DSP.limit(&x, fs: fs, ceilingDb: s.ceilingDb, lookaheadMs: s.limiterLookaheadMs, releaseMs: s.limiterReleaseMs)
                            let now = Loudness.integrated(x, fs: fs)
                            let short = s.targetLUFS - now
                            if abs(short) < 0.2 { break }
                            // Secant step: the limiter gives back less than a dB per dB once it's working.
                            var step = short
                            if let prev, now - prev.lufs > 0.05 { step = short * (gain - prev.gain) / (now - prev.lufs) }
                            prev = (gain, now)
                            let next = min(gain + step, first + 6, 30)
                            if next <= gain + 0.05 { break }
                            gain = next
                        }
                        // Keep inter-sample peaks a little over the sample ceiling at most (the estimate reads ~0.1 dB low, so aim 0.35 over to stay ≤ ceiling + 0.5 dB).
                        let tp = DSP.truePeakDb(x)
                        if tp > s.ceilingDb + 0.35 { DSP.applyGain(&x, db: s.ceilingDb + 0.35 - tp) }
                    } else {
                        DSP.applyGain(&x, db: gain)
                    }
                }
            }
            if s.limiterEnabled {
                if !s.loudnessEnabled {
                    DSP.limit(&x, fs: fs, ceilingDb: s.ceilingDb, lookaheadMs: s.limiterLookaheadMs, releaseMs: s.limiterReleaseMs)
                }
            } else {
                // Never write overs, even with the limiter off.
                let p = DSP.peak(x)
                if p > 1 { DSP.applyGain(&x, db: -DSP.gainToDb(p)) }
            }
        }
        // Studio: the tone is matched on the voice as it'll be heard, after compression (which brings the quieter,
        // brighter consonants up against the vowels) and after the limiter (which shaves the loud, bass-heavy
        // peaks). So: match, warm, room, level; measure the finished balance; aim off by what it missed; again.
        if s.studioEnabled {
            try step(0.86, "Studio tone")
            let pre = x
            let start = Studio.balance(pre, fs: fs)
            let goal = Studio.goal(start, amount: s.studioTone)
            var aim = goal
            for pass in 0..<3 {
                if pass > 0 { try step(0.86 + 0.03 * Double(pass), "Studio tone (\(pass + 1))") }
                x = pre
                if s.studioTone > 0.01 { Studio.matchTone(&x, fs: fs, goal: aim, start: start) }
                Studio.warm(&x, fs: fs, amount: s.warmth)
                if s.room > 0.01 { Studio.room(&x, fs: fs, amount: s.room) }
                level(&x)
                guard s.studioTone > 0.01 else { break }
                let miss = zip(goal, Studio.balance(x, fs: fs)).map { $0 - $1 }
                if miss.dropFirst().allSatisfy({ abs($0) < 0.75 }) || pass == 2 { break }
                aim = zip(aim, miss).map { $0 + $1 }
            }
        } else {
            try step(0.9, "Loudness")
            level(&x)
        }
        if let gapMask {
            try step(0.98, "Silencing between words")
            Gaps.apply(&x, fs: fs, mask: gapMask, amount: s.gapSilence)
        }
        try step(1, "Done")
        buf.samples = x
        return buf
    }

    /// DeepFilterNet 3 via the `deep-filter` CLI. Needs 48 kHz input, which we already have.
    private static func deepFilter(_ x: [Float], attenDb: Double) throws -> [Float] {
        guard let exe = deepFilterURL else { throw ProcessorError.enhancerMissing }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("booth-df-\(UUID().uuidString)")
        let outDir = tmp.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let inURL = tmp.appendingPathComponent("in.wav")
        try AudioIO.save(AudioBuffer(samples: x, sampleRate: outputRate), to: inURL, format: .float32)

        let p = Process()
        p.executableURL = exe
        var args = ["-o", outDir.path]
        if attenDb < 100 { args = ["--atten-lim-db", String(Int(attenDb))] + args }
        p.arguments = args + [inURL.path]
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        // Read stderr before waiting so a chatty process can't fill the pipe and block.
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            let msg = String(data: errData, encoding: .utf8)?.split(separator: "\n").last.map(String.init) ?? "exit \(p.terminationStatus)"
            throw ProcessorError.enhancerFailed(msg)
        }
        let out = outDir.appendingPathComponent("in.wav")
        let y = try AudioIO.load(out)
        let res = abs(y.sampleRate - outputRate) > 0.5 ? AudioIO.resample(y, to: outputRate) : y
        // DeepFilterNet can trim or pad a few samples; keep the take's length.
        var s = res.samples
        if s.count > x.count { s.removeLast(s.count - x.count) }
        else if s.count < x.count { s += [Float](repeating: 0, count: x.count - s.count) }
        return s
    }
}
