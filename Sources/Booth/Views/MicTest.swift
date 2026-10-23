import AVFoundation
import SwiftUI

/// The input meter lives in its own object: it updates 20 times a second, and publishing that from AppState
/// re-rendered the whole window (the transport controls visibly shook).
@MainActor
final class MeterModel: ObservableObject {
    @Published private(set) var db: Double = -90
    @Published private(set) var hold: Double = -90
    private var holdUntil = Date.distantPast

    func update(_ peak: Double) {
        // Fast attack, slow fall; publish only visible changes.
        let next = peak > db ? peak : max(peak, db - 1.5)
        if abs(next - db) >= 0.25 { db = next }
        let now = Date()
        if next >= hold || now > holdUntil {
            if next != hold { hold = next }
            holdUntil = now.addingTimeInterval(1.5)
        }
    }
}

/// Record a few seconds, run the cleanup chain on it, and A/B the result, before committing to a full pass.
@MainActor
final class MicTest: NSObject, ObservableObject, AVAudioPlayerDelegate {
    enum Phase: Equatable { case idle, recording(Date), processing, ready }
    enum Which { case raw, processed }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var analysis: Analysis?
    @Published private(set) var tones: [DSP.Tone] = []
    @Published private(set) var preset: String?
    /// Loudness and peak of the processed clip.
    @Published private(set) var output: Analysis?
    @Published private(set) var playing: Which?
    @Published var error: String?

    let maxSeconds = 8.0
    private var player: AVAudioPlayer?
    private var stopTimer: Timer?
    private weak var recorder: Recorder?

    static var dir: URL {
        let d = Processor.supportDir.appendingPathComponent("MicTest", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    var rawURL: URL { Self.dir.appendingPathComponent("raw.wav") }
    var processedURL: URL { Self.dir.appendingPathComponent("processed.wav") }

    var isRecording: Bool { if case .recording = phase { return true } else { return false } }
    var hasClip: Bool { phase == .ready }

    func start(_ rec: Recorder, preset: Preset, settings: ChainSettings) {
        guard phase != .processing, !isRecording else { return }
        stopPlayback()
        error = nil
        do {
            try rec.startRecording(to: rawURL)
        } catch {
            self.error = error.localizedDescription
            return
        }
        recorder = rec
        phase = .recording(Date())
        stopTimer = Timer.scheduledTimer(withTimeInterval: maxSeconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish(preset: preset, settings: settings) }
        }
    }

    func finish(preset: Preset, settings: ChainSettings) {
        guard isRecording else { return }
        stopTimer?.invalidate()
        stopTimer = nil
        let secs = (try? recorder?.stopRecording()) ?? 0
        recorder = nil
        guard secs > 0.5 else {
            phase = .idle
            error = "Too short: record at least a second"
            return
        }
        process(preset: preset, settings: settings)
    }

    /// Runs the chain on the clip already recorded, so a different preset can be heard on the same words.
    func process(preset: Preset, settings: ChainSettings) {
        guard !isRecording, phase != .processing, FileManager.default.fileExists(atPath: rawURL.path) else { return }
        stopPlayback()
        phase = .processing
        let raw = rawURL, out = processedURL
        Task {
            do {
                let (a, o, t) = try await Task.detached { () -> (Analysis, Analysis, [DSP.Tone]) in
                    let input = try AudioIO.load(raw)
                    let tones = settings.toneRemovalEnabled
                        ? DSP.findTones(input.samples, fs: input.sampleRate, minExcessDb: settings.toneMinExcessDb) : []
                    let processed = try Processor.run(input, settings: settings)
                    try AudioIO.save(processed, to: out, format: .pcm24)
                    return (Analysis.of(input), Analysis.of(processed), tones)
                }.value
                analysis = a
                output = o
                tones = t
                self.preset = preset.name
                phase = .ready
                play(.processed)
            } catch {
                phase = FileManager.default.fileExists(atPath: out.path) ? .ready : .idle
                self.error = error.localizedDescription
            }
        }
    }

    func play(_ w: Which) {
        stopPlayback()
        do {
            let p = try AVAudioPlayer(contentsOf: w == .raw ? rawURL : processedURL)
            p.delegate = self
            p.play()
            player = p
            playing = w
        } catch {
            self.error = error.localizedDescription
        }
    }

    func stopPlayback() {
        player?.stop()
        player = nil
        playing = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            if self.player === p { self.player = nil; self.playing = nil }
        }
    }

    /// One plain-language line about the input level, from the raw clip.
    var hint: String? {
        guard let a = analysis else { return nil }
        if a.clippedSamples > 0 || a.peakDb > -1 {
            return "Clipping. Turn the interface gain down until loud words peak around −12 dBFS."
        }
        if a.peakDb < -24 {
            return "Too quiet. Raise the interface gain until loud words peak around −12 dBFS, and speak 5–10 cm from the mic."
        }
        if a.snrDb < 30 {
            return "Noisy: move closer to the mic, or away from fans, chargers and screens."
        }
        if a.peakDb < -16 { return "A little quiet. A few dB more gain would help." }
        return "Level looks good."
    }
}

struct MicTestPanel: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var test: MicTest

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if test.isRecording {
                    Button { state.toggleMicTest() } label: { Label("Stop", systemImage: "stop.fill") }
                        .tint(.red).buttonStyle(.borderedProminent)
                    if case let .recording(started) = test.phase {
                        TimelineView(.periodic(from: started, by: 0.25)) { ctx in
                            Text(String(format: "%.0f s left", max(0, test.maxSeconds - ctx.date.timeIntervalSince(started))))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Button { state.toggleMicTest() } label: { Label("Test mic", systemImage: "waveform.badge.mic") }
                        .disabled(state.recording != nil || test.phase == .processing)
                        .help("Record \(Int(test.maxSeconds)) s, process it with the current preset, and play it back")
                    if test.phase == .processing { ProgressView().controlSize(.small) }
                }
            }
            if let a = test.analysis {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 2) {
                    GridRow { stat("Peak", a.peakDb); stat("Speech", a.noiseFloorDb + a.snrDb) }
                    GridRow { stat("Floor", a.noiseFloorDb); stat("SNR", a.snrDb, unit: "dB") }
                }
                if let o = test.output {
                    Text(String(format: "Output %.1f LUFS · peak %.1f dBFS", o.lufs, o.peakDb))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                if let h = test.hint {
                    Text(h).font(.caption).foregroundStyle(h == "Level looks good." ? Color.secondary : Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !test.tones.isEmpty {
                    Text("Notched steady tones at " + test.tones.prefix(4).map { String(format: "%.0f Hz", $0.freq) }.joined(separator: ", "))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if test.hasClip {
                HStack(spacing: 6) {
                    playButton("Raw", .raw)
                    playButton(test.preset ?? "Processed", .processed)
                    Button { state.reprocessMicTest() } label: { Image(systemName: "arrow.clockwise") }
                        .help("Process the same clip again with the \(state.presetName) preset")
                }
                .controlSize(.small)
            }
            if let e = test.error { Text(e).font(.caption).foregroundStyle(.red) }
        }
    }

    private func stat(_ label: String, _ v: Double, unit: String = "dBFS") -> some View {
        Text("\(label) \(String(format: "%.0f", v)) \(unit)")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
    }

    private func playButton(_ title: String, _ w: MicTest.Which) -> some View {
        Button {
            if test.playing == w { test.stopPlayback() } else { test.play(w) }
        } label: {
            Label(title, systemImage: test.playing == w ? "stop.fill" : "play.fill").lineLimit(1)
        }
    }
}
