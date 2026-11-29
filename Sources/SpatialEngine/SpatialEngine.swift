// SpatialEngine — public API. Drives the proven capture → AUSpatialMixer →
// output graph; consumed by both the AtmosDaemon CLI and the SwiftUI app.
//
// Threading: all SpatialEngine methods are intended to be called from the main
// thread (UI / CLI loop). The real-time HAL threads touch only the internal Ctx.

import CoreAudio
import AudioToolbox
import Darwin
import Dispatch

// MARK: - Public config types

public enum OutputType: UInt32, CaseIterable, Codable, Sendable, Identifiable {
    case headphones = 1, builtInSpeakers = 2, externalSpeakers = 3
    public var id: UInt32 { rawValue }
    public var label: String {
        switch self {
        case .headphones: return "Headphones"
        case .builtInSpeakers: return "Built-in Speakers"
        case .externalSpeakers: return "External Speakers"
        }
    }
    /// Compact form for the menu-bar panel's segmented control, where the full
    /// labels overflow the fixed 332pt width and clip past the popover edges.
    public var shortLabel: String {
        switch self {
        case .headphones: return "Headphones"
        case .builtInSpeakers: return "Built-in"
        case .externalSpeakers: return "External"
        }
    }
}

public enum HRTFMode: UInt32, CaseIterable, Codable, Sendable, Identifiable {
    case off = 0, on = 1, auto = 2
    public var id: UInt32 { rawValue }
    public var label: String {
        switch self { case .off: return "Off"; case .on: return "On"; case .auto: return "Auto" }
    }
}

public enum SpatAlgorithm: UInt32, CaseIterable, Codable, Sendable, Identifiable {
    case hrtf = 2, hrtfHQ = 6, useOutputType = 7
    public var id: UInt32 { rawValue }
    public var label: String {
        switch self { case .hrtf: return "HRTF"; case .hrtfHQ: return "HRTF HQ"; case .useOutputType: return "Use Output Type" }
    }
}

public enum AttenuationCurve: UInt32, CaseIterable, Codable, Sendable, Identifiable {
    case power = 0, exponential = 1, inverse = 2, linear = 3
    public var id: UInt32 { rawValue }
    public var label: String {
        switch self {
        case .power: return "Power"; case .exponential: return "Exponential"
        case .inverse: return "Inverse"; case .linear: return "Linear"
        }
    }
}

public enum ReverbRoomType: UInt32, CaseIterable, Codable, Sendable, Identifiable {
    // rawValue maps directly to kReverbRoomType_SmallRoom / MediumRoom / LargeRoom.
    case small = 0, medium = 1, large = 2
    public var id: UInt32 { rawValue }
    public var label: String {
        switch self { case .small: return "Small"; case .medium: return "Medium"; case .large: return "Large" }
    }
}

public enum SourceRenderMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case dualPointStereo, ambienceBedStereo, pointSourceMono, surround714, surroundBed714
    /// STFT upmix of a STEREO capture onto 6 / 12 virtual speakers (P4).
    case upmix51, upmix714
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .dualPointStereo:   return "Stereo Points"
        case .ambienceBedStereo: return "Stereo Bed"
        case .pointSourceMono:   return "Mono Point"
        case .surround714:       return "Surround 7.1.4"
        case .surroundBed714:    return "Surround Bed 7.1.4"
        case .upmix51:           return "Upmix 5.1"
        case .upmix714:          return "Upmix 7.1.4"
        }
    }
    /// True for the two synthesized-surround modes (stereo in, N virtual speakers out).
    public var isUpmix: Bool { self == .upmix51 || self == .upmix714 }
    /// Virtual speaker count = mixer input bus count for the upmix modes.
    public var upmixChannels: Int { self == .upmix714 ? kAtmos714Channels : 6 }
    /// The user-facing modes: the upmix ones are driven by the Upmix switch, not the picker.
    public static var selectable: [SourceRenderMode] { allCases.filter { !$0.isUpmix } }
    var isBed: Bool { self == .ambienceBedStereo || self == .surroundBed714 }
    var isSurroundBed: Bool { self == .surroundBed714 }
    var isSurround: Bool { self == .surround714 }        // 12 mono buses (11 point + LFE bypass)
    var isDualPoint: Bool { self == .dualPointStereo }
    /// Ring / capture channel count required for this mode.
    var captureChannels: Int { (self == .surround714 || self == .surroundBed714) ? kAtmos714Channels : 2 }
    var inputBusCount: UInt32 {
        switch self {
        case .dualPointStereo: return 2
        case .surround714:     return UInt32(kAtmos714Channels)
        case .upmix51:         return 6
        case .upmix714:        return UInt32(kAtmos714Channels)
        default:               return 1
        }
    }
    var channelsPerBus: UInt32 {
        switch self {
        case .ambienceBedStereo: return 2
        case .surroundBed714:    return UInt32(kAtmos714Channels)
        default:                 return 1                // dualPoint, mono point, surround714 (per-bus mono)
        }
    }
}

/// How `SpatialConfig.algorithm` is chosen.
public enum AlgorithmMode: String, CaseIterable, Codable, Sendable, Identifiable {
    /// Pick per output device: AirPods → Use Output Type (so Apple's own personalized
    /// spatial path engages), everything else → HRTF HQ. The resolved value is written
    /// into `algorithm` by the controller at start / device change.
    case automaticByDevice
    /// Use whatever `algorithm` holds, verbatim.
    case fixed
    public var id: String { rawValue }
}

public struct SpatialConfig: Sendable, Equatable {
    /// 10-band EQ before spatialization: AUNBandEQ on stereo capture (including upmix),
    /// or an independent software EQ on each channel of a 7.1.4 capture. Live-update only.
    public var eq: EQConfig = EQConfig()
    /// STFT 2→N upmix, between the EQ and the spatial mixer (see STFTUpmixer).
    public var upmix: UpmixConfig = UpmixConfig()
    public var spatialize: Bool = true                 // false = direct passthrough (debug)
    public var sourceMode: SourceRenderMode = .dualPointStereo
    public var outputType: OutputType = .headphones
    public var hrtfMode: HRTFMode = .auto
    public var algorithm: SpatAlgorithm = .hrtfHQ
    /// Default: resolve `algorithm` from the output device (§5.6).
    public var algorithmMode: AlgorithmMode = .automaticByDevice
    public var headTracking: Bool = true
    public var azimuth: Float = 0      // ±180°
    public var elevation: Float = 0    // ±90°
    public var distance: Float = 1.20  // metres
    public var gain: Float = 4         // dB
    public var stereoWidth: Float = 35 // ± spread (°) of the two dualPoint virtual speakers
    // Distance rendering (r2): a small, deliberate amount of distance loudness.
    public var interauralDelay: Bool = true
    public var distanceAttenuation: Bool = true
    public var attenuationCurve: AttenuationCurve = .inverse
    public var distanceRef: Float = 1.0
    public var distanceMax: Float = 6.0
    public var distanceMaxAtten: Float = 30.0   // dB, only when distanceAttenuation is on
    // Internal reverb (r1): only audible under HRTF/HRTF-HQ; inert under Use Output Type.
    public var reverbEnabled: Bool = true
    public var reverbRoomType: ReverbRoomType = .small
    public var reverbBlend: Float = 1           // percent 0…100 (per input bus)
    public var globalReverbGain: Float = -3     // dB
    public init() {}
}

public struct AudioOutputDevice: Identifiable, Sendable, Hashable {
    public let id: AudioDeviceID
    public let name: String
    public let isAirPods: Bool
}

public struct EngineState: Sendable, Equatable {
    public var running = false
    public var outputDeviceName = ""
    public var personalizedHRTFEngaged = false   // property 3116
    public var peakL: Float = 0                   // final stereo output linear peak; may exceed 1
    public var peakR: Float = 0
    /// Per-speaker feed peaks since last poll: post-EQ, scaled by Soundstage Gain, before
    /// spatial rendering. 6/12 entries for upmix, 12 for surround capture, otherwise empty.
    public var peaks: [Float] = []
    public var ringFill: UInt64 = 0
    public var totalCaptured: UInt64 = 0          // rising ⇒ audio is flowing in
    public var totalPlayed: UInt64 = 0
    public init() {}
}

public enum SpatialEngineError: Error, CustomStringConvertible {
    case atmosDeviceNotFound, noOutputDevice, setupFailed(String)
    public var description: String {
        switch self {
        case .atmosDeviceNotFound: return "surround loopback device not found (install the HAL driver with ./install.sh --with-driver, or install BlackHole 16ch)"
        case .noOutputDevice: return "no real output device available"
        case .setupFailed(let s): return "audio setup failed: \(s)"
        }
    }
}

// MARK: - Engine

public final class SpatialEngine: @unchecked Sendable {
    public private(set) var isRunning = false
    public var config = SpatialConfig()
    /// Optional setup logger (verbose property-set trace). nil = silent.
    public var logger: ((String) -> Void)? = nil
    /// Fired on the main queue after a capture-device nominal-sample-rate change is
    /// handled. The Bool is the rebuild outcome: `true` = the graph is running again at
    /// the new rate; `false` = the rebuild failed (after one retry) and the engine is now
    /// stopped, so the owner MUST tear down (in processTap mode the muting tap otherwise
    /// keeps silencing all system audio). The rebuild itself runs internally first.
    public var onFormatChange: ((Bool) -> Void)? = nil

    private var ctx: Ctx?
    private var equalizer: EqualizerUnit?
    private var surroundEqualizer: SurroundEqualizer?
    private var upmixer: STFTUpmixer?
    private var activeSampleRate: Double = 48_000         // capture input rate of the running graph
    private var activeOutputSampleRate: Double = 48_000   // playback sink nominal rate of the running graph
    private var outputDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var startedCaptureID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)  // capture device resolved at start()
    private var rateListeners: [(device: AudioDeviceID, block: AudioObjectPropertyListenerBlock)] = []
    private var cachedOutputName = ""        // device name only changes on start / sink-swap
    private var pollTick = 0                  // downsample the 3116 HAL read
    private var formatChangeGeneration: UInt64 = 0   // coalesces bursts of rate-change callbacks
    private var cached3116 = false

    public init() {}

    // MARK: Device discovery

    /// True when the atmos-control virtual HAL device is present.
    public func atmosControlPresent() -> Bool { findAtmosControlDevice() != nil }

    /// True when BlackHole 16ch is present (SIP-friendly alternative, Issue #1 §4).
    public func blackHolePresent() -> Bool { findBlackHole16chDevice() != nil }

    /// True when any virtual-device loopback is present (bundled driver or BlackHole).
    public func loopbackPresent() -> Bool { atmosControlPresent() || blackHolePresent() }

    /// Channel count reported by the atmos-control loopback (0 = not installed). The 12-channel
    /// surround driver reports 12; the legacy stereo driver reports 2. Lets the UI offer (or
    /// disable) the Surround 7.1.4 capture option honestly.
    public func atmosControlChannelCount() -> Int {
        guard let atmos = findAtmosControlDevice() else { return 0 }
        return max(deviceChannelCount(atmos, scope: kAudioObjectPropertyScopeOutput),
                   deviceChannelCount(atmos, scope: kAudioObjectPropertyScopeInput))
    }

    /// Channel width of the active surround capture device (0 = none installed).
    /// BlackHole 16ch reports 16; the engine consumes the first 12 (13–16 reserved).
    public func surroundCaptureChannels() -> Int { surroundCaptureChannelCount() }

    /// Name of the active surround capture device ("—" when none). Shown in the UI
    /// so it is honest about whether atmos-control or BlackHole backs Surround 7.1.4.
    public func surroundCaptureName() -> String { surroundCaptureDeviceName() }

    /// True when the installed loopback exposes the full 7.1.4 (≥12) channel surface,
    /// via the bundled driver OR BlackHole 16ch.
    public func surroundDriverInstalled() -> Bool { surroundCaptureChannelCount() >= kAtmos714Channels }

    /// Output-capable devices, excluding the virtual loopbacks themselves
    /// (bundled driver + BlackHole — selecting one as the sink would black-hole audio).
    public func outputDevices() -> [AudioOutputDevice] {
        var out: [AudioOutputDevice] = []
        for id in allDeviceIDs() where !isVirtualLoopbackDevice(id) && deviceHasChannels(id, scope: kAudioObjectPropertyScopeOutput) {
            let name = deviceName(id)
            out.append(AudioOutputDevice(id: id, name: name, isAirPods: name.localizedCaseInsensitiveContains("airpods")))
        }
        return out
    }

    // MARK: Default-output routing (no entitlement)

    public static func currentDefaultOutput() -> (id: AudioDeviceID, name: String) {
        let id = defaultOutputDeviceID()
        return (id, deviceName(id))
    }

    @discardableResult
    public static func setDefaultOutput(_ id: AudioDeviceID, includeSystem: Bool = true) -> Bool {
        let a = setDefaultOutputDeviceID(id, system: false)
        let b = includeSystem ? setDefaultOutputDeviceID(id, system: true) : noErr
        return a == noErr && b == noErr
    }

    public static func atmosControlDeviceID() -> AudioDeviceID? { findAtmosControlDevice() }

    /// Active surround (7.1.4) capture device: bundled driver preferred, else BlackHole 16ch.
    public static func surroundCaptureDeviceID() -> AudioDeviceID? { findSurroundCaptureDevice() }

    /// True when `id` is a virtual loopback (bundled driver or BlackHole) — never a sink.
    public static func isLoopbackDevice(_ id: AudioDeviceID) -> Bool { isVirtualLoopbackDevice(id) }

    /// Stable identifier for a device, for persistence: AudioDeviceIDs are reassigned on
    /// every boot, UIDs are not.
    public static func uid(of device: AudioDeviceID) -> String { deviceUID(device) }

    /// True for HDMI / DisplayPort sinks (AV receivers, TVs) — see DeviceProfile.suggested.
    public static func isDisplayTransport(_ device: AudioDeviceID) -> Bool { deviceIsDisplayTransport(device) }

    /// Resolve a persisted UID back to a live device (nil if it isn't connected).
    public static func device(withUID uid: String) -> AudioDeviceID? {
        guard !uid.isEmpty else { return nil }
        return allDeviceIDs().first { deviceUID($0) == uid }
    }

    /// True when at least one HAL client process other than our own is actively running
    /// audio output IO (`kAudioProcessPropertyIsRunningOutput`).
    public static func anyOtherProcessRunningOutput() -> Bool {
        anyOtherProcessRunningAudioOutput()
    }

    // MARK: Lifecycle

    /// Build + start the graph. `outputDeviceID` is the real sink (nil = current default).
    /// `captureDeviceID` overrides the capture source (nil = the surround loopback —
    /// bundled driver preferred, else BlackHole 16ch);
    /// the process-tap path passes a tap aggregate here to keep AirPods the default.
    public func start(outputDeviceID requested: AudioDeviceID? = nil, captureDeviceID: AudioDeviceID? = nil) throws {
        guard !isRunning else { return }
        seLog = logger

        let captureID: AudioDeviceID
        if let c = captureDeviceID, c != AudioDeviceID(kAudioObjectUnknown) {
            captureID = c
        } else {
            guard let loopID = findSurroundCaptureDevice() else { throw SpatialEngineError.atmosDeviceNotFound }
            captureID = loopID
        }
        startedCaptureID = captureID   // remember so reconfigure()'s rebuild keeps the same capture source
        let outID = try resolveOutput(requested: requested, captureID: captureID)
        outputDeviceID = outID
        cachedOutputName = deviceName(outID)
        pollTick = 0; cached3116 = false

        // Surround modes capture 12ch from the 7.1.4 loopback; all other modes stereo.
        // BlackHole 16ch reports 16ch native: the ring stays 12ch and planes 13–16
        // are rendered but ignored (Issue #1 §4).
        let captureChannels = config.spatialize ? config.sourceMode.captureChannels : 2
        let deviceNativeChannels = max(deviceChannelCount(captureID, scope: kAudioObjectPropertyScopeInput),
                                       deviceChannelCount(captureID, scope: kAudioObjectPropertyScopeOutput),
                                       captureChannels)
        let ctx = Ctx(channels: captureChannels)
        self.ctx = ctx
        let ctxPtr = UnsafeMutableRawPointer(Unmanaged.passUnretained(ctx).toOpaque())

        // --- Capture unit (loopback / tap aggregate → ring) ---
        guard let captureUnit = makeHALOutputUnit() else {
            teardown(); throw SpatialEngineError.setupFailed("capture unit")
        }
        ctx.captureUnit = captureUnit
        setEnableIO(captureUnit, enable: 0, scope: kAudioUnitScope_Output, element: 0, label: "capture")
        setEnableIO(captureUnit, enable: 1, scope: kAudioUnitScope_Input, element: 1, label: "capture")
        setCurrentDevice(captureUnit, deviceID: captureID, label: "capture")

        // Read the hardware input stream's actual sample rate (Apple TN2091). On an aggregate
        // or asymmetric device whose output stream runs at 44.1 kHz while its input stream
        // (e.g. process tap) runs at 48 kHz, kAudioDevicePropertyNominalSampleRate reports
        // 44.1 kHz — setting Output/1 to 44.1 kHz against a 48 kHz Input/1 makes AUHAL
        // attempt an unsupported input-bus SRC and fail every AudioUnitRender call.
        var hwInFmt = AudioStreamBasicDescription()
        var hwInSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let unitInputRate: Double? = (
            AudioUnitGetProperty(captureUnit, kAudioUnitProperty_StreamFormat,
                                 kAudioUnitScope_Input, 1, &hwInFmt, &hwInSize) == noErr
            && hwInFmt.mSampleRate > 0
        ) ? hwInFmt.mSampleRate : nil

        guard let captureRate = unitInputRate
            ?? deviceInputStreamSampleRate(captureID)
            ?? deviceNominalSampleRate(captureID) else {
            teardown(); throw SpatialEngineError.setupFailed("capture nominal sample rate unreadable")
        }
        activeSampleRate = captureRate
        activeOutputSampleRate = deviceNominalSampleRate(outID) ?? 48_000
        let isLoopbackCapture = isVirtualLoopbackDevice(captureID)
        selog("Capture device : [\(captureID)] \(deviceName(captureID)) @ \(Int(captureRate)) Hz")
        selog("Playback device: [\(outID)] \(deviceName(outID)) @ \(Int(activeOutputSampleRate)) Hz")

        // Prefer the engine width (12ch for surround, 2ch for stereo): the HAL converts.
        // If the device rejects it (fixed-width loopback), fall back to native width and
        // truncate in the RT callback (first N planes = canonical mapping).
        var ablChannels = captureChannels
        var capFmt = captureChannels == 2 ? stereoFloat32Format(sampleRate: captureRate)
                                          : makeFloatASBD(channels: UInt32(captureChannels), sampleRate: captureRate)
        if !setStreamFormat(captureUnit, fmt: &capFmt, scope: kAudioUnitScope_Output, element: 1, label: "capture") {
            selog("  WARN capture \(captureChannels)ch rejected by \(deviceName(captureID)) — trying native \(deviceNativeChannels)ch")
            var nativeFmt = makeFloatASBD(channels: UInt32(deviceNativeChannels), sampleRate: captureRate)
            guard setStreamFormat(captureUnit, fmt: &nativeFmt, scope: kAudioUnitScope_Output, element: 1, label: "capture(native)") else {
                teardown(); throw SpatialEngineError.setupFailed("capture stream format")
            }
            ablChannels = deviceNativeChannels
        }
        // Raise MaximumFramesPerSlice from the 1156 AU default before Initialize so large
        // Bluetooth / aggregate slices (e.g. 2048–4096 frames) are never dropped.
        var desiredCapMax = max(UInt32(4096), deviceBufferFrameSize(captureID) * 2)
        AudioUnitSetProperty(captureUnit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                             &desiredCapMax, UInt32(MemoryLayout<UInt32>.size))
        var maxFrames: UInt32 = desiredCapMax; var mfSize = UInt32(MemoryLayout<UInt32>.size)
        AudioUnitGetProperty(captureUnit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, &mfSize)
        maxFrames = max(maxFrames, desiredCapMax)
        ctx.captureABL = makeCaptureABL(maxFrames: maxFrames, channels: ablChannels)
        ctx.captureDeviceChannels = ablChannels
        ctx.captureBufSize = maxFrames
        var inputCB = AURenderCallbackStruct(inputProc: captureInputCallback, inputProcRefCon: ctxPtr)
        check(AudioUnitSetProperty(captureUnit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                   &inputCB, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "capture SetInputCallback")
        guard check(AudioUnitInitialize(captureUnit), "capture AudioUnitInitialize") else {
            teardown(); throw SpatialEngineError.setupFailed("capture init")
        }

        // --- Playback unit (ring/mixer → real output) ---
        guard let playbackUnit = makeHALOutputUnit() else { teardown(); throw SpatialEngineError.setupFailed("playback unit") }
        ctx.playbackUnit = playbackUnit
        setEnableIO(playbackUnit, enable: 1, scope: kAudioUnitScope_Output, element: 0, label: "playback")
        setEnableIO(playbackUnit, enable: 0, scope: kAudioUnitScope_Input, element: 1, label: "playback")
        setCurrentDevice(playbackUnit, deviceID: outID, label: "playback")
        // Spatialize: mixer output is 48 kHz. Passthrough: the ring holds capture-rate
        // frames, so the playback input runs at captureRate and the AUHAL output-side
        // converter resamples to the sink.
        var playFmt = stereoFloat32Format(sampleRate: config.spatialize ? 48_000 : captureRate)
        guard setStreamFormat(playbackUnit, fmt: &playFmt, scope: kAudioUnitScope_Input, element: 0, label: "playback") else {
            teardown(); throw SpatialEngineError.setupFailed("playback stream format")
        }
        var desiredPlayMax = max(UInt32(4096), deviceBufferFrameSize(outID) * 2)
        AudioUnitSetProperty(playbackUnit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                             &desiredPlayMax, UInt32(MemoryLayout<UInt32>.size))
        var playMax: UInt32 = desiredPlayMax; var pmSize = UInt32(MemoryLayout<UInt32>.size)
        AudioUnitGetProperty(playbackUnit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &playMax, &pmSize)
        playMax = max(playMax, desiredPlayMax)
        // One render budget shared by the EQ and the spatial mixer: whatever the biggest
        // slice either of them can be asked for is.
        let renderMax = max(playMax, ctx.captureBufSize, 4096)

        // --- Equalizer ---
        // Stereo paths (including STFT upmix) use Apple's AUNBandEQ. A 7.1.4 capture has
        // twelve mono speaker feeds, so use the allocation-free software bank there.
        if captureChannels == 2 {
            if let eq = EqualizerUnit(ctxPtr: ctxPtr, sampleRate: captureRate, maxFrames: renderMax) {
                eq.apply(config.eq, sampleRate: captureRate)
                equalizer = eq
                ctx.eqABL = makeShellABL(buffers: 2)
                ctx.eqUnit = eq.unit        // publish LAST: the RT path keys off this
                selog("  OK  stereo equalizer ready (10 bands, preamp \(config.eq.effectivePreamp(sampleRate: captureRate)) dB, enabled=\(config.eq.enabled))")
            } else {
                selog("  WARN stereo equalizer unavailable — continuing without EQ")
            }
        } else if captureChannels == kAtmos714Channels {
            if let eq = SurroundEqualizer(channels: captureChannels, sampleRate: captureRate,
                                          maxFrames: Int(renderMax), config: config.eq) {
                surroundEqualizer = eq
                ctx.surroundEQPtr = UnsafeMutableRawPointer(Unmanaged.passUnretained(eq).toOpaque())
                selog("  OK  7.1.4 software equalizer ready (10 bands/channel, enabled=\(config.eq.enabled))")
            } else {
                selog("  WARN 7.1.4 equalizer unavailable — continuing without EQ")
            }
        }

        // --- Spatial mixer ---
        if config.spatialize {
            let mode = config.sourceMode
            let spatialMax = renderMax
            ctx.spatialBed = (mode == .ambienceBedStereo)
            ctx.spatialDualPoint = mode.isDualPoint
            ctx.spatialSurround = mode.isSurround
            ctx.spatialSurroundBed = mode.isSurroundBed
            ctx.spatialUpmix = mode.isUpmix
            var renderFlags: UInt32 = 0
            if config.interauralDelay { renderFlags |= kRenderFlagInterAuralDelay }
            if config.distanceAttenuation { renderFlags |= kRenderFlagDistanceAtten }
            let dp = DistanceParams(referenceDistance: config.distanceRef,
                                    maxDistance: config.distanceMax,
                                    maxAttenuation: config.distanceMaxAtten)
            guard let mixer = makeSpatialMixer(
                ctxPtr: ctxPtr, maxFrames: spatialMax, mode: mode,
                algo: config.algorithm.rawValue, algoName: config.algorithm.label,
                outputType: config.outputType.rawValue, outputTypeName: config.outputType.label,
                hrtfMode: config.hrtfMode.rawValue, hrtfModeName: config.hrtfMode.label,
                headTrack: config.headTracking ? 1 : 0,
                inputSampleRate: captureRate, renderFlags: renderFlags, distanceParams: dp,
                attenCurve: config.attenuationCurve.rawValue,
                reverbEnabled: reverbActive, reverbRoomType: config.reverbRoomType.rawValue) else {
                teardown(); throw SpatialEngineError.setupFailed("spatial mixer")
            }
            let dmL = UnsafeMutablePointer<Float>.allocate(capacity: Int(spatialMax))
            let dmR = UnsafeMutablePointer<Float>.allocate(capacity: Int(spatialMax))
            dmL.initialize(repeating: 0, count: Int(spatialMax))
            dmR.initialize(repeating: 0, count: Int(spatialMax))
            ctx.dmL = dmL; ctx.dmR = dmR
            // Staging planes: one per mixer bus (upmix) or per capture channel (surround),
            // filled once per render cycle and then handed to each bus in turn.
            let stagePlanes = mode.isUpmix ? mode.upmixChannels
                            : ((mode.isSurround || mode.isSurroundBed) ? captureChannels : 0)
            if stagePlanes > 0 {
                let stage = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: stagePlanes)
                var c = 0
                while c < stagePlanes {
                    let p = UnsafeMutablePointer<Float>.allocate(capacity: Int(spatialMax))
                    p.initialize(repeating: 0, count: Int(spatialMax))
                    stage[c] = p
                    c += 1
                }
                ctx.stage = stage
                ctx.stageChannels = stagePlanes
                ctx.meterChannelCount = stagePlanes
            }

            // --- STFT upmixer (stereo in → 6/12 virtual speakers) ---
            if mode.isUpmix {
                let effectiveN = config.upmix.effectiveFFTSize(sampleRate: captureRate)
                guard let up = STFTUpmixer(channels: mode.upmixChannels, fftSize: effectiveN,
                                           sampleRate: captureRate, maxFrames: Int(spatialMax),
                                           config: config.upmix) else {
                    teardown(); throw SpatialEngineError.setupFailed("STFT upmixer")
                }
                upmixer = up
                ctx.upmixPtr = UnsafeMutableRawPointer(Unmanaged.passUnretained(up).toOpaque())
                selog("  OK  upmixer ready (\(mode.upmixChannels)ch, N=\(effectiveN), "
                      + "latency \(Int(config.upmix.latencyMS(sampleRate: captureRate).rounded())) ms)")
            }
            ctx.spatialMaxFrames = spatialMax
            ctx.spatialMixer = mixer
            applySourceParams(mixer: mixer)
            applyReverbParams(mixer: mixer)
            ctx.spatialize = true   // publish last
        }

        var renderCB = AURenderCallbackStruct(inputProc: playbackRenderCallback, inputProcRefCon: ctxPtr)
        check(AudioUnitSetProperty(playbackUnit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                   &renderCB, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "playback SetRenderCallback")
        guard check(AudioUnitInitialize(playbackUnit), "playback AudioUnitInitialize") else {
            teardown(); throw SpatialEngineError.setupFailed("playback init")
        }

        // Prime the ring with a ~32 ms jitter cushion before the RT threads start so
        // Bluetooth head-tracking / IMU packet bursts never starve the reader.
        let bufFrames = max(deviceBufferFrameSize(outID), 256)
        let targetFill = max(UInt64(3 * bufFrames), 1536)
        ctx.ring.targetFill = targetFill
        ctx.ring.maxFill    = max(UInt64(8 * bufFrames), 4096)
        ctx.ring.prefill(frames: targetFill)
        let defOut = defaultOutputDeviceID()
        let separateClockSink = !isLoopbackCapture && defOut != AudioDeviceID(kAudioObjectUnknown) && outID != defOut
        if isLoopbackCapture || separateClockSink {
            // Virtual-driver host clock vs sink clock (loopback) or explicit non-default
            // sink vs default-output tap clock: hold fill gently around targetFill.
            // When outID IS the default output in tap mode (e.g. AirPods), both sides run
            // on the same hardware clock, so sample-drop drift nudging stays OFF.
            ctx.ring.driftLow  = targetFill / 2
            ctx.ring.driftHigh = targetFill + (targetFill / 2)
            ctx.ring.driftEnabled = true
        }

        guard check(AudioOutputUnitStart(captureUnit), "captureUnit Start"),
              check(AudioOutputUnitStart(playbackUnit), "playbackUnit Start") else {
            teardown(); throw SpatialEngineError.setupFailed("unit start")
        }
        installSampleRateListener(captureID)
        // The sink renegotiates independently of the capture aggregate (AirPods dropping to
        // 24 kHz for the mic is the common case); watch both or a one-sided change strands
        // the playback unit at a rate the device no longer runs at.
        if outID != captureID { installSampleRateListener(outID) }
        isRunning = true
    }

    public func stop() {
        guard isRunning else { return }
        teardown()
        isRunning = false
    }

    private func resolveOutput(requested: AudioDeviceID?, captureID: AudioDeviceID) throws -> AudioDeviceID {
        if let r = requested, !isVirtualLoopbackDevice(r), r != captureID,
           deviceHasChannels(r, scope: kAudioObjectPropertyScopeOutput) { return r }
        let def = defaultOutputDeviceID()
        if def != AudioDeviceID(kAudioObjectUnknown), !isVirtualLoopbackDevice(def), def != captureID,
           deviceHasChannels(def, scope: kAudioObjectPropertyScopeOutput) { return def }
        if let first = outputDevices().first { return first.id }
        throw SpatialEngineError.noOutputDevice
    }

    private func teardown() {
        removeSampleRateListener()
        guard let ctx else {
            equalizer?.dispose(); equalizer = nil
            surroundEqualizer = nil
            upmixer = nil
            return
        }
        if let c = ctx.captureUnit { AudioOutputUnitStop(c) }
        if let p = ctx.playbackUnit { AudioOutputUnitStop(p) }
        // Unpublish the EQ before disposing it: the RT path reads ctx.eqUnit.
        ctx.eqUnit = nil
        equalizer?.dispose()
        equalizer = nil
        ctx.upmixPtr = nil          // unpublish before the object goes away
        ctx.surroundEQPtr = nil      // likewise for the multichannel EQ
        ctx.spatialUpmix = false
        upmixer = nil
        surroundEqualizer = nil
        if let abl = ctx.eqABL {
            free(abl.unsafeMutablePointer)   // the buffers point at memory we don't own
            ctx.eqABL = nil
        }
        if let m = ctx.spatialMixer { AudioUnitUninitialize(m); AudioComponentInstanceDispose(m); ctx.spatialMixer = nil }
        if let c = ctx.captureUnit { AudioUnitUninitialize(c); AudioComponentInstanceDispose(c); ctx.captureUnit = nil }
        if let p = ctx.playbackUnit { AudioUnitUninitialize(p); AudioComponentInstanceDispose(p); ctx.playbackUnit = nil }
        ctx.dmL?.deallocate(); ctx.dmL = nil
        ctx.dmR?.deallocate(); ctx.dmR = nil
        if let stage = ctx.stage {
            var c = 0
            while c < ctx.stageChannels { stage[c].deallocate(); c += 1 }
            stage.deallocate()
            ctx.stage = nil; ctx.stageChannels = 0
        }
        if let abl = ctx.captureABL {
            for ch in 0..<abl.count { abl[ch].mData?.deallocate() }
            free(abl.unsafeMutablePointer)
            ctx.captureABL = nil
        }
        self.ctx = nil
    }

    // MARK: Capture-rate change listener

    private func installSampleRateListener(_ device: AudioDeviceID) {
        guard device != AudioDeviceID(kAudioObjectUnknown),
              !rateListeners.contains(where: { $0.device == device }) else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            // Already on DispatchQueue.main (registered below) — call directly.
            // Wrapping in DispatchQueue.main.async trips Swift 6.2 Sendable checking
            // in release builds (Issue #1 §2).
            self?.handleFormatChange()
        }
        if AudioObjectAddPropertyListenerBlock(device, &addr, DispatchQueue.main, block) == noErr {
            rateListeners.append((device, block))
        }
    }

    private func removeSampleRateListener() {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        for l in rateListeners {
            AudioObjectRemovePropertyListenerBlock(l.device, &addr, DispatchQueue.main, l.block)
        }
        rateListeners.removeAll()
    }

    /// Either the capture source or the output sink renegotiated its sample rate
    /// (e.g. AirPods dropping to 24 kHz on mic use): rebuild at the new rate.
    private func handleFormatChange() {
        guard isRunning else { return }
        // A single AirPods rate flip fires the listener several times (and on two devices);
        // rebuilding per callback would tear the graph down mid-build. Coalesce, then check
        // whether either side's rate actually moved — most callbacks are no-ops.
        formatChangeGeneration &+= 1
        let gen = formatChangeGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.isRunning, gen == self.formatChangeGeneration else { return }
            let nowCap = deviceInputStreamSampleRate(self.startedCaptureID)
                ?? deviceNominalSampleRate(self.startedCaptureID)
            let nowOut = deviceNominalSampleRate(self.outputDeviceID)
            let capMoved = nowCap.map { abs($0 - self.activeSampleRate) > 1 } ?? false
            let outMoved = nowOut.map { abs($0 - self.activeOutputSampleRate) > 1 } ?? false
            guard capMoved || outMoved else { return }
            selog("sample rate changed (cap \(Int(self.activeSampleRate))→\(Int(nowCap ?? self.activeSampleRate)) Hz, "
                + "out \(Int(self.activeOutputSampleRate))→\(Int(nowOut ?? self.activeOutputSampleRate)) Hz), rebuilding")
            self.attemptFormatRebuild(retriesLeft: 2)
        }
    }

    /// Stop and rebuild the graph on the same devices (watchdog recovery, wake from sleep).
    /// Throws if the rebuild fails — the caller must then power down, because in tap mode a
    /// stopped engine with a live tap means the whole system stays muted.
    public func restartInPlace() throws {
        let out = outputDeviceID
        let cap = startedCaptureID
        stop()
        try start(outputDeviceID: out, captureDeviceID: cap)
    }

    /// IO liveness counters (frames in / frames out). Cheap and side-effect free — unlike
    /// `pollState()`, which resets the peak meters — so the watchdog can read it on its own
    /// schedule without stealing meter data from the UI tick.
    public func ioCounters() -> (captured: UInt64, played: UInt64) {
        guard let ctx else { return (0, 0) }
        return (ctx.totalCaptured, ctx.totalPlayed)
    }

    /// Rebuild the graph at the current device rate. On failure retry once after a short
    /// delay (the device is often still mid-reconfigure on the first attempt); if it still
    /// fails the engine is left stopped and `onFormatChange(false)` fires so the owner can
    /// power down — the engine must never strand the system in tap-muted silence silently.
    private func attemptFormatRebuild(retriesLeft: Int) {
        let out = outputDeviceID
        let cap = startedCaptureID
        stop()
        do {
            try start(outputDeviceID: out, captureDeviceID: cap)
            MainActor.assumeIsolated { onFormatChange?(true) }
        } catch {
            selog("format-change rebuild failed: \(error)")
            if retriesLeft > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    self?.attemptFormatRebuild(retriesLeft: retriesLeft - 1)
                }
            } else {
                MainActor.assumeIsolated { onFormatChange?(false) }
            }
        }
    }

    // MARK: Live state + params

    /// Read+reset the peak meters and poll the live engine state. Call ~30 Hz.
    public func pollState() -> EngineState {
        var s = EngineState()
        s.running = isRunning
        guard isRunning, let ctx else { return s }
        s.outputDeviceName = cachedOutputName            // cached: no per-tick CFString HAL fetch
        // Read+reset per-speaker feed peaks. The RT meter is post-EQ; the mixer applies
        // the same Soundstage Gain to every input bus, so mirror that gain for these bars.
        let channelCount = min(ctx.meterChannelCount, kAtmos714Channels)
        if channelCount > 2 {
            var pk = [Float](repeating: 0, count: channelCount)
            let gainDB = config.gain.isFinite ? config.gain : 0
            let sourceGain = Float(pow(10.0, Double(gainDB) / 20.0))
            var c = 0
            while c < channelCount {
                pk[c] = ctx.channelPeaks[c] * sourceGain
                ctx.channelPeaks[c] = 0
                c += 1
            }
            s.peaks = pk
        }
        // These are measured after the complete mixer, so EQ, Soundstage Gain, spatial
        // summation/HRTF, and reverb are reflected in the main L/R peak display.
        s.peakL = ctx.outputPeaks[0]; ctx.outputPeaks[0] = 0
        s.peakR = ctx.outputPeaks[1]; ctx.outputPeaks[1] = 0
        s.ringFill = ctx.ring.fill()
        s.totalCaptured = ctx.totalCaptured
        s.totalPlayed = ctx.totalPlayed
        // 3116 only changes on reconfigure/device-change — read it ~1 Hz, not every tick.
        if let mixer = ctx.spatialMixer {
            if pollTick % 15 == 0 {
                var v: UInt32 = 0; var sz = UInt32(MemoryLayout<UInt32>.size)
                if AudioUnitGetProperty(mixer, kPropAnyInputUsingPersonalizedHRTF, kAudioUnitScope_Global, 0, &v, &sz) == noErr {
                    cached3116 = (v != 0)
                }
            }
            s.personalizedHRTFEngaged = cached3116
        }
        pollTick &+= 1
        return s
    }

    /// Highest |sample| the capture side has seen since `start()` (never reset).
    /// 0 after several seconds of playback means the tap is handing us zero-filled
    /// buffers — the signature of a denied System Audio Recording grant (TCC returns
    /// noErr everywhere) or of the macOS 26 all-zero tap bug.
    public func peakSinceStart() -> Float { ctx?.peakEver ?? 0 }

    /// Read property 3116 fresh (un-downsampled) — for the process-tap spike's 1 Hz loop.
    public func readPersonalizedHRTFEngaged() -> Bool {
        guard isRunning, let mixer = ctx?.spatialMixer else { return false }
        var v: UInt32 = 0; var sz = UInt32(MemoryLayout<UInt32>.size)
        if AudioUnitGetProperty(mixer, kPropAnyInputUsingPersonalizedHRTF, kAudioUnitScope_Global, 0, &v, &sz) == noErr {
            return v != 0
        }
        return false
    }

    /// Live-update the source position/gain (safe while running; AudioUnitSetParameter).
    public func updateSource(azimuth: Float? = nil, elevation: Float? = nil, distance: Float? = nil,
                             gain: Float? = nil, width: Float? = nil) {
        if let a = azimuth { config.azimuth = a }
        if let e = elevation { config.elevation = e }
        if let d = distance { config.distance = min(max(d, 0.35), config.distanceMax) }
        if let g = gain { config.gain = g }
        if let w = width { config.stereoWidth = w }
        if let mixer = ctx?.spatialMixer { applySourceParams(mixer: mixer) }
    }

    /// Live-update the equalizer (gains, pre-amp, on/off). Never rebuilds the graph:
    /// stereo uses AUNBandEQ's bypass; 7.1.4 uses a smoothed software bypass in the DSP bank.
    public func updateEQ(_ eq: EQConfig) {
        config.eq = eq
        equalizer?.apply(eq, sampleRate: activeSampleRate)
        surroundEqualizer?.update(eq)
    }

    /// Live-update the upmixer's continuous parameters (no rebuild). Layout and FFT size
    /// are structural — route those through `reconfigure`.
    public func updateUpmix(_ u: UpmixConfig) {
        config.upmix = u
        upmixer?.update(u)
    }

    /// The pre-amp value actually in force (auto-computed or manual), for UI readout.
    public func currentPreampDB() -> Float { config.eq.effectivePreamp(sampleRate: activeSampleRate) }

    /// Capture sample rate of the running graph (48 kHz when stopped).
    public var currentSampleRate: Double { activeSampleRate }

    /// Live-update the internal reverb wet/dry blend + gain (no-op unless the reverb
    /// path is active — see reverbActive). Safe while running.
    public func updateReverb(blend: Float? = nil, gain: Float? = nil) {
        if let b = blend { config.reverbBlend = b }
        if let g = gain { config.globalReverbGain = g }
        if let mixer = ctx?.spatialMixer { applyReverbParams(mixer: mixer) }
    }

    /// The internal reverb wet path only renders under HRTF/HRTF-HQ; under
    /// Use Output Type it is inert and ReverbBlend would only attenuate the dry path.
    private var reverbActive: Bool { config.reverbEnabled && config.algorithm != .useOutputType }

    private func applySourceParams(mixer: AudioUnit) {
        // Below ~0.2 m the UseOutputType renderer collapses the stereo image back into
        // the head; clamp at the engine boundary so no caller can drive it there.
        let dist = min(max(config.distance, 0.35), config.distanceMax)
        if config.sourceMode.isDualPoint {
            // Two virtual speakers: bus 0 = L (az − spread), bus 1 = R (az + spread);
            // config.azimuth rotates the whole stage. el/distance/gain shared.
            let spread = config.stereoWidth
            AudioUnitSetParameter(mixer, kParamAzimuth, kAudioUnitScope_Input, 0, AudioUnitParameterValue(config.azimuth - spread), 0)
            AudioUnitSetParameter(mixer, kParamAzimuth, kAudioUnitScope_Input, 1, AudioUnitParameterValue(config.azimuth + spread), 0)
            for e: AudioUnitElement in [0, 1] {
                AudioUnitSetParameter(mixer, kParamElevation, kAudioUnitScope_Input, e, AudioUnitParameterValue(config.elevation), 0)
                AudioUnitSetParameter(mixer, kParamDistance,  kAudioUnitScope_Input, e, AudioUnitParameterValue(dist), 0)
                AudioUnitSetParameter(mixer, kParamGain,      kAudioUnitScope_Input, e, AudioUnitParameterValue(config.gain), 0)
            }
        } else if config.sourceMode.isUpmix || config.sourceMode.isSurround {
            // 6 (5.1) or 12 (7.1.4) virtual speakers at canonical Atmos_7_1_4 angles +
            // bypassed LFE (bus 3). Identical bus geometry between native 7.1.4 and upmix.
            let n = config.sourceMode.isUpmix ? config.sourceMode.upmixChannels : kAtmos714Channels
            var b = 0
            while b < n {
                let e = AudioUnitElement(b)
                AudioUnitSetParameter(mixer, kParamGain, kAudioUnitScope_Input, e, AudioUnitParameterValue(config.gain), 0)
                if b != kAtmos714LFEChannel {
                    AudioUnitSetParameter(mixer, kParamAzimuth,   kAudioUnitScope_Input, e, AudioUnitParameterValue(kAtmos714Azimuth[b] + config.azimuth), 0)
                    AudioUnitSetParameter(mixer, kParamElevation, kAudioUnitScope_Input, e, AudioUnitParameterValue(kAtmos714Elevation[b] + config.elevation), 0)
                    AudioUnitSetParameter(mixer, kParamDistance,  kAudioUnitScope_Input, e, AudioUnitParameterValue(dist), 0)
                }
                b += 1
            }
        } else {
            AudioUnitSetParameter(mixer, kParamAzimuth,   kAudioUnitScope_Input, 0, AudioUnitParameterValue(config.azimuth), 0)
            AudioUnitSetParameter(mixer, kParamElevation, kAudioUnitScope_Input, 0, AudioUnitParameterValue(config.elevation), 0)
            AudioUnitSetParameter(mixer, kParamDistance,  kAudioUnitScope_Input, 0, AudioUnitParameterValue(dist), 0)
            AudioUnitSetParameter(mixer, kParamGain,      kAudioUnitScope_Input, 0, AudioUnitParameterValue(config.gain), 0)
        }
    }

    private func applyReverbParams(mixer: AudioUnit) {
        let buses: [AudioUnitElement]
        if config.sourceMode.isDualPoint {
            buses = [0, 1]
        } else if config.sourceMode.isUpmix {
            buses = (0..<config.sourceMode.upmixChannels).filter { $0 != kAtmos714LFEChannel }.map { AudioUnitElement($0) }
        } else if config.sourceMode.isSurround {
            buses = (0..<kAtmos714Channels).filter { $0 != kAtmos714LFEChannel }.map { AudioUnitElement($0) }
        } else {
            buses = [0]
        }
        let blend: Float = reverbActive ? config.reverbBlend : 0
        for e in buses {
            AudioUnitSetParameter(mixer, kParamReverbBlend, kAudioUnitScope_Input, e, AudioUnitParameterValue(blend), 0)
        }
        if reverbActive {
            AudioUnitSetParameter(mixer, kParamGlobalReverbGain, kAudioUnitScope_Global, 0, AudioUnitParameterValue(config.globalReverbGain), 0)
        }
    }

    /// Push non-structural AUSpatialMixer property changes live without stopping HAL IO.
    /// Avoiding teardown/restart on AirPods prevents Bluetooth head-tracking renegotiation
    /// stalls, ring-buffer starvation, and temporary pitch warps when switching presets or
    /// toggling head tracking / algorithm / reverb.
    private func applyLiveMixerProperties(mixer: AudioUnit, from old: SpatialConfig, to new: SpatialConfig) {
        let mode = new.sourceMode
        let busCount = mode.inputBusCount
        let bed = mode.isBed
        let surround = mode.isSurround

        if new.outputType != old.outputType {
            var outType = new.outputType.rawValue
            let st = AudioUnitSetProperty(mixer, kPropOutputType, kAudioUnitScope_Global, 0,
                                          &outType, UInt32(MemoryLayout<UInt32>.size))
            if st != noErr {
                AudioUnitSetProperty(mixer, kPropOutputType, kAudioUnitScope_Input, 0,
                                     &outType, UInt32(MemoryLayout<UInt32>.size))
            }
        }
        if new.headTracking != old.headTracking {
            setU32(mixer, kPropEnableHeadTracking, scope: kAudioUnitScope_Global, element: 0,
                   value: new.headTracking ? 1 : 0, label: "live EnableHeadTracking")
        }
        if new.hrtfMode != old.hrtfMode {
            setU32(mixer, kPropPersonalizedHRTFMode, scope: kAudioUnitScope_Global, element: 0,
                   value: new.hrtfMode.rawValue, label: "live PersonalizedHRTFMode")
        }

        let algoChanged = new.algorithm != old.algorithm
        let flagsChanged = new.interauralDelay != old.interauralDelay || new.distanceAttenuation != old.distanceAttenuation
        let distParamsChanged = new.distanceRef != old.distanceRef || new.distanceMax != old.distanceMax || new.distanceMaxAtten != old.distanceMaxAtten
        let curveChanged = new.attenuationCurve != old.attenuationCurve

        if algoChanged || flagsChanged || distParamsChanged || curveChanged {
            var renderFlags: UInt32 = 0
            if new.interauralDelay { renderFlags |= kRenderFlagInterAuralDelay }
            if new.distanceAttenuation { renderFlags |= kRenderFlagDistanceAtten }
            var dp = DistanceParams(referenceDistance: new.distanceRef,
                                    maxDistance: new.distanceMax,
                                    maxAttenuation: new.distanceMaxAtten)
            for bus in 0..<busCount {
                let isLFE = (surround || mode.isUpmix) && Int(bus) == kAtmos714LFEChannel
                let spatializedPoint = !bed && !isLFE
                if algoChanged {
                    setU32(mixer, kAudioUnitProperty_SpatializationAlgorithm, scope: kAudioUnitScope_Input,
                           element: bus, value: new.algorithm.rawValue, label: "live Algorithm[\(bus)]")
                }
                if spatializedPoint {
                    if flagsChanged {
                        setU32(mixer, kPropRenderingFlags, scope: kAudioUnitScope_Input, element: bus,
                               value: renderFlags, label: "live RenderingFlags[\(bus)]")
                    }
                    if distParamsChanged {
                        AudioUnitSetProperty(mixer, kPropDistanceParams, kAudioUnitScope_Input, bus,
                                             &dp, UInt32(MemoryLayout<DistanceParams>.size))
                    }
                    if curveChanged {
                        setU32(mixer, kPropAttenuationCurve, scope: kAudioUnitScope_Input, element: bus,
                               value: new.attenuationCurve.rawValue, label: "live AttenuationCurve[\(bus)]")
                    }
                }
            }
        }

        let oldRevActive = old.reverbEnabled && old.algorithm != .useOutputType
        let newRevActive = new.reverbEnabled && new.algorithm != .useOutputType
        if newRevActive != oldRevActive {
            setU32(mixer, kPropUsesInternalReverb, scope: kAudioUnitScope_Global, element: 0,
                   value: newRevActive ? 1 : 0, label: "live UsesInternalReverb")
        }
        if newRevActive && (new.reverbRoomType != old.reverbRoomType || !oldRevActive) {
            setU32(mixer, kPropReverbRoomType, scope: kAudioUnitScope_Global, element: 0,
                   value: new.reverbRoomType.rawValue, label: "live ReverbRoomType")
        }
        if algoChanged || new.hrtfMode != old.hrtfMode || new.outputType != old.outputType {
            pollTick = 0   // refresh personalized HRTF (3116) status on the next UI poll
        }
    }

    /// Apply a new config. Only topology changes that alter the bus count, mixer presence,
    /// or STFT buffer size rebuild the graph; all AUSpatialMixer properties (head tracking,
    /// algorithm, reverb, distance model, source staging) update live without stopping IO.
    public func reconfigure(_ newConfig: SpatialConfig) throws {
        let needsRebuild = isRunning && (
            newConfig.spatialize != config.spatialize ||
            newConfig.sourceMode != config.sourceMode ||
            (newConfig.sourceMode.isUpmix && newConfig.upmix.fftSize != config.upmix.fftSize))
        if needsRebuild {
            let out = outputDeviceID
            let cap = startedCaptureID   // preserve the capture source (tap aggregate vs loopback)
            stop()
            config = newConfig
            try start(outputDeviceID: out, captureDeviceID: cap)
        } else {
            let prev = config
            config = newConfig
            equalizer?.apply(config.eq, sampleRate: activeSampleRate)
            surroundEqualizer?.update(config.eq)
            upmixer?.update(config.upmix)
            if let mixer = ctx?.spatialMixer {
                applyLiveMixerProperties(mixer: mixer, from: prev, to: config)
                applySourceParams(mixer: mixer)
                applyReverbParams(mixer: mixer)
            }
        }
    }
}
