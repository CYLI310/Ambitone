import OpenEQKit
import SwiftUI

/// A section header with an SF Symbol, used by the form pages.
struct SectionTitle: View {
    let title: String
    let systemImage: String
    init(_ title: String, systemImage: String) { self.title = title; self.systemImage = systemImage }
    var body: some View { Label(title, systemImage: systemImage) }
}

/// Toggle with a title and a secondary explanation line.
struct DetailToggle: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            Text(title)
            Text(detail)
        }
    }
}

struct StereoPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                DetailToggle(title: "Crossfeed",
                             detail: "Blends a delayed, low-passed part of each channel into the other ear, like listening to speakers. Reduces headphone fatigue. Based on Bauer's BS2B filter.",
                             isOn: $model.effects.crossfeedEnabled)
                Picker("Preset", selection: Binding(
                    get: { CrossfeedPreset.all.first { $0.cutoff == model.effects.crossfeedCutoff && $0.feed == model.effects.crossfeedFeed }?.name ?? "Custom" },
                    set: { name in
                        if let p = CrossfeedPreset.all.first(where: { $0.name == name }) {
                            model.effects.crossfeedCutoff = p.cutoff
                            model.effects.crossfeedFeed = p.feed
                        }
                    })) {
                    ForEach(CrossfeedPreset.all) { Text($0.name).tag($0.name) }
                    Text("Custom").tag("Custom")
                }
                ParameterSlider(label: "Cutoff", value: $model.effects.crossfeedCutoff, range: 300...2000, step: 10, defaultValue: 700,
                                format: { "\(Int($0)) Hz" })
                ParameterSlider(label: "Feed level", value: $model.effects.crossfeedFeed, range: 1...15, step: 0.5, defaultValue: 4.5,
                                format: { String(format: "%.1f dB", $0) }, help: "Lower values blend more of the opposite channel")
            } header: {
                SectionTitle("Crossfeed", systemImage: "headphones")
            } footer: {
                if model.spatial.isOn {
                    Text("Spatial Audio is on and already places the sound outside your head, so crossfeed is not used. Turning crossfeed on switches Spatial Audio off.")
                }
            }

            Section {
                ParameterSlider(label: "Width", value: $model.effects.width, range: 0...2, step: 0.01, defaultValue: 1,
                                format: { "\(Int(($0 * 100).rounded()))%" }, help: "0% = mono, 100% = original, 200% = extra wide (mid/side)")
                ParameterSlider(label: "Balance", value: $model.effects.balance, range: -1...1, step: 0.01, defaultValue: 0,
                                format: { v in v == 0 ? "Center" : (v < 0 ? "L \(Int((-v * 100).rounded()))%" : "R \(Int((v * 100).rounded()))%") })
            } header: {
                SectionTitle("Stereo Image", systemImage: "arrow.left.and.right")
            }

            Section {
                Toggle("Mono", isOn: $model.effects.mono)
                Toggle("Swap left and right", isOn: $model.effects.swapChannels)
                Toggle("Invert left polarity", isOn: $model.effects.invertLeft)
                Toggle("Invert right polarity", isOn: $model.effects.invertRight)
            } header: {
                SectionTitle("Channels", systemImage: "rectangle.split.2x1")
            }
        }
        .formStyle(.grouped)
        .disabled(!model.powerOn)
    }
}

struct OutputPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                LabeledContent("Output level") { CompactOutputMeter().frame(maxWidth: 320) }
                LabeledContent("Limiter gain reduction") { GainReductionText() }
                ClippingWarning()
            } header: {
                SectionTitle("Levels", systemImage: "chart.bar.fill")
            }

            Section {
                ParameterSlider(label: "Boost", value: $model.effects.boost, range: 0...24, step: 0.5, defaultValue: 0,
                                format: { String(format: "+%.1f dB", $0) },
                                help: "Makes quiet sources louder than the system maximum. Keep the limiter on.")
                ParameterSlider(label: "Software volume", value: $model.effects.softwareVolume, range: 0...1, step: 0.01, defaultValue: 1,
                                format: { v in v <= 0.0001 ? "Muted" : String(format: "%.1f dB", EQMath.volumeToDB(v)) },
                                help: "For devices without a hardware volume control (HDMI, DisplayPort, some DACs)")
                if let device = model.activeDevice, !device.hasVolumeControl {
                    Label("\(device.name) has no hardware volume control, so the volume keys don't change it. Use the software volume here or in the menu bar.", systemImage: "info.circle")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } header: {
                SectionTitle("Volume", systemImage: "speaker.wave.3")
            }

            Section {
                DetailToggle(title: "Limiter",
                             detail: "A transparent 1.5 ms look-ahead brickwall limiter. It does nothing until a peak would exceed the ceiling, so boosts and EQ can never clip.",
                             isOn: $model.effects.limiterEnabled)
                ParameterSlider(label: "Ceiling", value: $model.effects.limiterCeiling, range: -12...0, step: 0.1, defaultValue: -0.3,
                                format: { String(format: "%.1f dBFS", $0) })
                    .disabled(!model.effects.limiterEnabled)
                ParameterSlider(label: "Release", value: $model.effects.limiterRelease, range: 10...1000, step: 5, defaultValue: 80,
                                format: { "\(Int($0)) ms" })
                    .disabled(!model.effects.limiterEnabled)
            } header: {
                SectionTitle("Limiter", systemImage: "waveform.badge.exclamationmark")
            }
        }
        .formStyle(.grouped)
        .disabled(!model.powerOn)
    }
}

private struct GainReductionText: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        Text(String(format: "%.1f dB", model.live.meters.reduction))
            .monospacedDigit()
            .foregroundStyle(model.live.meters.reduction < -0.05 ? .orange : .secondary)
    }
}

struct MixerPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            Section {
                if model.mixerApps.isEmpty {
                    ContentUnavailableView("No Apps Playing", systemImage: "speaker.slash",
                                           description: Text("Apps that play sound show up here."))
                        .frame(minHeight: 180)
                } else {
                    ForEach(model.mixerApps) { app in MixerRow(app: app) }
                }
            } header: {
                SectionTitle("Apps", systemImage: "square.stack.3d.up")
            } footer: {
                Text("Apps are mixed before the equalizer. The first time you change an app's level, OpenEQ gives it its own tap, which causes a brief dropout.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { model.attachMixer() }
        .onDisappear { model.detachMixer() }
        .disabled(!model.powerOn)
    }
}

private struct MixerRow: View {
    @Environment(AppModel.self) private var model
    let app: MixerApp

    var body: some View {
        let vol = model.volume(for: app)
        HStack(spacing: 12) {
            Group {
                if let icon = app.icon { Image(nsImage: icon).resizable() }
                else { Image(systemName: "app.dashed").resizable().foregroundStyle(.secondary) }
            }
            .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name).lineLimit(1)
                HStack(spacing: 4) {
                    Circle().fill(app.isPlaying ? Color.green : Color.gray.opacity(0.5)).frame(width: 6, height: 6)
                    Text(app.isPlaying ? "Playing" : "Idle").font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(width: 180, alignment: .leading)
            Button {
                var v = vol; v.muted.toggle(); model.setVolume(v, for: app)
            } label: {
                Image(systemName: vol.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .foregroundStyle(vol.muted ? Color.red : Color.primary)
                    .frame(width: 30, height: 30)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(vol.muted ? .regular.tint(.red.opacity(0.3)).interactive() : .regular.interactive(), in: .circle)
            .help(vol.muted ? "Unmute" : "Mute")
            Slider(value: Binding(get: { vol.gain }, set: { g in var v = vol; v.gain = (g * 100).rounded() / 100; model.setVolume(v, for: app) }), in: 0...2)
                .disabled(vol.muted)
            Text("\(Int((vol.gain * 100).rounded()))%")
                .monospacedDigit().frame(width: 48, alignment: .trailing)
                .foregroundStyle(vol.gain > 1 ? Color.orange : Color.secondary)
                .onTapGesture(count: 2) { model.setVolume(AppVolume(), for: app) }
                .help("Double-click to reset to 100%")
        }
        .padding(.vertical, 4)
    }
}
