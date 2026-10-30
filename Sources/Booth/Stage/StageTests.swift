import AppKit
import AVFoundation

/// Headless checks for Stage's capture layer.
///
/// - `Booth events-test <out-dir>`: the event pipeline without any capture (no permissions needed): clock, pauses,
///   coordinate conversion for display / window / region at scale 2, events.json and recording.json round trips,
///   the mic pause cut.
/// - `Booth record-test <seconds> <out-dir> [--camera] [--system-audio] [--no-mic]`: a real recording of the main
///   display. Run it as the app so macOS applies Booth's privacy grants:
///   `open -n ~/Applications/Booth.app --args record-test 5 /tmp/out`. It writes `<out-dir>/result.json`.
enum StageTests {
    static func events(_ args: [String]) {
        let out = URL(fileURLWithPath: args.first ?? NSTemporaryDirectory() + "booth-events-test", isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var failed = false
        func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failed = true } }
        func near(_ a: Double, _ b: Double, _ tol: Double = 0.0005) -> Bool { abs(a - b) <= tol }

        // Clock: ticks ↔ nanoseconds ↔ seconds.
        let zero = CaptureClock.ticks(seconds: 1000)
        let at = { (s: Double) in zero + CaptureClock.ticks(seconds: s) }
        check(near(CaptureClock.seconds(at(2.5), minus: zero), 2.5, 1e-6), "host ticks to seconds")
        check(abs(Int64(CaptureClock.nanoseconds(CaptureClock.ticks(nanoseconds: 123_456_789_000))) - 123_456_789_000) < 100, "ticks ↔ nanoseconds")
        check(near(CaptureClock.seconds(at(1), minus: at(3)), -2, 1e-6), "negative offsets")

        // Pauses: 2 s → 3 s and 4 s → 4.5 s.
        let pauses = PauseLedger()
        pauses.pause(at: at(2)); pauses.resume(at: at(3))
        pauses.pause(at: at(4)); pauses.resume(at: at(4.5))
        check(pauses.isPaused(at(2.5)) && !pauses.isPaused(at(3.5)), "pause spans")
        check(near(CaptureClock.seconds(pauses.pausedTicks(before: at(5)), minus: 0), 1.5, 1e-6), "paused time before a sample")

        // Display: whole display at scale 2.
        var raw = RawEventLog()
        raw.moves = [.init(host: at(0.5), point: CGPoint(x: 100, y: 50), cursor: "arrow"),
                     .init(host: at(2.5), point: CGPoint(x: 1, y: 1), cursor: "arrow"),        // paused: dropped
                     .init(host: at(3.5), point: CGPoint(x: 756, y: 491), cursor: "iBeam"),
                     .init(host: at(5), point: CGPoint(x: 0, y: 0), cursor: "arrow")]
        raw.clicks = [.init(host: at(3.5), point: CGPoint(x: 756, y: 491), button: "left", phase: "down", count: 1)]
        raw.keys = [.init(host: at(1), keyCode: 0, chars: "a", modifiers: ["cmd"], phase: "down")]
        raw.scrolls = [.init(host: at(1.2), point: CGPoint(x: 10, y: 10), dx: 0, dy: -3)]
        raw.windows = [.init(host: at(0), bundleID: "com.apple.finder", app: "Finder", title: "Desktop", rect: CGRect(x: 100, y: 100, width: 400, height: 300))]
        raw.cursors = ["arrow": .init(file: "cursors/arrow.png", hotspot: CGPoint(x: 8, y: 6), size: CGSize(width: 48, height: 64), system: "arrow")]
        let display = raw.finish(zero: zero, geometry: CaptureGeometry(rect: CGRect(x: 0, y: 0, width: 1512, height: 982), scale: 2), pauses: pauses)
        check(display.moves.count == 3, "paused move dropped (\(display.moves.count) of 4 kept)")
        check(near(display.moves[0].t, 0.5) && display.moves[0].x == 200 && display.moves[0].y == 100, "display: point to pixels")
        check(near(display.moves[1].t, 2.5) && display.moves[1].x == 1512 && display.moves[1].y == 982, "display: time after a pause")
        check(near(display.moves[2].t, 3.5), "display: time after two pauses (5 s → 3.5 s)")
        check(display.windows.first?.rect == CGRect(x: 200, y: 200, width: 800, height: 600), "window rects in pixels")

        // Region at (300, 100), 640×360 points.
        var r2 = RawEventLog()
        r2.moves = [.init(host: at(0.1), point: CGPoint(x: 310, y: 110), cursor: "arrow"),
                    .init(host: at(0.2), point: CGPoint(x: 200, y: 90), cursor: "arrow")]
        let region = r2.finish(zero: zero, geometry: CaptureGeometry(rect: CGRect(x: 300, y: 100, width: 640, height: 360), scale: 2), pauses: PauseLedger())
        check(region.moves[0].x == 20 && region.moves[0].y == 20, "region: point to pixels")
        check(region.moves[1].x == -200 && region.moves[1].y == -20, "region: out-of-frame points kept")

        // Window that moves 50 points right at 1 s.
        var geo = CaptureGeometry(rect: CGRect(x: 100, y: 200, width: 800, height: 600), scale: 2, host: zero)
        geo.moved(to: CGRect(x: 150, y: 200, width: 800, height: 600), at: at(1))
        var r3 = RawEventLog()
        r3.moves = [.init(host: at(0.5), point: CGPoint(x: 160, y: 210), cursor: "arrow"),
                    .init(host: at(1.5), point: CGPoint(x: 160, y: 210), cursor: "arrow")]
        let window = r3.finish(zero: zero, geometry: geo, pauses: PauseLedger())
        check(window.moves[0].x == 120 && window.moves[0].y == 20, "window: point to pixels")
        check(window.moves[1].x == 20, "window: follows the window when it moves")

        // events.json round trip.
        let url = out.appendingPathComponent(RecordingFormat.eventsFile)
        do {
            try display.write(to: url)
            let back = try EventLog.read(url)
            check(back.moves.count == 3 && back.clicks.count == 1 && back.keys.count == 1 && back.scrolls.count == 1
                  && back.windows.count == 1 && back.cursors["arrow"]?.system == "arrow", "events.json round trip")
            check(back.keys.first?.modifiers == ["cmd"] && back.clicks.first?.button == "left", "events.json fields")
            let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
            check((json?["moves"] as? [[Any]])?.first?.count == 4 && (json?["clicks"] as? [[Any]])?.first?.count == 6,
                  "events.json row shapes match the format doc")
        } catch { check(false, "events.json: \(error)") }

        // recording.json round trip.
        let m = RecordingManifest(id: "20261030-101500", created: Date(timeIntervalSince1970: 1_793_000_000),
                                  source: .init(kind: "region", displayID: 1, windowID: nil, app: nil, title: nil,
                                                rectPoints: [300, 100, 640, 360], scale: 2, pixelSize: [1280, 720]),
                                  clock: .init(hostTimeZero: CaptureClock.nanoseconds(zero)), duration: 3.5,
                                  streams: ["screen": .init(file: "screen.mov", hostTimeStart: CaptureClock.nanoseconds(zero), fps: 60, start: 0, duration: 3.5),
                                            "mic": .init(file: "mic.wav", hostTimeStart: CaptureClock.nanoseconds(at(-0.02)), device: "Mic", start: -0.02, duration: 3.52)],
                                  markers: [.init(t: 1.25, label: "")])
        do {
            try FileManager.default.createDirectory(at: out.appendingPathComponent("test.boothrec"), withIntermediateDirectories: true)
            try RecordingFormat.encoder.encode(m).write(to: out.appendingPathComponent("test.boothrec/recording.json"))
            let back = try RecordingFormat.readManifest(out.appendingPathComponent("test.boothrec"))
            check(back.streams["mic"]?.start == -0.02 && back.clock.hostTimeZero == m.clock.hostTimeZero && back.source.pixelSize == [1280, 720],
                  "recording.json round trip")
        } catch { check(false, "recording.json: \(error)") }

        // Mic: 3 s at 48 kHz starting at 0, paused 1 → 1.5 s.
        let samples = (0..<144_000).map { Float($0) }
        let cut = StageRecorder.cut(samples, rate: 48000, firstHost: zero, spans: [(at(1), at(1.5))])
        check(cut.count == 120_000 && cut[47_999] == 47_999 && cut[48_000] == 72_000, "mic pause cut (3 s → 2.5 s, joins at 1 s)")

        // Project wiring: a recording becomes the picture plus Stage tracks.
        var p = Project(id: "events-test", title: "t", scriptPath: nil, videoPath: "/x.mov", referencePath: nil, videoDuration: 1, lines: [])
        let bundle = p.dir.appendingPathComponent("recordings/test.boothrec")
        var m2 = m; m2.streams["camera"] = .init(file: "camera.mov", hostTimeStart: 0, start: 0.1, duration: 3.3)
        p.addRecording(bundle, manifest: m2, asPicture: true)
        check(p.videoPath == bundle.appendingPathComponent("screen.mov").path && p.videoDuration == 3.5, "recording as the picture")
        // A stream that began before the first screen frame starts at 0 and skips its lead-in (a composition can't
        // hold negative times), so the mic at −0.02 s starts at 0 with its first 0.02 s skipped.
        let micClip = p.timeline.track(role: StageTrack.mic)?.clips.first
        check(p.timeline.track(role: StageTrack.camera)?.clips.first?.start == 0.1 && micClip?.start == 0
              && abs((micClip?.sourceIn ?? 0) - 0.02) < 1e-9,
              "camera and mic placed by their stream offsets")
        check(p.timeline.sources.contains { $0.kind == .recording && $0.relative == true && $0.path == "recordings/test.boothrec" },
              "recording source is relative to the project")
        check(p.timeline.track(role: TrackRole.picture)?.clips.first?.params?["recording"]?.string == "rec-20261030-101500",
              "picture clip points at its recording (for the events)")

        // The screen writer, fed synthetic frames: 30 fps for 3 s, paused 1.0 → 1.5 s, stopped at 3.5 s on a still screen.
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            defer { sem.signal() }
            do {
                let ledger = PauseLedger()
                let cap = ScreenCapture.offline(rect: CGRect(x: 0, y: 0, width: 320, height: 180), scale: 2, fps: 30, pauses: ledger)
                let movie = out.appendingPathComponent("writer-test.mov")
                try cap.startWriter(movie)
                let base = mach_absolute_time()
                let host = { (s: Double) in base + CaptureClock.ticks(seconds: s) }
                ledger.pause(at: host(1.0)); ledger.resume(at: host(1.5))
                for k in 0..<90 {
                    guard let pb = solidFrame(width: 640, height: 360, luma: UInt8(16 + k * 2)) else { continue }
                    cap.ingestForTest(pb, host: host(Double(k) / 30))
                }
                let res = try await cap.finish(stopHost: host(3.5))
                check(cap.framesWritten == 76, "writer: 75 frames kept outside the pause, plus the tail frame (\(cap.framesWritten))")
                check(near(res.duration, 3.0, 0.002), "writer: duration 3.5 s minus the 0.5 s pause (\(String(format: "%.3f", res.duration)) s)")
                let asset = AVURLAsset(url: movie)
                let dur = try await asset.load(.duration).seconds
                guard let track = try await asset.loadTracks(withMediaType: .video).first else { check(false, "writer: no video track"); return }
                let size = try await track.load(.naturalSize)
                let codec = try await track.load(.formatDescriptions).first.map { CMFormatDescriptionGetMediaSubType($0) }
                check(near(dur, 3.0, 0.02) && size == CGSize(width: 640, height: 360), "writer: movie reads back 640×360, \(String(format: "%.3f", dur)) s")
                check(codec == kCMVideoCodecType_HEVC, "writer: HEVC")
                let reader = try AVAssetReader(asset: asset)
                let o = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                reader.add(o)
                reader.startReading()
                var times: [Double] = []
                while let sb = o.copyNextSampleBuffer() { if CMSampleBufferGetNumSamples(sb) > 0 { times.append(CMSampleBufferGetPresentationTimeStamp(sb).seconds) } }
                let t0 = times.first ?? 0
                let rel = times.map { $0 - t0 }.sorted()
                let gaps = zip(rel.dropFirst(), rel).map { $0 - $1 }
                let maxGap = gaps.dropLast().max() ?? 0
                check(rel.count == 76 && maxGap < 1.0 / 30 + 0.002, "writer: no hole where the pause was (largest gap \(String(format: "%.4f", maxGap)) s)")
                check(near(rel.last ?? 0, 3.0 - 1.0 / 30, 0.002), "writer: tail frame one frame before the stop (\(String(format: "%.3f", rel.last ?? 0)) s)")
            } catch {
                check(false, "writer: \(error.localizedDescription)")
            }
        }
        sem.wait()

        print(failed ? "FAILED" : "ALL PASS")
        exit(failed ? 1 : 0)
    }

    /// A flat grey 4:2:0 frame.
    static func solidFrame(width: Int, height: Int, luma: UInt8) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &pb)
        guard let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        if let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0) { memset(y, Int32(luma), CVPixelBufferGetBytesPerRowOfPlane(pb, 0) * height) }
        if let c = CVPixelBufferGetBaseAddressOfPlane(pb, 1) { memset(c, 128, CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * height / 2) }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return pb
    }

    // MARK: - Real recording

    static func record(_ args: [String]) {
        guard args.count >= 2, let secs = Double(args[0]) else {
            print("usage: Booth record-test <seconds> <out-dir> [--camera] [--system-audio] [--no-mic]"); exit(2)
        }
        let out = URL(fileURLWithPath: (args[1] as NSString).expandingTildeInPath, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            let result = await runRecording(seconds: secs, out: out, camera: args.contains("--camera"),
                                            systemAudio: args.contains("--system-audio"), mic: !args.contains("--no-mic"))
            let data = (try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])) ?? Data()
            try? data.write(to: out.appendingPathComponent("result.json"))
            print(String(decoding: data, as: UTF8.self))
            exit(result["error"] == nil ? 0 : 3)
        }
        app.run()
    }

    @MainActor
    private static func runRecording(seconds: Double, out: URL, camera: Bool, systemAudio: Bool, mic: Bool) async -> [String: Any] {
        var r: [String: Any] = ["permissions": Dictionary(uniqueKeysWithValues: CapturePermission.allCases.map { ($0.rawValue, $0.granted) })]
        guard CapturePermission.screen.granted else {
            r["error"] = "Screen Recording isn't granted to Booth (System Settings → Privacy & Security → Screen & System Audio Recording)"
            return r
        }
        do {
            var config = StageConfig(target: .display(CGMainDisplayID()))
            config.systemAudio = systemAudio
            if mic, let id = Devices.defaultInputID(), let d = Devices.inputs().first(where: { $0.id == id }) { config.mic = d }
            if camera, let d = CameraCapture.devices().first {
                let cam = CameraCapture(device: d, pauses: PauseLedger())
                try cam.startSession()
                config.camera = cam
            }
            let rec = try await StageRecorder.begin(config, in: out)
            try await rec.waitForFirstFrame()
            // A pause in the middle checks that every stream drops the same span.
            try await Task.sleep(nanoseconds: UInt64(seconds * 0.4 * 1e9))
            rec.mark("middle")
            rec.pause()
            try await Task.sleep(nanoseconds: 1_000_000_000)
            rec.resume()
            try await Task.sleep(nanoseconds: UInt64(seconds * 0.6 * 1e9))
            let res = try await rec.finish()
            r["bundle"] = res.bundle.path
            r["duration"] = res.manifest.duration
            r["expectedDuration"] = seconds
            r["screenFrames"] = res.screenFrames
            r["screenDropped"] = res.screenDropped
            r["fps"] = res.manifest.duration > 0 ? Double(res.screenFrames) / res.manifest.duration : 0
            r["pixelSize"] = res.manifest.source.pixelSize
            r["streams"] = res.manifest.streams.mapValues { ["start": $0.start ?? 0, "duration": $0.duration ?? 0] }
            r["events"] = ["moves": res.events.moves.count, "clicks": res.events.clicks.count, "keys": res.events.keys.count,
                           "scrolls": res.events.scrolls.count, "windows": res.events.windows.count, "cursors": res.events.cursors.count]
            r["cursors"] = res.events.cursors.mapValues { $0.system ?? "custom" }
            r["inputSource"] = res.inputSource.rawValue
            r["markers"] = res.manifest.markers.map(\.t)
            r["cameraFrames"] = res.cameraFrames
            r["systemBuffers"] = res.systemBuffers
            // Read the files back.
            var files: [String: Any] = [:]
            for s in RecordingFormat.Stream.allCases {
                let u = res.bundle.appendingPathComponent(s.file)
                guard FileManager.default.fileExists(atPath: u.path) else { continue }
                var f: [String: Any] = ["bytes": (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int) ?? 0]
                let asset = AVURLAsset(url: u)
                f["duration"] = (try? await asset.load(.duration).seconds) ?? 0
                if let v = try? await asset.loadTracks(withMediaType: .video).first {
                    f["size"] = (try? await v.load(.naturalSize)).map { [$0.width, $0.height] } ?? []
                    f["nominalFPS"] = (try? await v.load(.nominalFrameRate)) ?? 0
                    f["codec"] = (try? await v.load(.formatDescriptions))?.first.map { fourCC(CMFormatDescriptionGetMediaSubType($0)) } ?? ""
                }
                files[s.rawValue] = f
            }
            r["files"] = files
        } catch {
            r["error"] = error.localizedDescription
        }
        return r
    }

    private static func fourCC(_ c: FourCharCode) -> String {
        String(bytes: [24, 16, 8, 0].map { UInt8((c >> $0) & 0xff) }, encoding: .ascii) ?? "\(c)"
    }
}
