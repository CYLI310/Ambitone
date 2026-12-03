import AppKit
import OpenEQKit
import SwiftUI

struct MenuBarView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 14) {
            header

            if let p = model.pendingSwitch {
                PausedCard(pending: p)
            }

            ResponseGraph(interactive: false, showLabels: false, cornerRadius: 16)
                .frame(height: 96)
                .opacity(model.powerOn ? 1 : 0.4)

            HStack(spacing: 8) {
                Menu {
                    Section("Built-in") { ForEach(BuiltInPresets.all) { p in Button(p.name) { model.apply(p) } } }
                    if !model.userPresets.isEmpty {
                        Section("My Presets") { ForEach(model.userPresets) { p in Button(p.name) { model.apply(p) } } }
                    }
                } label: {
                    Label(model.presetTitle, systemImage: "music.note.list")
                }
                .menuStyle(.button)
                .buttonStyle(.glass)
                .layoutPriority(1)
                Spacer(minLength: 0)
                GlassToggleChip(title: "Bypass", systemImage: "circle.lefthalf.filled",
                                isOn: $model.bypass, tint: .orange)
                    .disabled(!model.powerOn)
            }

            GlassSegmentedPicker(selection: $model.eq.mode, options: EQMode.allCases, title: \.label)

            if model.eq.mode == .basic {
                HStack(spacing: 22) {
                    Knob(value: $model.eq.basic.bass, range: -12...12, label: "Bass", size: 54)
                    Knob(value: $model.eq.basic.mids, range: -12...12, label: "Mids", size: 54)
                    Knob(value: $model.eq.basic.treble, range: -12...12, label: "Treble", size: 54)
                }
                .frame(maxWidth: .infinity)
            }

            VStack(spacing: 8) {
                compactSlider("Boost", systemImage: "plus.circle", value: $model.effects.boost, range: 0...24,
                              text: String(format: "+%.1f dB", model.effects.boost))
                if let d = model.activeDevice, !d.hasVolumeControl {
                    compactSlider("Volume", systemImage: "speaker.wave.2", value: $model.effects.softwareVolume, range: 0...1,
                                  text: model.effects.softwareVolume <= 0.0001 ? "Muted" : String(format: "%.0f dB", EQMath.volumeToDB(model.effects.softwareVolume)))
                }
                CompactOutputMeter().padding(.top, 2)
            }

            GlassEffectContainer(spacing: 8) {
                Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                    GridRow {
                        GlassToggleChip(title: "Spatial Audio", systemImage: "person.wave.2",
                                        isOn: Binding(get: { model.spatial.isOn }, set: { model.spatial.setOn($0) }), expands: true)
                        GlassToggleChip(title: "Crossfeed", systemImage: "headphones", isOn: $model.effects.crossfeedEnabled, expands: true)
                    }
                    GridRow {
                        GlassToggleChip(title: "Limiter", systemImage: "waveform.badge.exclamationmark", isOn: $model.effects.limiterEnabled, expands: true)
                        GlassToggleChip(title: "Mono", systemImage: "circle", isOn: $model.effects.mono, expands: true)
                    }
                }
            }
            .disabled(!model.powerOn)

            Divider()

            HStack(spacing: 8) {
                OutputDeviceMenu()
                    .menuStyle(.button)
                    .buttonStyle(.glass)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                Button {
                    openWindow(id: "main")
                    NSApp.activate()
                } label: {
                    Image(systemName: "macwindow")
                }
                .buttonStyle(.glass)
                .help("Open OpenEQ")
                Button {
                    NSApp.terminate(nil)
                } label: {
                    Image(systemName: "power")
                }
                .buttonStyle(.glass)
                .help("Quit OpenEQ")
            }
        }
        // Fixed content width: every row is laid out to exactly this, so nothing can push the
        // panel wider and shift the margins.
        .frame(width: 328)
        .padding(16)
        .animation(.snappy(duration: 0.25), value: model.pendingSwitch?.id)
        .onAppear { model.attachUI(); model.refreshDevices() }
        .onDisappear { model.detachUI() }
    }

    private var header: some View {
        @Bindable var model = model
        return HStack(spacing: 10) {
            Image(systemName: "slider.vertical.3")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .glassEffect(.regular.tint(model.powerOn ? .accentColor : .gray), in: .circle)
            VStack(alignment: .leading, spacing: 2) {
                Text("OpenEQ").font(.headline)
                HStack(spacing: 5) {
                    StatusDot(status: model.status, paused: model.isOutputPaused)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            Toggle("Power", isOn: $model.powerOn).toggleStyle(.switch).labelsHidden()
        }
    }

    private var subtitle: String {
        if model.isOutputPaused { return "Audio paused" }
        guard model.status == .running, let d = model.activeDevice else { return model.status.label }
        return "\(d.name) · \(Format.sampleRate(model.sampleRate))"
    }

    private func compactSlider(_ label: String, systemImage: String, value: Binding<Double>, range: ClosedRange<Double>, text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage).foregroundStyle(.secondary).frame(width: 18)
            Text(label).font(.callout).frame(width: 52, alignment: .leading)
            Slider(value: value, in: range).controlSize(.small)
            Text(text).font(.caption).monospacedDigit().foregroundStyle(.secondary).frame(width: 60, alignment: .trailing)
        }
    }
}

/// Shown in the menu bar while a device switch waits for the user.
private struct PausedCard: View {
    @Environment(AppModel.self) private var model
    let pending: PendingSwitch

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "speaker.slash.fill").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.callout.weight(.semibold))
                    Text(model.outputHeld ? "All audio is paused until you choose." : "Waiting for your choice.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 8) {
                Button("Review…") { model.reviewPendingSwitch() }.buttonStyle(.glass)
                Spacer()
                Button(pending.kind == .newDevice ? "Switch" : "Play Here") { model.confirmPendingSwitch() }
                    .buttonStyle(.glassProminent)
            }
            .controlSize(.small)
        }
        .padding(12)
        .glassEffect(.regular.tint(.orange.opacity(0.18)), in: .rect(cornerRadius: 16))
    }

    private var title: String {
        switch pending.kind {
        case .newDevice: return "\(pending.target.name) connected"
        case .fallback(let lost, _): return "\(lost) disconnected"
        }
    }
}

/// Diagnostics only: shows the menu bar panel's view in an ordinary window, so its layout can be
/// captured and checked without clicking the status item.
@MainActor
enum MenuBarPreview {
    private static var window: NSWindow?

    static func show(_ model: AppModel) {
        let hosting = NSHostingView(rootView: MenuBarView().environment(model))
        hosting.sizingOptions = [.intrinsicContentSize]
        let window = self.window ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 600),
                                             styleMask: [.titled, .closable, .fullSizeContentView],
                                             backing: .buffered, defer: false)
        window.title = "OpenEQ Menu Bar Preview"
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.setContentSize(hosting.fittingSize)
        window.center()
        window.orderFrontRegardless()
        self.window = window
    }
}
