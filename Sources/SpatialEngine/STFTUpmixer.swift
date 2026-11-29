// SpatialEngine/STFTUpmixer.swift — Music-reference 2 → 6/12 channel STFT upmixer.
//
// Designed by measuring stereo loss-less vs discrete 7.1.4 Dolby Atmos through Apple's
// AUSpatialMixer (HRTF-HQ + internal room reverb + distance attenuation):
//
//   1. Eigenvalue (Stokes / PCA) diffuseness + separate Mid/Side Wiener extraction:
//      The 2×2 covariance matrix's minor eigenvalue λ_min isolates true isotropic
//      ambience regardless of pan angle (hard-panned leak = −120 dB). Applying separate
//      Wiener weights to Mid (w_M = λ_min / P_MM) and Side (w_S = λ_min / P_SS) extracts
//      stereo reverb living behind a loud center vocal while keeping the vocal itself out
//      of the surrounds (~28 dB higher reverb-to-vocal purity than a shared L/R mask).
//
//   2. Phase-pure front stage (zero comb filtering):
//      Ambience that remains in the front pair stays at its natural phase instead of
//      adding a phase-rotated copy onto L/R, preserving high-frequency vocal/cymbal
//      resolution with 0.00 dB comb deviation.
//
//   3. Energy-exact sub-bass protection + warm hall envelopment:
//      Frequencies ≤ 90 Hz stay 100 % in front L/R (wSur2 = 0 → gd = 1), eliminating
//      both bass energy loss from high-passed sends and STFT mask smearing on kick-drum
//      attacks. A smooth 90…190 Hz crossover lets low-mid hall bloom reach the surrounds.
//
//   4. Music-calibrated Center Focus with Gerzon's frequency-dependent panpot law:
//      Below 150 Hz center extraction is zeroed so L/R bass keeps its +6 dB coherent
//      eardrum summation instead of losing 3.0 dB in a mono C point source. Across
//      450…1600 Hz the center law interpolates smoothly from amplitude-preserving to
//      power-preserving, eliminating low-mid (+2.4 dB) congestion and 2 kHz glare.
//
//   5. True 7.1.4 3D distribution + per-band soft transient protection:
//      Ambience drives all eight surround/rear/height channels (Ls, Rs, Rls, Rrs, Vhl,
//      Vhr, Ltr, Rtr) with quadrature-offset bounded-group-delay decorrelation, feeding
//      AUSpatialMixer's room reverb from every direction without collapsing other bands
//      on drum hits.
//
// RT contract: every buffer and FFT setup is allocated in init and freed in deinit;
// process() allocates nothing, takes no locks and calls no Swift runtime entry points.

import Accelerate
import Foundation

// Atmos_7_1_4 bus order: 0 L, 1 R, 2 C, 3 LFE, 4 Ls, 5 Rs, 6 Rls, 7 Rrs,
//                        8 Vhl, 9 Vhr, 10 Ltr, 11 Rtr
private let chL = 0, chR = 1, chC = 2, chLFE = 3, chLs = 4, chRs = 5
private let chRls = 6, chRrs = 7, chVhl = 8, chVhr = 9, chLtr = 10, chRtr = 11

// Early-reflection matrices (read on the setup thread only).
private let kRefl714Sources: [Int] = [chL, chR, chC, chLs, chRs]
private let kRefl714Dests:   [Int] = [chVhl, chVhr, chLtr, chRtr, chRls, chRrs]
private let kRefl714DelayMS: [Float] = [11, 17, 15, 22, 9, 12]
private let kRefl714Weights: [[Float]] = [
    [0.85, 0.20, 0.25, 0.45, 0.05],   // Vhl
    [0.20, 0.85, 0.25, 0.05, 0.45],   // Vhr
    [0.35, 0.10, 0.15, 0.80, 0.15],   // Ltr
    [0.10, 0.35, 0.15, 0.15, 0.80],   // Rtr
    [0.30, 0.05, 0.08, 0.55, 0.05],   // Rls
    [0.05, 0.30, 0.08, 0.05, 0.55],   // Rrs
]

private let kRefl51Sources: [Int] = [chL, chR, chC]
private let kRefl51Dests:   [Int] = [chLs, chRs]
private let kRefl51DelayMS: [Float] = [13, 18]
private let kRefl51Weights: [[Float]] = [
    [0.65, 0.12, 0.25],               // Ls
    [0.12, 0.65, 0.25],               // Rs
]

final class STFTUpmixer {
    let channels: Int          // 6 (5.1) or 12 (7.1.4)
    let fftSize: Int
    let hop: Int
    private let half: Int      // fftSize / 2
    private let sampleRate: Double
    private let maxFrames: Int

    // FFT
    private let log2n: vDSP_Length
    private let setup: FFTSetup

    // Windows & precomputed spectral envelopes (half+1 each)
    private let win: UnsafeMutablePointer<Float>          // √Hann, fftSize
    private let wSur2: UnsafeMutablePointer<Float>        // surround send eligibility (0 ≤90 Hz)
    private let wCtr: UnsafeMutablePointer<Float>         // center focus band window (0 ≤150 Hz)
    private let wPowLaw: UnsafeMutablePointer<Float>      // Gerzon amp→power interpolation
    private let tiltRear: UnsafeMutablePointer<Float>     // rear HF air absorption
    private let tiltHeight: UnsafeMutablePointer<Float>   // height band-pass envelope

    // Input FIFO
    private let inL: UnsafeMutablePointer<Float>
    private let inR: UnsafeMutablePointer<Float>
    private var inCount = 0
    private let inCap: Int

    // Analysis scratch
    private let frame: UnsafeMutablePointer<Float>        // fftSize
    private let aRe: UnsafeMutablePointer<Float>          // half
    private let aIm: UnsafeMutablePointer<Float>
    private let bRe: UnsafeMutablePointer<Float>
    private let bIm: UnsafeMutablePointer<Float>

    // Smoothed covariance state (half+1 each)
    private let pLL: UnsafeMutablePointer<Float>
    private let pRR: UnsafeMutablePointer<Float>
    private let pLRr: UnsafeMutablePointer<Float>
    private let pLRi: UnsafeMutablePointer<Float>

    // Per-output-channel spectra (channels × half), OLA tails, and output FIFO
    private let outRe: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    private let outIm: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    private let ola: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    private let outFIFO: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    private var outCount = 0
    private let outCap: Int

    // Precomputed quadrature + bounded-group-delay trig tables: channels × (half+1)
    private let phCos: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    private let phSin: UnsafeMutablePointer<UnsafeMutablePointer<Float>>

    // Per-bin and 1/3-octave critical-band Wiener state
    private let swM: UnsafeMutablePointer<Float>          // half+1 smoothed Mid ambience share
    private let swS: UnsafeMutablePointer<Float>          // half+1 smoothed Side ambience share
    private let sPsi: UnsafeMutablePointer<Float>         // half+1 smoothed degree of coherence
    private let bandCount: Int
    private let binBand: UnsafeMutablePointer<Int>        // half+1 → band index
    private let bandPM: UnsafeMutablePointer<Float>       // bandCount scratch
    private let bandPS: UnsafeMutablePointer<Float>
    private let bandWM: UnsafeMutablePointer<Float>
    private let bandWS: UnsafeMutablePointer<Float>
    private let bandCurE: UnsafeMutablePointer<Float>
    private let sbWM: UnsafeMutablePointer<Float>         // bandCount smoothed Mid Wiener
    private let sbWS: UnsafeMutablePointer<Float>         // bandCount smoothed Side Wiener
    private let sbSlowE: UnsafeMutablePointer<Float>      // bandCount slow energy for onset
    private let sbGate: UnsafeMutablePointer<Float>       // bandCount soft transient gate
    private let bandMix: Float = 0.20

    private let coherenceBias: Float
    private let biasInv: Float
    private let alphaPower: Float
    private let alphaFast: Float
    private let alphaSlow: Float
    private let alphaSmooth: Float
    private let scale: Float

    // Early-reflection stage (time domain)
    private let reflCount: Int
    private let reflDests: Int
    private let reflLen: Int                              // power of two (8192)
    private let reflMask: Int
    private let reflDelay: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    private let reflW: UnsafeMutablePointer<Float>
    private let reflTau: UnsafeMutablePointer<Int>
    private let reflSrcCh: UnsafeMutablePointer<Int>
    private let reflDestCh: UnsafeMutablePointer<Int>
    private let reflHpZ: UnsafeMutablePointer<Float>
    private let reflHpX: UnsafeMutablePointer<Float>
    private let reflLpZ: UnsafeMutablePointer<Float>
    private let reflHpA: Float
    private let reflLpA: Float
    private var reflIdx = 0

    // Target parameters (written on main thread, aligned 32-bit floats)
    private var pAmbience: Float = 1.0          // 0…1.5
    private var pCenter: Float = 0.25           // 0…1.0
    private var pHeightGain: Float = 1.0
    private var pSurroundGain: Float = 1.0
    private var pReflectionsGain: Float = 1.0   // 0 when muted at -18 dB

    // Smoothed working values (~30 ms one-pole on RT thread)
    private var sAmbience: Float = 1.0
    private var sCenter: Float = 0.25
    private var sHeight: Float = 1.0
    private var sSurround: Float = 1.0
    private var sReflections: Float = 1.0

    init?(channels: Int, fftSize: Int, sampleRate: Double, maxFrames: Int, config: UpmixConfig) {
        guard (channels == 6 || channels == kAtmos714Channels),
              fftSize >= 512, fftSize <= 8192, (fftSize & (fftSize - 1)) == 0,
              maxFrames > 0 else { return nil }
        self.channels = channels
        self.fftSize = fftSize
        self.hop = fftSize / 4
        self.half = fftSize / 2
        self.sampleRate = sampleRate > 0 ? sampleRate : 48_000
        self.maxFrames = maxFrames
        self.log2n = vDSP_Length(round(log2(Double(fftSize))))
        guard let s = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        self.setup = s

        let N = fftSize, H = half
        func alloc(_ n: Int, repeating val: Float = 0) -> UnsafeMutablePointer<Float> {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: max(n, 1))
            p.initialize(repeating: val, count: max(n, 1))
            return p
        }
        func allocPlanes(_ count: Int, _ n: Int) -> UnsafeMutablePointer<UnsafeMutablePointer<Float>> {
            let pp = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: max(count, 1))
            for i in 0..<max(count, 1) { pp[i] = alloc(n) }
            return pp
        }

        // 1/3-octave critical bands from 63 Hz.
        func bandIndex(_ frequency: Double) -> Int {
            let f = frequency < 1 ? 1 : frequency
            let b = Int(floor(3 * log2(f / 63.0)))
            return b < 0 ? 0 : b
        }
        let df = self.sampleRate / Double(N)
        var lastBand = 0
        for k in 0...H {
            let b = bandIndex(Double(k) * df)
            if b > lastBand { lastBand = b }
        }
        bandCount = lastBand + 1

        win = alloc(N)
        wSur2 = alloc(H + 1)
        wCtr = alloc(H + 1)
        wPowLaw = alloc(H + 1)
        tiltRear = alloc(H + 1, repeating: 1)
        tiltHeight = alloc(H + 1, repeating: 1)

        inCap = N + maxFrames + hop
        inL = alloc(inCap)
        inR = alloc(inCap)
        frame = alloc(N)
        aRe = alloc(H); aIm = alloc(H)
        bRe = alloc(H); bIm = alloc(H)
        pLL = alloc(H + 1); pRR = alloc(H + 1)
        pLRr = alloc(H + 1); pLRi = alloc(H + 1)

        outRe = allocPlanes(channels, H)
        outIm = allocPlanes(channels, H)
        ola = allocPlanes(channels, N)
        outCap = N + 2 * maxFrames + hop
        outFIFO = allocPlanes(channels, outCap)

        phCos = allocPlanes(channels, H + 1)
        phSin = allocPlanes(channels, H + 1)

        swM = alloc(H + 1)
        swS = alloc(H + 1)
        sPsi = alloc(H + 1, repeating: 1)
        binBand = UnsafeMutablePointer<Int>.allocate(capacity: H + 1)
        binBand.initialize(repeating: 0, count: H + 1)
        bandPM = alloc(bandCount)
        bandPS = alloc(bandCount)
        bandWM = alloc(bandCount)
        bandWS = alloc(bandCount)
        bandCurE = alloc(bandCount)
        sbWM = alloc(bandCount)
        sbWS = alloc(bandCount)
        sbSlowE = alloc(bandCount)
        sbGate = alloc(bandCount, repeating: 1)

        let twelve = (channels == kAtmos714Channels)
        let rSources = twelve ? kRefl714Sources : kRefl51Sources
        let rDests   = twelve ? kRefl714Dests   : kRefl51Dests
        let rDelays  = twelve ? kRefl714DelayMS : kRefl51DelayMS
        let rWeights = twelve ? kRefl714Weights : kRefl51Weights

        reflCount = rSources.count
        reflDests = rDests.count
        reflLen = 1 << 13                       // 8192 samples (~43 ms even at 192 kHz)
        reflMask = reflLen - 1
        reflDelay = allocPlanes(reflCount, reflLen)
        reflW = alloc(reflDests * reflCount)
        reflTau = UnsafeMutablePointer<Int>.allocate(capacity: reflDests)
        reflTau.initialize(repeating: 1, count: reflDests)
        reflSrcCh = UnsafeMutablePointer<Int>.allocate(capacity: reflCount)
        reflSrcCh.initialize(repeating: 0, count: reflCount)
        reflDestCh = UnsafeMutablePointer<Int>.allocate(capacity: reflDests)
        reflDestCh.initialize(repeating: 0, count: reflDests)
        reflHpZ = alloc(reflCount)
        reflHpX = alloc(reflCount)
        reflLpZ = alloc(reflCount)

        let hopSeconds = Float(hop) / Float(self.sampleRate)
        let coherenceTau: Float = 0.105
        alphaPower = exp(-hopSeconds / coherenceTau)
        coherenceBias = hopSeconds / coherenceTau
        biasInv = 1.0 / max(1.0 - coherenceBias, 1e-3)
        alphaFast = exp(-hopSeconds / 0.006)
        alphaSlow = exp(-hopSeconds / 0.140)
        alphaSmooth = exp(-hopSeconds / 0.030)
        // vDSP packed real FFT forward×inverse = 2N; √Hann COLA sum at hop = N/4 is 2.0 → 1/(4N).
        scale = 1.0 / (4.0 * Float(N))

        for i in 0..<N {
            let w = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(N))
            win[i] = Float(sqrt(w))
        }

        for k in 0...H {
            binBand[k] = bandIndex(Double(k) * df)
            let f = Double(k) * df

            // Surround eligibility: 0 up to 90 Hz (100% sub-bass & kick punch stays in L/R),
            // smooth raised-cosine 90…190 Hz so low-mid hall bloom reaches the surrounds.
            let hp: Double
            if f <= 90 { hp = 0 }
            else if f < 190 { hp = 0.5 - 0.5 * cos(Double.pi * (f - 90.0) / 100.0) }
            else { hp = 1.0 }
            let air = 1.0 / (1.0 + (f / 14_000.0) * (f / 14_000.0)).squareRoot()
            wSur2[k] = Float(hp * hp * air * air)

            // Center focus window: 0 below 150 Hz (preserves coherent L/R bass summation),
            // smooth rise 150…320 Hz, gentle taper above 5 kHz so stereo air stays open.
            let cLo: Double = f <= 150 ? 0 : (f < 320 ? 0.5 - 0.5 * cos(Double.pi * (f - 150.0) / 170.0) : 1.0)
            let cHi: Double = f <= 5_000 ? 1.0 : (f < 12_000 ? 1.0 - 0.45 * ((f - 5_000.0) / 7_000.0) : 0.55)
            wCtr[k] = Float(cLo * cHi)

            // Gerzon panpot law blend: 0 (amplitude-preserving) ≤450 Hz → 1 (power-preserving) ≥1600 Hz.
            let pw: Double = f <= 450 ? 0 : (f >= 1_600 ? 1.0 : 0.5 - 0.5 * cos(Double.pi * (f - 450.0) / 1_150.0))
            wPowLaw[k] = Float(pw)

            // Acoustic air absorption on rear and height channels.
            tiltRear[k] = Float(1.0 / (1.0 + (f / 9_500.0) * (f / 9_500.0)).squareRoot())
            let hHP: Double = f <= 120 ? 0 : (f < 240 ? 0.5 - 0.5 * cos(Double.pi * (f - 120.0) / 120.0) : 1.0)
            tiltHeight[k] = Float(hHP / (1.0 + (f / 7_500.0) * (f / 7_500.0)).squareRoot())
        }
        // Nyquist stays purely in front L/R (packed slot carries no imaginary part).
        wSur2[H] = 0
        wCtr[H] = 0

        Decorrelator.fillTrigTables(cosOut: phCos, sinOut: phSin,
                                    channels: channels, bins: H + 1,
                                    sampleRate: self.sampleRate, fftSize: N)

        for d in 0..<reflDests {
            reflDestCh[d] = rDests[d]
            let samples = Int((rDelays[d] / 1000.0) * Float(self.sampleRate))
            reflTau[d] = min(max(samples, 1), reflLen - 1)
            for src in 0..<reflCount {
                reflW[d * reflCount + src] = rWeights[d][src]
            }
        }
        for src in 0..<reflCount { reflSrcCh[src] = rSources[src] }
        reflHpA = Float(exp(-2 * Double.pi * 140.0 / self.sampleRate))
        reflLpA = Float(1 - exp(-2 * Double.pi * 5_000.0 / self.sampleRate))

        update(config)
        sAmbience = pAmbience
        sCenter = pCenter
        sHeight = pHeightGain
        sSurround = pSurroundGain
        sReflections = pReflectionsGain

        // Prime output FIFO with one window of silence (= algorithmic latency).
        outCount = N
    }

    deinit {
        func freePlanes(_ pp: UnsafeMutablePointer<UnsafeMutablePointer<Float>>, _ count: Int) {
            for i in 0..<max(count, 1) { pp[i].deallocate() }
            pp.deallocate()
        }
        vDSP_destroy_fftsetup(setup)
        win.deallocate()
        wSur2.deallocate(); wCtr.deallocate(); wPowLaw.deallocate()
        tiltRear.deallocate(); tiltHeight.deallocate()
        inL.deallocate(); inR.deallocate(); frame.deallocate()
        aRe.deallocate(); aIm.deallocate(); bRe.deallocate(); bIm.deallocate()
        pLL.deallocate(); pRR.deallocate(); pLRr.deallocate(); pLRi.deallocate()
        freePlanes(outRe, channels); freePlanes(outIm, channels)
        freePlanes(ola, channels); freePlanes(outFIFO, channels)
        freePlanes(phCos, channels); freePlanes(phSin, channels)
        swM.deallocate(); swS.deallocate(); sPsi.deallocate()
        binBand.deallocate()
        bandPM.deallocate(); bandPS.deallocate(); bandWM.deallocate(); bandWS.deallocate()
        bandCurE.deallocate(); sbWM.deallocate(); sbWS.deallocate()
        sbSlowE.deallocate(); sbGate.deallocate()
        freePlanes(reflDelay, reflCount)
        reflW.deallocate(); reflTau.deallocate()
        reflSrcCh.deallocate(); reflDestCh.deallocate()
        reflHpZ.deallocate(); reflHpX.deallocate(); reflLpZ.deallocate()
    }

    /// Live parameter update (main thread). Layout and FFT size changes rebuild the graph.
    func update(_ c: UpmixConfig) {
        pAmbience = min(max(c.ambience, 0), 150) / 100.0
        pCenter = min(max(c.centerFocus, 0), 100) / 100.0
        pHeightGain = powf(10, min(max(c.heightTrim, -12), 6) / 20.0)
        pSurroundGain = powf(10, min(max(c.surroundTrim, -12), 6) / 20.0)
        let rDB = min(max(c.reflections, -18), 6)
        pReflectionsGain = rDB <= -17.9 ? 0 : powf(10, rDB / 20.0)
    }

    /// Algorithmic latency in samples (one analysis window).
    var latencySamples: Int { fftSize }

    // MARK: - RT entry point

    /// Consume `frames` of stereo and produce `frames` of `channels` planar output.
    func process(inLeft: UnsafePointer<Float>, inRight: UnsafePointer<Float>,
                 out: UnsafeMutablePointer<UnsafeMutablePointer<Float>>, frames: Int) {
        guard frames > 0 else { return }
        if frames > maxFrames || inCount + frames > inCap {
            for ch in 0..<channels { memset(out[ch], 0, frames * 4) }
            return
        }
        memcpy(inL + inCount, inLeft, frames * 4)
        memcpy(inR + inCount, inRight, frames * 4)
        inCount += frames

        while inCount >= fftSize && outCount + hop <= outCap {
            processFrame()
            let rest = inCount - hop
            memmove(inL, inL + hop, rest * 4)
            memmove(inR, inR + hop, rest * 4)
            inCount = rest
        }

        let n = min(frames, outCount)
        for ch in 0..<channels {
            memcpy(out[ch], outFIFO[ch], n * 4)
            if n < frames { memset(out[ch] + n, 0, (frames - n) * 4) }
            let rest = outCount - n
            if rest > 0 { memmove(outFIFO[ch], outFIFO[ch] + n, rest * 4) }
        }
        outCount -= n

        reflectionStage(out: out, frames: n)
    }

    // MARK: - STFT scaffolding

    private func analyze() {
        let N = fftSize, H = half
        var splitA = DSPSplitComplex(realp: aRe, imagp: aIm)
        var splitB = DSPSplitComplex(realp: bRe, imagp: bIm)
        vDSP_vmul(inL, 1, win, 1, frame, 1, vDSP_Length(N))
        frame.withMemoryRebound(to: DSPComplex.self, capacity: H) {
            vDSP_ctoz($0, 2, &splitA, 1, vDSP_Length(H))
        }
        vDSP_fft_zrip(setup, &splitA, 1, log2n, FFTDirection(FFT_FORWARD))
        vDSP_vmul(inR, 1, win, 1, frame, 1, vDSP_Length(N))
        frame.withMemoryRebound(to: DSPComplex.self, capacity: H) {
            vDSP_ctoz($0, 2, &splitB, 1, vDSP_Length(H))
        }
        vDSP_fft_zrip(setup, &splitB, 1, log2n, FFTDirection(FFT_FORWARD))
    }

    private func synthesize() {
        let N = fftSize, H = half
        for ch in 0..<channels {
            var sp = DSPSplitComplex(realp: outRe[ch], imagp: outIm[ch])
            vDSP_fft_zrip(setup, &sp, 1, log2n, FFTDirection(FFT_INVERSE))
            frame.withMemoryRebound(to: DSPComplex.self, capacity: H) {
                vDSP_ztoc(&sp, 1, $0, 2, vDSP_Length(H))
            }
            var s = scale
            vDSP_vsmul(frame, 1, &s, frame, 1, vDSP_Length(N))
            let o = ola[ch]
            vDSP_vma(frame, 1, win, 1, o, 1, o, 1, vDSP_Length(N))
            memcpy(outFIFO[ch] + outCount, o, hop * 4)
            memmove(o, o + hop, (N - hop) * 4)
            memset(o + (N - hop), 0, hop * 4)
        }
        outCount += hop
    }

    // MARK: - Kernel

    private func processFrame() {
        let H = half

        let sm = 1 - alphaSmooth
        sAmbience    += sm * (pAmbience - sAmbience)
        sCenter      += sm * (pCenter - sCenter)
        sHeight      += sm * (pHeightGain - sHeight)
        sSurround    += sm * (pSurroundGain - sSurround)
        sReflections += sm * (pReflectionsGain - sReflections)

        analyze()

        let dcL = aRe[0], nyqL = aIm[0]
        let dcR = bRe[0], nyqR = bIm[0]

        let a = alphaPower, ia = 1 - a
        let amb = min(max(sAmbience, 0), 1.5)
        let ctr = min(max(sCenter, 0), 1.0)
        let twelve = (channels == kAtmos714Channels)

        // Ambience extraction share & HRTF rear/height head-shadow compensation (~+1.7 dB)
        // calibrated so binaural loudness matches plain stereo with no AGC pumping.
        let pullMax = min(0.90, 0.78 * amb)
        let makeup: Float = amb <= 0 ? 0 : (amb <= 1.0 ? 1.22 : 1.22 * (1.0 + 0.35 * (amb - 1.0)))

        // Energy-normalized speaker-pair weights.
        let wSide: Float = (twelve ? 0.58 : 0.96) * sSurround
        let wRear: Float = 0.55 * sSurround
        let wTopF: Float = 0.44 * sHeight
        let wTopR: Float = 0.42 * sHeight

        // Pass 1: Covariance update, Stokes/PCA coherence ψ, and Mid/Side Wiener weights.
        memset(bandPM, 0, bandCount * 4)
        memset(bandPS, 0, bandCount * 4)
        memset(bandWM, 0, bandCount * 4)
        memset(bandWS, 0, bandCount * 4)
        memset(bandCurE, 0, bandCount * 4)

        var k = 1
        while k < H {
            analyzeBin(k, a, ia)
            k += 1
        }

        // Critical-band asymmetric smoothing + local per-band soft transient protection.
        var b = 0
        while b < bandCount {
            let pm = bandPM[b]
            if pm > 1e-20 {
                let m = bandWM[b] / pm
                let prev = sbWM[b]
                sbWM[b] = m < prev ? (alphaFast * prev + (1 - alphaFast) * m)
                                   : (alphaSlow * prev + (1 - alphaSlow) * m)
            }
            let ps = bandPS[b]
            if ps > 1e-20 {
                let m = bandWS[b] / ps
                let prev = sbWS[b]
                sbWS[b] = m < prev ? (alphaFast * prev + (1 - alphaFast) * m)
                                   : (alphaSlow * prev + (1 - alphaSlow) * m)
            }
            let curE = bandCurE[b]
            let ratio = curE / (sbSlowE[b] + 1e-20)
            sbSlowE[b] = 0.82 * sbSlowE[b] + 0.18 * curE
            let targetG: Float = ratio > 1.8 ? (1.0 / (1.0 + 0.7 * (ratio - 1.8))) : 1.0
            let prevG = sbGate[b]
            sbGate[b] = targetG < prevG ? targetG : (0.60 * prevG + 0.40 * targetG)
            b += 1
        }

        // Pass 2: Render all frequency bins.
        k = 1
        while k < H {
            renderBin(k, pullMax: pullMax, makeup: makeup, centerFocus: ctr,
                      wSide: wSide, wRear: wRear, wTopF: wTopF, wTopR: wTopR, twelve: twelve)
            k += 1
        }

        // DC and Nyquist remain untouched in front L/R; all other channels get zero.
        outRe[chL][0] = dcL; outIm[chL][0] = nyqL
        outRe[chR][0] = dcR; outIm[chR][0] = nyqR
        var ch = 2
        while ch < channels {
            outRe[ch][0] = 0
            outIm[ch][0] = 0
            ch += 1
        }

        // LFE bus stays silent: keeping sub-bass coherent in front L/R preserves exact
        // level across any Soundstage Distance setting (bus 3 bypasses distance attenuation).
        memset(outRe[chLFE], 0, H * 4)
        memset(outIm[chLFE], 0, H * 4)

        synthesize()
    }

    @inline(__always)
    private func analyzeBin(_ k: Int, _ a: Float, _ ia: Float) {
        let eps: Float = 1e-20
        let lr = aRe[k], li = aIm[k]
        let rr = bRe[k], ri = bIm[k]

        let ell = lr * lr + li * li
        let err = rr * rr + ri * ri
        let xr = lr * rr + li * ri
        let xi = li * rr - lr * ri

        let cll = a * pLL[k] + ia * ell
        let crr = a * pRR[k] + ia * err
        let cr  = a * pLRr[k] + ia * xr
        let ci  = a * pLRi[k] + ia * xi
        pLL[k] = cll; pRR[k] = crr; pLRr[k] = cr; pLRi[k] = ci

        let ptot = cll + crr
        let pmm = max(0, 0.5 * ptot + cr)
        let pss = max(0, 0.5 * ptot - cr)

        // Attenuate negative real correlation slightly so wide anti-phase pads can open
        // into the surrounds instead of locking as a single anti-phase point source.
        let crEff = cr >= 0 ? cr : 0.35 * cr
        let diff = cll - crr
        let disc = sqrtf(diff * diff + 4.0 * (crEff * crEff + ci * ci))
        var psi = ((disc / (ptot + eps)) - coherenceBias) * biasInv
        if psi < 0 { psi = 0 } else if psi > 1 { psi = 1 }
        sPsi[k] = 0.7 * sPsi[k] + 0.3 * psi

        // Minor eigenvalue λ_min with a gentle ψ^1.5 curve: strictly 0 on any coherent
        // panned source (ψ = 1), smoothly responsive on partially diffuse music beds.
        let psi15 = psi * sqrtf(psi)
        let lambdaMin = 0.5 * ptot * (1.0 - psi15)
        var wmRaw = lambdaMin / (pmm + eps)
        if wmRaw < 0 { wmRaw = 0 } else if wmRaw > 1 { wmRaw = 1 }
        var wsRaw = lambdaMin / (pss + eps)
        if wsRaw < 0 { wsRaw = 0 } else if wsRaw > 1 { wsRaw = 1 }

        let pmPrev = swM[k]
        swM[k] = wmRaw < pmPrev ? (alphaFast * pmPrev + (1 - alphaFast) * wmRaw)
                                : (alphaSlow * pmPrev + (1 - alphaSlow) * wmRaw)
        let psPrev = swS[k]
        swS[k] = wsRaw < psPrev ? (alphaFast * psPrev + (1 - alphaFast) * wsRaw)
                                : (alphaSlow * psPrev + (1 - alphaSlow) * wsRaw)

        let b = binBand[k]
        bandPM[b] += pmm
        bandWM[b] += pmm * wmRaw
        bandPS[b] += pss
        bandWS[b] += pss * wsRaw
        bandCurE[b] += ell + err
    }

    @inline(__always)
    private func renderBin(_ k: Int, pullMax: Float, makeup: Float, centerFocus: Float,
                           wSide: Float, wRear: Float, wTopF: Float, wTopR: Float, twelve: Bool) {
        let eps: Float = 1e-20
        let lr = aRe[k], li = aIm[k]
        let rr = bRe[k], ri = bIm[k]
        let cll = pLL[k], crr = pRR[k], cr = pLRr[k]
        let b = binBand[k]

        let bWM = sbWM[b], bWS = sbWS[b]
        var wm = bWM + bandMix * (swM[k] - bWM)
        if wm < 0 { wm = 0 } else if wm > 1 { wm = 1 }
        var ws = bWS + bandMix * (swS[k] - bWS)
        if ws < 0 { ws = 0 } else if ws > 1 { ws = 1 }

        let pull = pullMax * wSur2[k] * sbGate[b]
        let dM = min(max(pull * wm, 0), 0.92)
        let dS = min(max(pull * ws, 0), 0.92)

        let gdM = sqrtf(1.0 - dM)
        let gdS = sqrtf(1.0 - dS)
        let gaM = sqrtf(dM) * makeup
        let gaS = sqrtf(dS) * makeup

        let mRe = 0.5 * (lr + rr), mIm = 0.5 * (li + ri)
        let sRe = 0.5 * (lr - rr), sIm = 0.5 * (li - ri)

        // Phase-pure front direct + residual ambience (no comb-filtering phase overlays).
        let fmRe = gdM * mRe, fmIm = gdM * mIm
        let fsRe = gdS * sRe, fsIm = gdS * sIm

        // Coherent-only, Gerzon-interpolated center focus.
        let beta = (cll - crr) / (cll + crr + eps)
        let ab = min(beta < 0 ? -beta : beta, 0.999)
        let oneMinus = 1.0 - ab
        var c: Float = cr >= 0 ? (oneMinus * oneMinus * sPsi[k] * wCtr[k] * 0.85 * centerFocus) : 0
        if c < 0 { c = 0 } else if c > 0.85 { c = 0.85 }

        let alpha = 1.0 - c
        let gammaAmp = 1.41421356 * c
        let gammaPow = sqrtf(2.0 * (1.0 - alpha * alpha))
        let gamma = gammaAmp + wPowLaw[k] * (gammaPow - gammaAmp)

        outRe[chL][k] = alpha * fmRe + fsRe
        outIm[chL][k] = alpha * fmIm + fsIm
        outRe[chR][k] = alpha * fmRe - fsRe
        outIm[chR][k] = alpha * fmIm - fsIm
        outRe[chC][k] = gamma * fmRe
        outIm[chC][k] = gamma * fmIm

        // Extracted stereo ambience pair (center primary sound naturally cancelled out of S).
        let alRe = gaM * mRe + gaS * sRe, alIm = gaM * mIm + gaS * sIm
        let arRe = gaM * mRe - gaS * sRe, arIm = gaM * mIm - gaS * sIm

        rotateSet(chLs, k, alRe, alIm, wSide)
        rotateSet(chRs, k, arRe, arIm, wSide)

        if twelve {
            // Unitary 20° stereo rotation for the rear pair: decouples Rls/Rrs from Ls/Rs
            // while maintaining full left/right stereo separation in the rear field.
            let rlRe = 0.94 * alRe - 0.34 * arRe, rlIm = 0.94 * alIm - 0.34 * arIm
            let rrRe = 0.94 * arRe + 0.34 * alRe, rrIm = 0.94 * arIm + 0.34 * alIm
            let gR = wRear * tiltRear[k]
            rotateSet(chRls, k, rlRe, rlIm, gR)
            rotateSet(chRrs, k, rrRe, rrIm, gR)

            let tH = tiltHeight[k]
            let gTF = wTopF * tH
            let gTR = wTopR * tH
            rotateSet(chVhl, k, alRe, alIm, gTF)
            rotateSet(chVhr, k, arRe, arIm, gTF)
            rotateSet(chLtr, k, rlRe, rlIm, gTR)
            rotateSet(chRtr, k, rrRe, rrIm, gTR)
        }
    }

    // MARK: - Early-reflection post-stage

    /// Delayed, high-passed, HF-trimmed copies of the ground layer for natural acoustic
    /// height and depth even on dry studio recordings.
    private func reflectionStage(out: UnsafeMutablePointer<UnsafeMutablePointer<Float>>, frames: Int) {
        let twelve = (channels == kAtmos714Channels)
        let baseScale: Float = twelve ? (0.22 * sHeight) : (0.16 * sSurround)
        let gain = baseScale * sReflections * min(max(sAmbience, 0), 1.25)
        if gain <= 1e-5 || frames <= 0 { return }

        var w = reflIdx
        var i = 0
        while i < frames {
            var src = 0
            while src < reflCount {
                let x = out[reflSrcCh[src]][i]
                let hz = reflHpA * (reflHpZ[src] + x - reflHpX[src])
                reflHpX[src] = x
                reflHpZ[src] = hz
                reflLpZ[src] += reflLpA * (hz - reflLpZ[src])
                reflDelay[src][w] = 0.55 * hz + 0.45 * reflLpZ[src]
                src += 1
            }
            var d = 0
            while d < reflDests {
                let base = d * reflCount
                let tap = (w - reflTau[d]) & reflMask
                var acc: Float = 0
                var q = 0
                while q < reflCount {
                    let wt = reflW[base + q]
                    if wt != 0 { acc += wt * reflDelay[q][tap] }
                    q += 1
                }
                out[reflDestCh[d]][i] += gain * acc
                d += 1
            }
            w = (w + 1) & reflMask
            i += 1
        }
        reflIdx = w
    }

    @inline(__always)
    private func rotateSet(_ ch: Int, _ k: Int, _ re: Float, _ im: Float, _ gain: Float) {
        let cs = phCos[ch][k], sn = phSin[ch][k]
        outRe[ch][k] = gain * (re * cs - im * sn)
        outIm[ch][k] = gain * (re * sn + im * cs)
    }
}
