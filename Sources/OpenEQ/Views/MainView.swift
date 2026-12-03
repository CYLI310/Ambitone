import AppKit
import OpenEQKit
import SwiftUI

enum Page: String, CaseIterable, Identifiable {
    case equalizer, spatial, stereo, output, mixer, presets, device, settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .equalizer: return "Equalizer"
        case .spatial: return "Spatial Audio"
        case .stereo: return "Headphones & Stereo"
        case .output: return "Output & Limiter"
        case .mixer: return "App Mixer"
        case .presets: return "Presets & AutoEQ"
        case .device: return "Audio Device"
        case .settings: return "Settings"
        }
    }
    var subtitle: String {
        switch self {
        case .equalizer: return "Basic, graphic and parametric EQ"
        case .spatial: return "3D sound, virtual speakers and head tracking"
        case .stereo: return "Crossfeed, width, balance and channels"
        case .output: return "Boost, volume and clip protection"
        case .mixer: return "Per-app volume"
        case .presets: return "Presets, AutoEQ and Equalizer APO"
        case .device: return "Output, switching and format"
        case .settings: return "Behaviour and filter design"
        }
    }
    var icon: String {
        switch self {
        case .equalizer: return "slider.vertical.3"
        case .spatial: return "person.wave.2"
        case .stereo: return "headphones"
        case .output: return "speaker.wave.3"
        case .mixer: return "square.stack.3d.up"
        case .presets: return "music.note.list"
        case .device: return "hifispeaker.2"
        case .settings: return "gearshape"
        }
    }
}

struct MainView: View {
    @Environment(AppModel.self) private var model
    @State private var page: Page? = .equalizer

    var body: some View {
        @Bindable var model = model
        let current = page ?? .equalizer
        NavigationSplitView {
            List(selection: $page) {
                Section("Sound") {
                    ForEach([Page.equalizer, .spatial, .stereo, .output, .mixer]) { p in Label(p.title, systemImage: p.icon).tag(p) }
                }
                Section("Library") {
                    Label(Page.presets.title, systemImage: Page.presets.icon).tag(Page.presets)
                }
                Section("System") {
                    ForEach([Page.device, .settings]) { p in Label(p.title, systemImage: p.icon).tag(p) }
                }
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 225, max: 280)
            .safeAreaInset(edge: .bottom) { SidebarStatus().padding(10) }
        } detail: {
            VStack(spacing: 0) {
                StatusBanner()
                Group {
                    switch current {
                    case .equalizer: EqualizerPage()
                    case .spatial: SpatialAudioPage()
                    case .stereo: StereoPage()
                    case .output: OutputPage()
                    case .mixer: MixerPage()
                    case .presets: PresetsPage()
                    case .device: DevicePage()
                    case .settings: SettingsPage()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .animation(.snappy(duration: 0.25), value: model.status)
            .animation(.snappy(duration: 0.25), value: model.pendingSwitch?.id)
            .navigationTitle(current.title)
            .navigationSubtitle(current.subtitle)
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                OutputDeviceMenu()
            }
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItemGroup(placement: .primaryAction) {
                Toggle(isOn: $model.bypass) {
                    Label("Bypass", systemImage: "circle.lefthalf.filled")
                }
                .help("Bypass (A/B compare): instantly hear the unprocessed signal (⌘B)")
                .disabled(!model.powerOn)
                Toggle(isOn: $model.powerOn) {
                    Label("Power", systemImage: "power")
                }
                .help(model.powerOn ? "Turn OpenEQ off: audio plays directly to the device" : "Turn OpenEQ on")
            }
        }
        .overlay(alignment: .bottom) { Toast() }
        .onAppear { model.attachUI() }
        .onDisappear { model.detachUI() }
        .onChange(of: model.requestedPage) { _, name in
            if let name, let p = Page(rawValue: name) { page = p }
            model.requestedPage = nil
        }
    }
}

/// The output picker used in the toolbar and the menu bar. Choosing a device moves the whole
/// system there (it becomes the macOS output), exactly like the Sound menu.
struct OutputDeviceMenu: View {
    @Environment(AppModel.self) private var model
    var showsName = true

    var body: some View {
        Menu {
            Toggle("Follow System Output", isOn: Binding(get: { model.followSystemDevice }, set: { model.followSystemDevice = $0 }))
            Divider()
            Picker("Output", selection: Binding(
                get: { model.activeDevice?.uid ?? "" },
                set: { uid in if let d = model.devices.first(where: { $0.uid == uid }) { model.chooseOutput(d) } })) {
                ForEach(model.devices) { d in
                    Label(d.name, systemImage: d.symbolName).tag(d.uid)
                }
            }
            .pickerStyle(.inline)
        } label: {
            if showsName {
                Label(model.activeDevice?.name ?? "No Output", systemImage: model.activeDevice?.symbolName ?? "speaker.slash")
                    .labelStyle(.titleAndIcon)
            } else {
                Label("Output", systemImage: model.activeDevice?.symbolName ?? "speaker.slash")
            }
        }
        .help("Sound output device")
        .onAppear { model.refreshDevices() }
    }
}

private struct SidebarStatus: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                StatusDot(status: model.status, paused: model.isOutputPaused)
                Text(model.isOutputPaused ? "Audio paused" : model.status.label)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
            }
            if let d = model.activeDevice, model.status == .running {
                Text(d.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Text("\(Format.sampleRate(model.sampleRate)) · 64-bit float\(model.bypass ? " · bypassed" : "")")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if model.pendingSwitch?.minimized == true {
                Button("Review…") { model.reviewPendingSwitch() }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .padding(.top, 2)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }
}

/// Explains what is wrong when the engine cannot run, or why audio is paused.
struct StatusBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let info = content {
            HStack(spacing: 14) {
                Image(systemName: info.icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .glassEffect(.regular.tint(info.color), in: .circle)
                VStack(alignment: .leading, spacing: 2) {
                    Text(info.title).font(.headline)
                    Text(info.message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                actions
            }
            .padding(14)
            .glassEffect(.regular.tint(info.color.opacity(0.12)), in: .rect(cornerRadius: 22))
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    @ViewBuilder private var actions: some View {
        HStack(spacing: 8) {
            if let p = model.pendingSwitch, p.minimized {
                Button("Review…") { model.reviewPendingSwitch() }.buttonStyle(.glass)
                Button(p.kind == .newDevice ? "Switch" : "Play on \(p.target.name)") { model.confirmPendingSwitch() }
                    .buttonStyle(.glassProminent)
            } else {
                if model.status == .permissionDenied {
                    Button("Open Privacy Settings") { NSWorkspace.shared.open(AudioCapturePermission.settingsURL) }
                        .buttonStyle(.glass)
                }
                if model.powerOn {
                    Button("Try Again") { model.start() }.buttonStyle(.glassProminent)
                } else {
                    Button("Turn On") { model.powerOn = true }.buttonStyle(.glassProminent)
                }
            }
        }
    }

    private var content: (icon: String, color: Color, title: String, message: String)? {
        if let p = model.pendingSwitch, p.minimized {
            switch p.kind {
            case .fallback(let lost, _):
                return ("speaker.slash.fill", .orange, "Audio paused", "\(lost) disconnected. Nothing plays until you choose where sound should go, or reconnect it.")
            case .newDevice:
                return ("speaker.slash.fill", .orange, "Audio paused", "\(p.target.name) was connected. Nothing plays until you choose.")
            }
        }
        switch model.status {
        case .running, .starting: return nil
        case .off: return ("power", .gray, "OpenEQ is off", "Audio is playing directly to your output device without any processing.")
        case .needsPermission: return ("lock.shield", .yellow, "Waiting for permission", "Allow OpenEQ to record system audio when macOS asks. Audio is processed locally and never leaves your Mac.")
        case .permissionDenied: return ("lock.shield.fill", .red, "System audio permission needed", "Enable OpenEQ under Privacy & Security → Screen & System Audio Recording → System Audio Recording Only, then try again.")
        case .noDevice: return ("speaker.slash", .orange, "No output device", "Connect or select an output device.")
        case .error(let m): return ("exclamationmark.triangle.fill", .orange, "Audio engine error", m)
        }
    }
}

struct Toast: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ZStack {
            if let msg = model.lastMessage {
                Text(msg)
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .task(id: msg) {
                        try? await Task.sleep(for: .seconds(3))
                        if model.lastMessage == msg { model.lastMessage = nil }
                    }
            }
        }
        .animation(.snappy(duration: 0.3), value: model.lastMessage)
    }
}
