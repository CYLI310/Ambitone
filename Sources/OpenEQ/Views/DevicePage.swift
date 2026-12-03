import CoreAudio
import OpenEQKit
import SwiftUI

struct DevicePage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                if let d = model.activeDevice {
                    HStack(spacing: 14) {
                        Image(systemName: d.symbolName)
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(.white)
                            .frame(width: 46, height: 46)
                            .glassEffect(.regular.tint(.accentColor), in: .circle)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(d.name).font(.title3.weight(.semibold))
                            Text([d.manufacturer, d.transportName, "\(d.outputChannels) channels"].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        HStack(spacing: 6) {
                            StatusDot(status: model.status, paused: model.isOutputPaused)
                            Text(model.isOutputPaused ? "Paused" : model.status.label).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
                Toggle("Follow the system output device", isOn: $model.followSystemDevice)
                Picker("Output device", selection: Binding(
                    get: { model.activeDevice?.uid ?? "" },
                    set: { uid in if let d = model.devices.first(where: { $0.uid == uid }) { model.chooseOutput(d) } })) {
                    ForEach(model.devices) { d in Text(d.name).tag(d.uid) }
                }
            } header: {
                SectionTitle("Output", systemImage: "hifispeaker.2")
            } footer: {
                Text("Choosing a device here also makes it the macOS output, so every app follows.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            DeviceSwitchingSection()

            if let d = model.activeDevice {
                Section {
                    LabeledContent("Sample rate") {
                        HStack {
                            Picker("Sample rate", selection: Binding(get: { d.nominalSampleRate }, set: { model.setDeviceSampleRate($0) })) {
                                ForEach(d.availableSampleRates, id: \.self) { Text(Format.sampleRate($0)).tag($0) }
                            }
                            .labelsHidden()
                            .fixedSize()
                            Button("Use Highest") { model.useHighestSampleRate() }
                                .buttonStyle(.glass)
                                .disabled(d.availableSampleRates.max() == d.nominalSampleRate)
                        }
                    }
                    LabeledContent("Bit depth") {
                        if model.physicalFormats.count > 1, let cur = model.currentPhysicalFormat {
                            Picker("Bit depth", selection: Binding(get: { cur }, set: { model.setPhysicalFormat($0) })) {
                                ForEach(model.physicalFormats) { Text($0.label).tag($0) }
                            }
                            .labelsHidden()
                            .fixedSize()
                        } else {
                            Text(model.currentPhysicalFormat?.label ?? "—").foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    SectionTitle("Format", systemImage: "waveform")
                } footer: {
                    Text("The whole system mixes and is processed at this rate. Higher rates move filter artifacts further above the audible band; the matched filter design keeps the EQ shape identical at every rate.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section {
                LabeledContent("Processing", value: "64-bit floating point, \(model.design.shortLabel.lowercased()) filters")
                LabeledContent("Processing rate", value: Format.sampleRate(model.sampleRate))
                LabeledContent("Captured channels", value: "\(model.tapChannels)")
                LabeledContent("Added latency", value: String(format: "%.2f ms (limiter look-ahead)", Double(model.latencyFrames) / model.sampleRate * 1000))
                Picker("I/O buffer", selection: $model.bufferFrames) {
                    Text("System default").tag(0)
                    ForEach([64, 128, 256, 512, 1024, 2048], id: \.self) { Text("\($0) frames").tag($0) }
                }
                if model.ioBufferFrames > 0 {
                    LabeledContent("Current buffer", value: String(format: "%d frames · %.1f ms", model.ioBufferFrames, Double(model.ioBufferFrames) / model.sampleRate * 1000))
                }
                LabeledContent("DSP load") { DSPLoadValue() }
                LabeledContent("Overloads", value: "\(model.overloads)")
                HStack {
                    Spacer()
                    Button("Restart Audio Engine") { model.scheduleRestart(delay: 0) }.buttonStyle(.glass)
                }
            } header: {
                SectionTitle("Engine", systemImage: "cpu")
            }
        }
        .formStyle(.grouped)
        .onAppear { model.refreshDevices(); model.refreshFormats() }
    }
}

private struct DSPLoadValue: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        Text(String(format: "%.2f%%", model.live.meters.load * 100)).monospacedDigit().foregroundStyle(.secondary)
    }
}

/// What happens when headphones, a DAC or a Bluetooth device appears or disappears.
struct DeviceSwitchingSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Section {
            Picker("When a device is connected", selection: $model.switchMode) {
                ForEach(DeviceSwitchMode.allCases) { Text($0.label).tag($0) }
            }
            Text(modeDetail).font(.callout).foregroundStyle(.secondary)
            ParameterSlider(label: "Safe starting volume", value: $model.safeVolume, range: 0.05...1, step: 0.05, defaultValue: 0.35,
                            format: { "\(Int(($0 * 100).rounded()))%" },
                            help: "A newly connected device never starts louder than this")
                .disabled(model.switchMode == .off)
            DetailToggle(title: "Pause audio when the current device disconnects",
                         detail: "Unplugging headphones or losing Bluetooth pauses everything instead of switching to the speakers, and OpenEQ asks where to play.",
                         isOn: $model.guardDisconnect)
            if !model.trustedDevices.isEmpty {
                ForEach(model.trustedDevices.sorted(by: { $0.value < $1.value }), id: \.key) { uid, name in
                    LabeledContent {
                        Button("Forget") { model.trustedDevices[uid] = nil }.buttonStyle(.glass).controlSize(.small)
                    } label: {
                        Label(name, systemImage: "checkmark.seal")
                        Text("Switches without asking")
                    }
                }
            }
        } header: {
            SectionTitle("Device Switching", systemImage: "cable.connector")
        }
    }

    private var modeDetail: String {
        let percent = "\(Int((model.safeVolume * 100).rounded()))%"
        switch model.switchMode {
        case .ask:
            return "OpenEQ asks before sound moves to a new device. Until you answer, all audio is paused, so nothing blasts out unexpectedly."
        case .automatic:
            return "Sound moves to a new device right away, but its volume is first lowered to \(percent) if it was higher."
        case .off:
            return "macOS decides where sound goes. OpenEQ follows without asking or changing the volume."
        }
    }
}
