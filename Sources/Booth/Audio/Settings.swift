import Foundation

struct EQBand: Codable, Equatable, Identifiable, Hashable {
    enum Kind: String, Codable, CaseIterable { case lowShelf, peak, highShelf, lowPass }
    var id = UUID()
    var kind: Kind
    var freq: Double
    var gainDb: Double
    var q: Double
    var enabled = true
}

/// Every knob of the processing chain. Codable so the MCP server and the UI share it,
/// and so each processed version stores exactly how it was made.
struct ChainSettings: Codable, Equatable {
    enum Enhancer: String, Codable, CaseIterable { case off, deepFilterNet }

    var inputGainDb = 0.0
    /// Brings speech (95th percentile of 50 ms blocks) to `autoGainTargetDb` before any cleanup, so a quiet
    /// recording isn't denoised at a low level and then boosted 30 dB at the end (which makes artifacts audible).
    var autoGainEnabled = true
    var autoGainTargetDb = -20.0
    var autoGainMaxDb = 30.0

    /// Notch out steady whine/hum/beeps found in the quiet parts of the take.
    var toneRemovalEnabled = true
    var toneMinExcessDb = 6.0

    var hpfEnabled = true
    var hpfHz = 80.0

    /// Turn down the low thump of "p" and "b" pops (see Plosives).
    var plosiveEnabled = true
    var plosiveReductionDb = 14.0
    /// 0…1: higher catches milder pops.
    var plosiveSensitivity = 0.75

    var enhancer: Enhancer = Processor.deepFilterURL != nil ? .deepFilterNet : .off
    var enhanceAttenDb = 30.0        // DeepFilterNet attenuation limit; 100 = unlimited

    var denoiseEnabled = true
    var denoiseReductionDb = 14.0    // max attenuation of noise-only bins
    var denoiseStrength = 1.5        // over-subtraction factor

    var gateEnabled = true
    /// When on, the threshold sits `gateAboveFloorDb` over the measured noise floor (and at least 15 dB under speech)
    /// instead of at the fixed `gateThresholdDb`.
    var gateAuto = true
    var gateAboveFloorDb = 9.0
    var gateThresholdDb = -50.0
    var gateRangeDb = 12.0
    var gateReleaseMs = 150.0

    var eqEnabled = true
    var eq: [EQBand] = ChainSettings.sm57EQ

    /// Studio (see Studio): the take's tone EQ'd toward a finished broadcast voice-over (`studioTone` 0…1 is how
    /// far), gentle saturation (`warmth`), and a small room under the voice (`room`, 0 = dry).
    var studioEnabled = true
    var studioTone = 0.8
    var warmth = 0.3
    var room = 0.25

    /// Silence between words (Gaps): breaths, gulps and noise in the pauses go down; 1 = silent, 0 = untouched.
    var gapSilence = 1.0

    var deessEnabled = true
    var deessFreq = 6000.0
    var deessThresholdDb = -30.0
    var deessMaxDb = 8.0

    var compEnabled = true
    var compThresholdDb = -22.0
    var compRatio = 3.0
    var compAttackMs = 8.0
    var compReleaseMs = 140.0
    var compKneeDb = 6.0
    var compMakeupDb = 0.0

    var loudnessEnabled = true
    var targetLUFS = -14.0

    var limiterEnabled = true
    var ceilingDb = -1.5
    var limiterLookaheadMs = 5.0
    var limiterReleaseMs = 80.0

    static let sm57EQ: [EQBand] = [
        EQBand(kind: .peak, freq: 175, gainDb: 2, q: 1.0),
        EQBand(kind: .peak, freq: 4500, gainDb: 4, q: 0.9),
        EQBand(kind: .lowPass, freq: 12000, gainDb: 0, q: 0.707),
    ]

    /// Decode a possibly partial JSON object on top of `base`, so callers can send just the knobs they care about.
    static func merged(_ partial: [String: Any], over base: ChainSettings = ChainSettings()) throws -> ChainSettings {
        let baseData = try JSONEncoder().encode(base)
        var dict = (try JSONSerialization.jsonObject(with: baseData)) as? [String: Any] ?? [:]
        for (k, v) in partial {
            if k == "eq", let bands = v as? [[String: Any]] {
                dict[k] = bands.map { b -> [String: Any] in
                    var b = b
                    if b["id"] == nil { b["id"] = UUID().uuidString }
                    if b["enabled"] == nil { b["enabled"] = true }
                    if b["gainDb"] == nil { b["gainDb"] = 0.0 }
                    if b["q"] == nil { b["q"] = 0.707 }
                    return b
                }
            } else {
                dict[k] = v
            }
        }
        return try JSONDecoder().decode(ChainSettings.self, from: JSONSerialization.data(withJSONObject: dict))
    }

    /// The settings as JSON for a "processed with exactly these" stamp: EQ bands' ids are new on every launch, so
    /// they're left out.
    var signatureJSON: String {
        var c = self
        c.eq = c.eq.map { var b = $0; b.id = UUID(uuid: UUID_NULL); return b }
        let e = JSONEncoder()
        e.outputFormatting = .sortedKeys    // the same settings always read the same
        return (try? e.encode(c)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    var jsonObject: [String: Any] {
        (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(self))) as? [String: Any] ?? [:]
    }
}

extension ChainSettings {
    static let outputLUFSRange = -24.0 ... -10.0

    /// The same settings with the loudness target replaced, when the chain normalises at all.
    func withOutput(lufs: Double?) -> ChainSettings {
        guard let lufs, loudnessEnabled else { return self }
        var s = self
        s.targetLUFS = min(max(lufs, Self.outputLUFSRange.lowerBound), Self.outputLUFSRange.upperBound)
        return s
    }
}

struct Preset: Identifiable, Hashable {
    let name: String
    let summary: String
    let settings: ChainSettings
    var id: String { name }

    static func == (a: Preset, b: Preset) -> Bool { a.name == b.name }
    func hash(into h: inout Hasher) { h.combine(name) }

    static let all: [Preset] = [
        Preset(name: "SM57", summary: "HPF 80, +2 dB @175, +4 dB @4.5k, roll-off 12k, gentle comp, -14 LUFS", settings: ChainSettings()),
        Preset(name: "Podcast", summary: "Warmer, firmer compression, -14 LUFS", settings: {
            var s = ChainSettings()
            s.hpfHz = 70
            s.eq = [
                EQBand(kind: .lowShelf, freq: 120, gainDb: 1.5, q: 0.7),
                EQBand(kind: .peak, freq: 350, gainDb: -2, q: 1.2),
                EQBand(kind: .peak, freq: 3200, gainDb: 2.5, q: 1.0),
                EQBand(kind: .highShelf, freq: 10000, gainDb: 1.5, q: 0.7),
            ]
            s.compThresholdDb = -24; s.compRatio = 4
            return s
        }()),
        Preset(name: "Broadcast", summary: "Dense, bright, -13 LUFS for video platforms", settings: {
            var s = ChainSettings()
            s.hpfHz = 90
            s.eq = [
                EQBand(kind: .peak, freq: 200, gainDb: 1.5, q: 1.0),
                EQBand(kind: .peak, freq: 500, gainDb: -2.5, q: 1.4),
                EQBand(kind: .peak, freq: 5000, gainDb: 3.5, q: 0.8),
                EQBand(kind: .highShelf, freq: 11000, gainDb: 1, q: 0.7),
            ]
            s.compThresholdDb = -26; s.compRatio = 5; s.compAttackMs = 5
            s.targetLUFS = -13
            return s
        }()),
        Preset(name: "Clean only", summary: "Denoise + loudness (-14 LUFS), no colouring", settings: {
            var s = ChainSettings()
            s.eqEnabled = false; s.deessEnabled = false; s.compEnabled = false; s.studioEnabled = false
            return s
        }()),
        Preset(name: "Raw", summary: "Bypass everything except format conversion", settings: {
            var s = ChainSettings()
            s.autoGainEnabled = false; s.toneRemovalEnabled = false; s.enhancer = .off; s.gateEnabled = false
            s.hpfEnabled = false; s.denoiseEnabled = false; s.eqEnabled = false
            s.deessEnabled = false; s.compEnabled = false; s.loudnessEnabled = false; s.limiterEnabled = false; s.studioEnabled = false; s.gapSilence = 0
            return s
        }()),
    ]
}
