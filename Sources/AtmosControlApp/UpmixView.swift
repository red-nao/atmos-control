// AtmosControlApp/UpmixView.swift — the Upmix section of Full Control.
//
// Focused on three musical axes — Ambience (overall spatial expansion), Center focus
// (gentle vocal anchoring without collapsing stereo width), and Height — with minimal
// speaker/reflection trims tucked under Advanced.
//
// Everything except ON/OFF, Target layout, and FFT size updates live without rebuilding
// the audio graph.

import SwiftUI
import SpatialEngine

struct UpmixSection: View {
    @Environment(EngineController.self) private var controller
    @State private var advancedExpanded = false

    private var up: UpmixConfig { controller.config.upmix }

    var body: some View {
        Section {
            Toggle("Upmix stereo to surround", isOn: Binding(get: { up.enabled },
                                                             set: { controller.setUpmixEnabled($0) }))
                .disabled(!controller.upmixAvailable)

            if !controller.upmixAvailable {
                Label(controller.captureChoice == .surround
                      ? "The 7.1.4 capture is already multichannel — nothing to upmix."
                      : "Upmix needs spatial audio switched on.",
                      systemImage: "info.circle")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            Group {
                Picker("Target layout", selection: Binding(get: { up.layout },
                                                           set: { controller.setUpmixLayout($0) })) {
                    ForEach(UpmixLayout.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)

                liveSlider("Ambience", Param.upAmbience, value: up.ambience) {
                    controller.setUpmix(ambience: $0)
                }

                liveSlider("Center focus", Param.upCenter, value: up.centerFocus) {
                    controller.setUpmix(centerFocus: $0)
                }

                if up.layout == .surround714 {
                    liveSlider("Height", Param.upHeight, value: up.heightTrim) {
                        controller.setUpmix(heightTrim: $0)
                    }
                }

                DisclosureGroup(isExpanded: $advancedExpanded) {
                    liveSlider("Surround trim", Param.upSurround, value: up.surroundTrim) {
                        controller.setUpmix(surroundTrim: $0)
                    }
                    liveSlider("Reflections", Param.upReflections, value: up.reflections) {
                        controller.setUpmix(reflections: $0)
                    }
                    Picker("FFT size", selection: Binding(get: { up.fftSize },
                                                          set: { controller.setUpmixFFTSize($0) })) {
                        Text("1024").tag(1024)
                        Text("2048").tag(2048)
                    }
                    .pickerStyle(.segmented)
                    LabeledContent("Added latency") {
                        Text(String(format: "%.0f ms", controller.upmixLatencyMS))
                            .font(.system(.callout, design: .monospaced)).monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Button("Reset upmix") { controller.resetUpmix() }
                } label: {
                    Text("Advanced")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture { withAnimation { advancedExpanded.toggle() } }
                }

                if controller.config.headTracking {
                    Label("Head tracking follows about \(Int(controller.upmixLatencyMS.rounded())) ms later while upmixing.",
                          systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .disabled(!up.enabled || !controller.upmixAvailable)
            .opacity(up.enabled && controller.upmixAvailable ? 1 : 0.45)
        } header: {
            Text("Upmix")
        } footer: {
            SectionFootnote("Separates diffuse room cues from primary instruments in Mid/Side space and distributes them across \(up.layout == .surround714 ? "twelve" : "six") virtual speakers while keeping sub-bass and direct transients phase-pure in the front pair. Turning it on or off rebuilds the audio graph (~200 ms gap).")
        }
    }

    @ViewBuilder
    private func liveSlider(_ label: String, _ spec: ParamSpec, value: Float,
                            live: @escaping (Float) -> Void) -> some View {
        LabeledContent(label) {
            HStack(spacing: 10) {
                StepSlider(value: Double(value), range: spec.range, step: spec.step) { live(Float($0)) }
                Text(spec.text(value))
                    .font(.system(.callout, design: .monospaced)).monospacedDigit()
                    .foregroundStyle(.secondary).frame(width: 66, alignment: .trailing)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { live(Float(spec.def)) }
                    .help("Double-click to reset to default (\(spec.text(spec.def)))")
            }
        }
    }
}
