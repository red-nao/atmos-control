// SpatialEngine/Decorrelator.swift — deterministic quadrature + bounded-group-delay
// phase tables for the surround and height ambience channels.
//
// Two mechanisms work together here:
//   1. Base quadrature offsets between left/right speaker pairs (±45°, etc., zero group
//      delay): guarantees that even below 250 Hz — where group-delay excursion is faded
//      out to keep bass tight — out-of-phase stereo ambience (A_L ≈ -A_R) never cancels
//      when AUSpatialMixer sums the input buses into its internal room reverb tank.
//   2. Smoothly interpolated bounded group delay (|τ(f)| ≤ 2.0 ms, well inside the Haas
//      fusion window): decorrelates steady-state reverb across all eight surround/height
//      channels without smearing percussive transients into a "shhh" halo.

import Foundation

enum Decorrelator {
    /// Maximum group delay excursion (2.0 ms keeps transient dispersion tight).
    static let tauMaxSeconds: Float = 0.0020

    /// Quadrature-spaced static phase offsets for Atmos_7_1_4 channels 0…11.
    /// Each L/R pair is separated by ~90°..140° so coherent or anti-phase components
    /// remain orthogonal across ears and inside the shared room-reverb tank.
    private static let baseOffsets: [Float] = [
        0, 0, 0, 0,                                  // L, R, C, LFE (untouched)
        +Float.pi * 0.25, -Float.pi * 0.25,          // Ls, Rs   (90° pair)
        +Float.pi * 0.65, -Float.pi * 0.65,          // Rls, Rrs
        -Float.pi * 0.35, +Float.pi * 0.35,          // Vhl, Vhr
        -Float.pi * 0.75, +Float.pi * 0.75,          // Ltr, Rtr
    ]

    /// Fill `cosTable[ch][0...bins-1]` and `sinTable[ch][0...bins-1]` directly at setup
    /// time so the real-time thread never evaluates trig functions.
    static func fillTrigTables(cosOut: UnsafeMutablePointer<UnsafeMutablePointer<Float>>,
                               sinOut: UnsafeMutablePointer<UnsafeMutablePointer<Float>>,
                               channels: Int, bins: Int, sampleRate: Double, fftSize: Int,
                               tauMax: Float = Decorrelator.tauMaxSeconds) {
        var rng = SplitMix64(seed: 0x5EED_A7_C0FFEE)
        let df = Float(sampleRate / Double(fftSize))
        let twoPiDf = 2 * Float.pi * df
        // Scale the interpolation stride with FFT size (~188 Hz per control point).
        let segment = max(4, Int(round(187.5 / max(Double(df), 1.0))))

        for ch in 0..<channels {
            let cp = cosOut[ch]
            let sp = sinOut[ch]
            if ch <= 3 {
                for k in 0..<bins { cp[k] = 1; sp[k] = 0 }
                continue
            }

            let points = bins / segment + 2
            var taus = [Float](repeating: 0, count: points)
            for i in 0..<points { taus[i] = (rng.nextUnit() * 2 - 1) * tauMax }

            let base = ch < baseOffsets.count ? baseOffsets[ch] : 0
            var acc: Float = 0

            // DC and Nyquist carry purely real values in packed FFT format -> zero phase.
            cp[0] = 1; sp[0] = 0
            if bins > 1 { cp[bins - 1] = 1; sp[bins - 1] = 0 }

            if bins > 2 {
                for k in 1..<(bins - 1) {
                    let pos = Float(k) / Float(segment)
                    let i0 = Int(pos)
                    let frac = pos - Float(i0)
                    let tau = taus[i0] + (taus[min(i0 + 1, points - 1)] - taus[i0]) * frac
                    acc -= twoPiDf * tau
                    let f = Float(k) * df
                    let w: Float = f <= 90 ? 0 : (f >= 260 ? 1 : (f - 90) / 170)
                    let phi = base + acc * w
                    cp[k] = cosf(phi)
                    sp[k] = sinf(phi)
                }
            }
        }
    }
}

/// Tiny deterministic PRNG — reproducible phase curves across launches.
private struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in [0, 1).
    mutating func nextUnit() -> Float { Float(next() >> 40) / Float(1 << 24) }
}
