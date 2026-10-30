import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

// MARK: - Audio

/// Turns one audio buffer into another. Effects run offline over a whole clip or mix (Booth processes takes after
/// they're recorded), so they can look ahead: loudness normalisation measures the whole thing first.
protocol AudioEffect {
    var name: String { get }
    func process(_ input: AudioBuffer) throws -> AudioBuffer
}

/// Booth's voice cleanup chain (enhance, high-pass, denoise, gate, EQ, de-ess, compress, loudness, limit) as one
/// effect, keyed by its settings.
struct VoiceChainEffect: AudioEffect {
    var settings: ChainSettings
    var name: String { "Voice chain" }
    func process(_ input: AudioBuffer) throws -> AudioBuffer { try Processor.run(input, settings: settings) }
}

struct GainEffect: AudioEffect {
    var db: Double
    var name: String { "Gain" }
    func process(_ input: AudioBuffer) throws -> AudioBuffer {
        var out = input
        DSP.applyGain(&out.samples, db: db)
        return out
    }
}

/// Effects applied one after another.
struct AudioEffectChain: AudioEffect {
    var effects: [any AudioEffect]
    var name: String { effects.map(\.name).joined(separator: " → ") }
    func process(_ input: AudioBuffer) throws -> AudioBuffer {
        try effects.reduce(input) { try $1.process($0) }
    }
}

// MARK: - Video

/// What a video effect sees for one frame.
struct EffectContext {
    /// Timeline time.
    var time: TimelineTime
    /// Seconds since the clip (or track segment) the effect belongs to started; keyframes are on this clock.
    var localTime: Double
    /// Size of the frame being rendered, in pixels.
    var renderSize: CGSize
    var params: [String: Param<Double>]
    var values: [String: JSONValue]

    func number(_ key: String, _ fallback: Double) -> Double { params[key]?.value(at: localTime) ?? fallback }
}

/// Frame in, frame out. Effects are stateless: everything they need comes from the context, so frames can be
/// rendered in any order (scrubbing, export in parallel).
protocol VideoEffect {
    static var kind: String { get }
    func apply(_ image: CIImage, _ ctx: EffectContext) -> CIImage
}

/// An effect as stored on a clip or track: its kind and settings, with numeric settings keyframable.
struct EffectInstance: Codable, Hashable, Identifiable {
    var id: String
    var kind: String
    var enabled: Bool = true
    var params: [String: Param<Double>] = [:]
    var values: [String: JSONValue]?
}

/// Every video effect the app can render, by kind. Modes register theirs (Stage: cursor, zoom, frame; Cutting
/// Room: callouts, blur, …) by adding to `all`.
enum VideoEffects {
    nonisolated(unsafe) static var all: [String: any VideoEffect] = [
        ColorAdjustEffect.kind: ColorAdjustEffect(),
    ]

    static func register(_ effect: any VideoEffect) { all[type(of: effect).kind] = effect }

    /// Apply `instances` in order. Unknown kinds are skipped, so a project made by a newer build still renders.
    static func apply(_ instances: [EffectInstance], to image: CIImage, time: TimelineTime, localTime: Double, size: CGSize) -> CIImage {
        instances.reduce(image) { img, inst in
            guard inst.enabled, let fx = all[inst.kind] else { return img }
            return fx.apply(img, EffectContext(time: time, localTime: localTime, renderSize: size,
                                               params: inst.params, values: inst.values ?? [:]))
        }
    }
}

/// Brightness, contrast and saturation. Small on purpose: it's the reference implementation of `VideoEffect`.
struct ColorAdjustEffect: VideoEffect {
    static let kind = "colorAdjust"
    func apply(_ image: CIImage, _ ctx: EffectContext) -> CIImage {
        let f = CIFilter.colorControls()
        f.inputImage = image
        f.brightness = Float(ctx.number("brightness", 0))
        f.contrast = Float(ctx.number("contrast", 1))
        f.saturation = Float(ctx.number("saturation", 1))
        return f.outputImage?.cropped(to: image.extent) ?? image
    }
}
