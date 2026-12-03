import AppKit
import OpenEQKit
import SwiftUI
import UniformTypeIdentifiers

/// Small response curves for preset cards, cached by EQ contents.
@MainActor
enum PresetCurves {
    static let freqs = EQMath.logFrequencies(count: 64, from: 20, to: 20000)
    private static var cache: [EQSnapshot: [Double]] = [:]

    static func curve(_ eq: EQSnapshot) -> [Double] {
        if let c = cache[eq] { return c }
        let bands = EQMath.bands(for: eq, sampleRate: 48000, design: .matched)
        let r = EQMath.response(of: bands, freqs: freqs, sampleRate: 48000, design: .matched)
        if cache.count > 256 { cache.removeAll() }
        cache[eq] = r
        return r
    }
}

private struct MiniCurve: View {
    let values: [Double]
    let color: Color

    var body: some View {
        Canvas { ctx, size in
            let range = max(6, min(18, (values.map(abs).max() ?? 0) * 1.25))
            let mid = size.height / 2
            var zero = Path()
            zero.move(to: CGPoint(x: 0, y: mid))
            zero.addLine(to: CGPoint(x: size.width, y: mid))
            ctx.stroke(zero, with: .color(.primary.opacity(0.12)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            guard values.count > 1 else { return }
            var line = Path()
            for (i, v) in values.enumerated() {
                let p = CGPoint(x: size.width * CGFloat(i) / CGFloat(values.count - 1),
                                y: mid - CGFloat(v / range) * (size.height / 2 - 3))
                i == 0 ? line.move(to: p) : line.addLine(to: p)
            }
            var fill = line
            fill.addLine(to: CGPoint(x: size.width, y: mid))
            fill.addLine(to: CGPoint(x: 0, y: mid))
            fill.closeSubpath()
            ctx.fill(fill, with: .color(color.opacity(0.18)))
            ctx.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        }
    }
}

private struct PresetCard: View {
    @Environment(AppModel.self) private var model
    let preset: Preset
    var onRename: (() -> Void)? = nil
    var onExport: (() -> Void)? = nil

    var body: some View {
        let selected = model.currentPresetID == preset.id
        Button { model.apply(preset) } label: {
            VStack(alignment: .leading, spacing: 8) {
                MiniCurve(values: PresetCurves.curve(preset.eq), color: selected ? .white : .accentColor)
                    .frame(height: 44)
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(preset.name).font(.callout.weight(.semibold)).lineLimit(1)
                        Text(selected && model.presetIsModified ? "Edited" : preset.eq.mode.label)
                            .font(.caption).lineLimit(1)
                            .foregroundStyle(selected ? .white.opacity(0.8) : .secondary)
                    }
                    Spacer(minLength: 0)
                    if selected { Image(systemName: "checkmark.circle.fill") }
                }
            }
            .foregroundStyle(selected ? .white : .primary)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(.plain)
        .glassEffect(selected ? .regular.tint(.accentColor).interactive() : .regular.interactive(), in: .rect(cornerRadius: 18))
        .contextMenu {
            Button("Load") { model.apply(preset) }
            if !preset.isBuiltIn {
                if let onRename { Button("Rename…", action: onRename) }
                if let onExport { Button("Export…", action: onExport) }
                Divider()
                Button("Delete", role: .destructive) { model.deletePreset(preset.id) }
            }
        }
    }
}

struct PresetsPage: View {
    @Environment(AppModel.self) private var model
    @State private var renaming: Preset?
    @State private var renameText = ""
    @State private var pasteText = ""
    @State private var showPaste = false

    private let columns = [GridItem(.adaptive(minimum: 158, maximum: 220), spacing: 12)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                section("My Presets", systemImage: "star") {
                    HStack(spacing: 8) {
                        Button { importFile() } label: { Label("Import…", systemImage: "square.and.arrow.down") }
                        Button { showPaste = true } label: { Label("Paste…", systemImage: "doc.on.clipboard") }
                        Button { export(model.userPresets) } label: { Label("Export All…", systemImage: "square.and.arrow.up") }
                            .disabled(model.userPresets.isEmpty)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }
                if model.userPresets.isEmpty {
                    Text("Save a preset from the Equalizer page, import an OpenEQ (.json) or Equalizer APO / AutoEQ (.txt) file, or pick a headphone below.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    GlassEffectContainer(spacing: 12) {
                        LazyVGrid(columns: columns, spacing: 12) {
                            ForEach(model.userPresets) { p in
                                PresetCard(preset: p,
                                           onRename: { renameText = p.name; renaming = p },
                                           onExport: { export([p]) })
                            }
                        }
                    }
                }

                AutoEQBrowser()

                section("Built-in", systemImage: "music.note.list") { EmptyView() }
                GlassEffectContainer(spacing: 12) {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(BuiltInPresets.all) { PresetCard(preset: $0) }
                    }
                }

                section("Export Current EQ", systemImage: "square.and.arrow.up") { EmptyView() }
                HStack(spacing: 10) {
                    Text("Saves the active curve (any mode) as Equalizer APO text for Equalizer APO, Peace, Wavelet, CamillaDSP and others.")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(model.exportText(), forType: .string)
                        model.lastMessage = "Copied Equalizer APO text"
                    }
                    Button("Save ParametricEQ.txt…") { exportAPO() }
                }
                .buttonStyle(.glass)
            }
            .padding(20)
        }
        .sheet(isPresented: $showPaste) { pasteSheet }
        .sheet(item: $renaming) { p in
            VStack(alignment: .leading, spacing: 12) {
                Text("Rename Preset").font(.headline)
                TextField("Name", text: $renameText).frame(width: 260)
                    .onSubmit { model.renamePreset(p.id, to: renameText); renaming = nil }
                HStack {
                    Spacer()
                    Button("Cancel") { renaming = nil }.buttonStyle(.glass)
                    Button("Rename") { model.renamePreset(p.id, to: renameText); renaming = nil }
                        .buttonStyle(.glassProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
        }
    }

    private func section<Trailing: View>(_ title: String, systemImage: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack {
            Label(title, systemImage: systemImage).font(.title3.weight(.semibold))
            Spacer()
            trailing()
        }
    }

    private var pasteSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Paste Equalizer APO / AutoEQ Text").font(.headline)
            TextEditor(text: $pasteText)
                .font(.system(.body, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
                .frame(width: 540, height: 280)
            HStack {
                Spacer()
                Button("Cancel") { showPaste = false }.buttonStyle(.glass)
                Button("Load") {
                    do {
                        let doc = try EqualizerAPO.parse(pasteText)
                        model.applyAPO(doc, name: "Pasted EQ", saveAsPreset: true)
                        showPaste = false
                    } catch { model.lastMessage = error.localizedDescription }
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
    }

    private func importFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json, .plainText, .text]
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { panel.urls.forEach { model.importFile($0) } }
    }

    private func export(_ presets: [Preset]) {
        guard let data = model.exportPresetsJSON(presets) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = presets.count == 1 ? "\(presets[0].name).json" : "OpenEQ Presets.json"
        if panel.runModal() == .OK, let url = panel.url { try? data.write(to: url) }
    }

    private func exportAPO() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "\(model.currentPreset?.name ?? "OpenEQ") ParametricEQ.txt"
        if panel.runModal() == .OK, let url = panel.url { try? model.exportText().write(to: url, atomically: true, encoding: .utf8) }
    }
}

private struct AutoEQBrowser: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""

    private var results: [AutoEQEntry] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return [] }
        let words = q.split(separator: " ")
        return model.autoEQEntries.filter { e in
            let hay = (e.name + " " + e.source).lowercased()
            return words.allSatisfy { hay.contains($0) }
        }
        .prefix(80).map { $0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("AutoEQ Headphone Correction", systemImage: "headphones").font(.title3.weight(.semibold))
                Spacer()
                if model.autoEQLoading { ProgressView().controlSize(.small) }
            }
            Text("Flatten your headphones to a neutral target using measurements of \(model.autoEQEntries.isEmpty ? "thousands of" : "\(model.autoEQEntries.count)") headphones and IEMs from the open AutoEQ project.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search headphones, e.g. HD 600, AirPods Pro", text: $query)
                    .textFieldStyle(.plain)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .glassEffect(.regular.interactive(), in: .capsule)
            if let err = model.autoEQError {
                HStack {
                    Text(err).font(.caption).foregroundStyle(.red)
                    Button("Retry") { model.loadAutoEQIndex(force: true) }.buttonStyle(.glass).controlSize(.small)
                }
            }
            if !query.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(results) { e in
                            HStack {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(e.name).lineLimit(1)
                                    Text(e.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Button("Apply") { model.applyAutoEQ(e) }
                                    .buttonStyle(.glass)
                                    .controlSize(.small)
                                    .disabled(model.autoEQLoading)
                            }
                            .padding(.vertical, 6)
                            .padding(.horizontal, 4)
                            Divider()
                        }
                        if results.isEmpty && !model.autoEQEntries.isEmpty {
                            Text("No matches").foregroundStyle(.secondary).padding(.vertical, 10)
                        }
                    }
                }
                .frame(height: 240)
            }
        }
        .padding(16)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .onAppear { if model.autoEQEntries.isEmpty { model.loadAutoEQIndex() } }
    }
}

struct SettingsPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Toggle("Launch OpenEQ at login", isOn: Binding(get: { model.launchAtLogin }, set: { model.launchAtLogin = $0 }))
                Toggle("Show in Dock", isOn: $model.showInDock)
                DetailToggle(title: "Remember a separate EQ for each output device",
                             detail: "Switching between e.g. headphones and speakers restores the curve you last used on each.",
                             isOn: $model.perDeviceProfiles)
            } header: {
                SectionTitle("General", systemImage: "gearshape")
            }

            Section {
                Picker("Filter design", selection: $model.design) {
                    ForEach(FilterDesign.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.radioGroup)
                Text("Analog-matched filters reproduce the textbook analog response right up to 20 kHz at any sample rate. Bilinear filters squeeze treble bands towards Nyquist (\"cramping\") but are identical to Equalizer APO, which some AutoEQ users prefer for an exact match.")
                    .font(.callout).foregroundStyle(.secondary)
            } header: {
                SectionTitle("Filter Design", systemImage: "function")
            }

            Section {
                LabeledContent {
                    Button("Open Privacy Settings") { NSWorkspace.shared.open(AudioCapturePermission.settingsURL) }
                        .buttonStyle(.glass)
                } label: {
                    Text("System Audio Recording")
                    Text("Needed to read the audio that apps play. Audio never leaves your Mac.")
                }
            } header: {
                SectionTitle("Permissions", systemImage: "lock.shield")
            }

            Section {
                Text("OpenEQ is free, open-source software (MIT License). System audio is captured with Core Audio process taps: no kernel extension, no virtual audio driver, no admin password. All processing runs in 64-bit floating point inside a lock-free real-time engine.")
                Text("Credits: filter design after M. Vicanek, “Matched Second Order Digital Filters” and R. Bristow-Johnson's Audio EQ Cookbook · crossfeed after B. Bauer / BS2B · accurate graphic EQ after Välimäki & Liski · headphone profiles from the AutoEQ project by J. Pasanen.")
                    .font(.callout).foregroundStyle(.secondary)
            } header: {
                SectionTitle("About OpenEQ", systemImage: "info.circle")
            }
        }
        .formStyle(.grouped)
    }
}
