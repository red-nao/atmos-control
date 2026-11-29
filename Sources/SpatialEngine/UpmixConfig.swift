// SpatialEngine/UpmixConfig.swift — parameters for the STFT 2→N music-oriented upmixer.
//
// The parameter surface is intentionally compact and orthogonal:
//   • Primary controls: Target layout (7.1.4 default / 5.1), Ambience (0…150 %),
//     Center focus (0…100 %, default 25 % for music), and Height (-12…+6 dB, 7.1.4).
//   • Advanced trims: Surround trim (-12…+6 dB), Reflections (-18…+6 dB), FFT size.
//
// Technical invariants (sub-bass preservation, energy-exact frequency crossover, Mid/Side
// Wiener vocal isolation, Gerzon frequency-dependent center panpot law, per-band soft
// transient protection, and quadrature decorrelation) are always active internally.
//
// Lenient Codable decoding ignores removed legacy keys from earlier builds while keeping
// `enabled`, `layout`, and `fftSize` intact.

import Foundation

public enum UpmixLayout: String, Codable, CaseIterable, Sendable, Identifiable {
    case surround51, surround714
    public var id: String { rawValue }
    public var label: String { self == .surround51 ? "5.1" : "7.1.4" }
    /// Channel (= mixer input bus) count, in Atmos_7_1_4 order truncated to size.
    public var channels: Int { self == .surround51 ? 6 : kAtmos714Channels }
}

public struct UpmixConfig: Codable, Equatable, Sendable {
    public var enabled: Bool = false
    /// Default 7.1.4 engages side, rear, and height buses just like native Atmos playback.
    public var layout: UpmixLayout = .surround714
    /// Nominal window at 48 kHz: 2048 (default — 42.7 ms, finer harmonic/chord separation
    /// for music) or 1024 (21.3 ms, lower latency for head tracking / video).
    public var fftSize: Int = 2048

    // MARK: Primary musical controls (live)

    /// Overall spatial expansion of extracted ambience & reflections, in percent (0…150).
    /// 100 % is calibrated to match stereo loudness and natural Atmos-like room depth;
    /// 0 % leaves all ambience in the front stereo image.
    public var ambience: Float = 100            // 0…150 %

    /// How strongly coherent center material (>150 Hz) is anchored to the C speaker (0…100 %).
    /// Default 25 % preserves the natural L/R phantom width and high-frequency clarity of
    /// music mixes while gently stabilizing vocals; raise for dialogue/film.
    public var centerFocus: Float = 25          // 0…100 %

    /// Balance trim for the top front / top rear height channels (-12…+6 dB, 7.1.4 only).
    public var heightTrim: Float = 0            // dB, -12…+6

    // MARK: Minimal advanced trims (live)

    /// Balance trim for the horizontal surround & rear channels (-12…+6 dB).
    public var surroundTrim: Float = 0          // dB, -12…+6

    /// Early-reflection layer trim (-18…+6 dB; -18 dB mutes synthesized reflections).
    public var reflections: Float = 0           // dB, -18…+6

    public init() {}

    /// Effective FFT window length scaled for high-sample-rate devices (e.g. 96/192 kHz)
    /// so the physical window duration (~21 ms or ~43 ms) stays constant across rates.
    public func effectiveFFTSize(sampleRate: Double) -> Int {
        let base = (fftSize == 2048) ? 2048 : 1024
        guard sampleRate > 64_000 else { return base }
        let ratio = sampleRate / 48_000.0
        let pow2 = 1 << max(0, Int(round(log2(ratio))))
        return min(base * pow2, 8192)
    }

    /// Algorithmic latency added by the STFT (one full analysis window).
    public func latencyMS(sampleRate: Double) -> Double {
        let sr = sampleRate > 0 ? sampleRate : 48_000
        return Double(effectiveFFTSize(sampleRate: sr)) / sr * 1000
    }

    enum CodingKeys: String, CodingKey {
        case enabled, layout, fftSize
        case ambience, centerFocus, heightTrim, surroundTrim, reflections
    }

    public init(from decoder: Decoder) throws {
        self.init()
        guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
        enabled      = lenient(c, .enabled, enabled)
        layout       = lenient(c, .layout, layout)
        fftSize      = lenient(c, .fftSize, fftSize)
        ambience     = clampFinite(lenient(c, .ambience, ambience), 0, 150, 100)
        centerFocus  = clampFinite(lenient(c, .centerFocus, centerFocus), 0, 100, 25)
        heightTrim   = clampFinite(lenient(c, .heightTrim, heightTrim), -12, 6, 0)
        surroundTrim = clampFinite(lenient(c, .surroundTrim, surroundTrim), -12, 6, 0)
        reflections  = clampFinite(lenient(c, .reflections, reflections), -18, 6, 0)
        if fftSize != 1024 && fftSize != 2048 { fftSize = 2048 }
    }
}
