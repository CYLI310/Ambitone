import OpenEQKit
import SwiftUI
import UniformTypeIdentifiers

struct EqualizerPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 16) {
            HStack(spacing: 12) {
                GlassSegmentedPicker(selection: $model.eq.mode, options: EQMode.allCases, title: \.label)
                    .frame(maxWidth: 420)
                    .help(model.eq.mode.detail)
                Spacer(minLength: 0)
                PresetMenu()
            }

            HStack(alignment: .top, spacing: 14) {
                ResponseGraph(interactive: true)
                    .overlay(alignment: .top) {
                        // Floating glass controls over the graph; they share one row so they
                        // shrink together instead of overlapping in a narrow window.
                        HStack(alignment: .top, spacing: 8) {
                            PreampControl()
                            Spacer(minLength: 0)
                            GraphControls()
                        }
                        .padding(10)
                    }
                MetersColumn()
            }
            .frame(minHeight: 230, maxHeight: .infinity)

            Group {
                switch model.eq.mode {
                case .basic: BasicEQView()
                case .graphic10: GraphicEQView(ten: true)
                case .graphic31: GraphicEQView(ten: false)
                case .parametric: ParametricEditor()
                }
            }
            .transition(.opacity)
        }
        .padding(20)
        .animation(.snappy(duration: 0.25), value: model.eq.mode)
    }
}

/// Plain content surface for the editors (glass is reserved for the controls on top of it).
struct EditorPanel<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(18)
            .frame(maxWidth: .infinity)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

private struct MetersColumn: View {
    var body: some View {
        VStack(spacing: 8) {
            LiveMeters(height: 180)
            DSPLoadLabel()
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 12)
        .frame(maxHeight: .infinity)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
    }
}

private struct GraphControls: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        GlassEffectContainer(spacing: 6) {
            HStack(spacing: 6) {
                Menu {
                    Picker("Analyzer", selection: $model.analyzerMode) {
                        ForEach(AnalyzerMode.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Label(model.analyzerMode == .off ? "Analyzer" : model.analyzerMode.label, systemImage: "waveform.path.ecg")
                }
                .help("Spectrum analyzer")
                Menu {
                    Picker("Range", selection: $model.graphRange) {
                        Text("±6 dB").tag(6.0)
                        Text("±12 dB").tag(12.0)
                        Text("±24 dB").tag(24.0)
                    }
                    .pickerStyle(.inline)
                } label: {
                    Text("±\(Int(model.graphRange)) dB").monospacedDigit()
                }
                .help("Vertical range")
                Menu {
                    if model.eq.mode != .parametric {
                        Button("Edit as Parametric", systemImage: "slider.horizontal.3") { model.convertToParametric() }
                    }
                    Button("Reset \(model.eq.mode.label) EQ", systemImage: "arrow.counterclockwise") { model.resetCurrentEQ() }
                } label: {
                    Image(systemName: "ellipsis")
                }
            }
            .menuStyle(.button)
            .buttonStyle(.glass)
            .controlSize(.large)
            .fixedSize()
        }
    }
}

struct PreampControl: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 8) {
            Text("Preamp").foregroundStyle(.secondary).fixedSize()
            if model.eq.autoPreamp {
                Text(String(format: "%.1f dB", model.appliedPreamp)).monospacedDigit().fixedSize()
            } else {
                Slider(value: $model.eq.preamp, in: -24...12)
                    .controlSize(.small)
                    .frame(minWidth: 60, maxWidth: 110)
                Text(String(format: "%+.1f dB", model.eq.preamp)).monospacedDigit().fixedSize()
                    .frame(minWidth: 54, alignment: .trailing)
                    .onTapGesture(count: 2) { model.eq.preamp = 0 }
                    .help("Double-click to reset")
            }
            Toggle("Auto", isOn: $model.eq.autoPreamp)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .fixedSize()
                .help("Automatically lowers the level by the largest boost so the EQ can never clip")
        }
        .font(.callout)
        .lineLimit(1)
        .padding(.horizontal, 14)
        .frame(height: 32)
        .glassEffect(.regular, in: .capsule)
    }
}

// MARK: - Basic

struct BasicEQView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        EditorPanel {
            VStack(spacing: 10) {
                HStack(spacing: 70) {
                    Knob(value: $model.eq.basic.bass, range: -12...12, label: "Bass", size: 104)
                    Knob(value: $model.eq.basic.mids, range: -12...12, label: "Mids", size: 104)
                    Knob(value: $model.eq.basic.treble, range: -12...12, label: "Treble", size: 104)
                }
                Text("Bass: low shelf at 105 Hz · Mids: wide bell at 1.1 kHz · Treble: high shelf at 7 kHz")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Graphic

struct GraphicEQView: View {
    @Environment(AppModel.self) private var model
    let ten: Bool

    var body: some View {
        let labels = ten ? GraphicEQ.labels10 : GraphicEQ.labels31
        let values = ten ? model.eq.graphic10 : model.eq.graphic31
        let range = max(12, model.graphRange)
        EditorPanel {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: ten ? 14 : 3) {
                    VStack {
                        Text("+\(Int(range))")
                        Spacer()
                        Text("0")
                        Spacer()
                        Text("-\(Int(range))")
                    }
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .frame(height: 170)
                    .padding(.top, 20)
                    ForEach(labels.indices, id: \.self) { i in
                        VStack(spacing: 5) {
                            Text(String(format: "%.1f", values[i]))
                                .font(.system(size: ten ? 10 : 8.5))
                                .monospacedDigit()
                                .foregroundStyle(values[i] == 0 ? .secondary : .primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                            VerticalFader(value: binding(i), range: -range...range, thumbWidth: ten ? 34 : 20)
                                .frame(height: 170)
                            Text(labels[i])
                                .font(.system(size: ten ? 10 : 8.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                Text("Interaction-compensated: the response passes through the fader positions. Double-click a fader to reset it, hold ⌥ for fine control.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func binding(_ i: Int) -> Binding<Double> {
        Binding(
            get: { ten ? model.eq.graphic10[i] : model.eq.graphic31[i] },
            set: { v in if ten { model.eq.graphic10[i] = v } else { model.eq.graphic31[i] = v } }
        )
    }
}

// MARK: - Parametric

struct ParametricEditor: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        EditorPanel {
            VStack(alignment: .leading, spacing: 14) {
                BandStrip()
                if let id = model.selectedBandID, let i = model.eq.parametric.firstIndex(where: { $0.id == id }) {
                    BandInspector(band: model.eq.parametric[i], index: i)
                        .id(id)
                } else {
                    HStack(spacing: 8) {
                        Image(systemName: "hand.tap").foregroundStyle(.secondary)
                        Text("Select a band to edit it, drag the dots on the graph, or double-click the graph to add a band.")
                            .foregroundStyle(.secondary)
                    }
                    .font(.callout)
                    .frame(maxWidth: .infinity, minHeight: 120)
                }
            }
        }
    }
}

private struct BandStrip: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        // Chips wrap onto more rows as bands are added; past three rows the strip scrolls.
        ScrollView(.vertical) {
            chips
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollIndicators(.automatic)
        .frame(height: min(max(contentHeight, 1), 3 * 34 + 2 * 8 + 4))
    }

    @State private var contentHeight: CGFloat = 38

    private var chips: some View {
        GlassEffectContainer(spacing: 8) {
            FlowLayout(spacing: 8, rowSpacing: 8) {
                ForEach(Array(model.eq.parametric.enumerated()), id: \.element.id) { i, band in
                    chip(band, index: i)
                }
                Button { model.addBand() } label: { Label("Add Band", systemImage: "plus").padding(.vertical, 1) }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                    .disabled(model.eq.parametric.count >= 64)
                    .help("\(model.eq.parametric.count) of 64 bands")
            }
            .padding(.vertical, 2)
        }
    }

    private func chip(_ band: EQBand, index: Int) -> some View {
        let selected = model.selectedBandID == band.id
        let color = bandColor(index)
        return Button {
            model.selectedBandID = selected ? nil : band.id
        } label: {
            HStack(spacing: 6) {
                Circle().fill(band.enabled ? color : .gray).frame(width: 8, height: 8)
                Text(chipText(band, index: index)).monospacedDigit()
            }
            .font(.callout.weight(selected ? .semibold : .regular))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(selected ? .regular.tint(color.opacity(0.55)).interactive() : .regular.interactive(), in: .capsule)
        .opacity(band.enabled ? 1 : 0.55)
        .contextMenu {
            Toggle("Enabled", isOn: Binding(get: { band.enabled }, set: { v in model.updateBand(band.id) { $0.enabled = v } }))
            Button("Delete Band", role: .destructive) { model.removeBand(band.id) }
        }
    }

    private func chipText(_ band: EQBand, index: Int) -> String {
        let f = Format.shortFrequency(band.frequency)
        if band.type.hasGain { return "\(index + 1)  \(f)  \(String(format: "%+.1f", band.gain))" }
        return "\(index + 1)  \(band.type.name) \(f)"
    }
}

private struct BandInspector: View {
    @Environment(AppModel.self) private var model
    let band: EQBand
    let index: Int

    var body: some View {
        HStack(alignment: .top, spacing: 22) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("\(index + 1)")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 24, height: 24)
                        .background(bandColor(index).gradient, in: Circle())
                    Text("Band \(index + 1)").font(.headline)
                    Spacer()
                    Toggle("On", isOn: bind(\.enabled)).toggleStyle(.switch).controlSize(.small).labelsHidden()
                }
                Picker("Type", selection: bind(\.type)) {
                    ForEach(FilterType.allCases) { Label($0.name, systemImage: $0.symbol).tag($0) }
                }
                .labelsHidden()
                Picker("Channel", selection: bind(\.channel)) {
                    ForEach(ChannelTarget.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Button(role: .destructive) { model.removeBand(band.id) } label: {
                    Label("Delete Band", systemImage: "trash")
                }
                .buttonStyle(.glass)
            }
            .frame(width: 190)

            VStack(spacing: 12) {
                row("Frequency") {
                    Slider(value: logBinding(bind(\.frequency), 20...20000), in: 0...1)
                    NumberField(value: band.frequency, format: { Format.frequency($0) }, parse: NumberField.parseFrequency,
                                commit: { v in model.updateBand(band.id) { $0.frequency = v } }, width: 96)
                }
                if band.type.hasGain {
                    row("Gain") {
                        Slider(value: bind(\.gain), in: -24...24)
                        NumberField(value: band.gain, format: { String(format: "%+.1f dB", $0) }, parse: NumberField.parsePlain,
                                    commit: { v in model.updateBand(band.id) { $0.gain = v } }, width: 96)
                    }
                }
                if band.type.hasOrder {
                    row("Slope") {
                        Picker("Slope", selection: bind(\.order)) {
                            ForEach(1...8, id: \.self) { Text("\($0 * 6) dB/oct").tag($0) }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 160)
                        Spacer()
                    }
                    if band.order == 2 { qRow }
                } else {
                    qRow
                }
            }
        }
    }

    private var qRow: some View {
        row("Q") {
            Slider(value: logBinding(bind(\.q), 0.1...20), in: 0...1)
            NumberField(value: band.q, format: { String(format: "%.2f", $0) },
                        parse: { NumberField.parsePlain($0.lowercased().replacingOccurrences(of: "q", with: "")) },
                        commit: { v in model.updateBand(band.id) { $0.q = v } }, width: 96)
        }
    }

    private func row<C: View>(_ label: String, @ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: 12) {
            Text(label).foregroundStyle(.secondary).frame(width: 72, alignment: .leading)
            content()
        }
    }

    private func bind<T>(_ key: WritableKeyPath<EQBand, T>) -> Binding<T> {
        Binding(get: { band[keyPath: key] }, set: { v in model.updateBand(band.id) { $0[keyPath: key] = v } })
    }
}

// MARK: - Preset menu

struct PresetMenu: View {
    @Environment(AppModel.self) private var model
    @State private var savingName = ""
    @State private var showSave = false

    var body: some View {
        HStack(spacing: 8) {
            Menu {
                Section("Built-in") {
                    ForEach(BuiltInPresets.all) { p in Button(p.name) { model.apply(p) } }
                }
                if !model.userPresets.isEmpty {
                    Section("My Presets") {
                        ForEach(model.userPresets) { p in Button(p.name) { model.apply(p) } }
                    }
                }
            } label: {
                Label(model.presetTitle, systemImage: "music.note.list")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: 280)
            .help(model.presetTitle)
            Menu {
                Button("Save as New Preset…") {
                    savingName = model.currentPreset?.isBuiltIn == false ? model.currentPreset!.name : ""
                    showSave = true
                }
                if let p = model.currentPreset, !p.isBuiltIn {
                    Button("Update “\(p.name)”") { model.updateCurrentPreset() }.disabled(!model.presetIsModified)
                }
            } label: {
                Image(systemName: "square.and.arrow.down")
            }
            .fixedSize()
            .help("Save preset")
        }
        .menuStyle(.button)
        .buttonStyle(.glass)
        .controlSize(.large)
        .popover(isPresented: $showSave) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Save Preset").font(.headline)
                TextField("Preset name", text: $savingName).frame(width: 240).onSubmit(save)
                HStack {
                    Spacer()
                    Button("Cancel") { showSave = false }.buttonStyle(.glass)
                    Button("Save", action: save)
                        .buttonStyle(.glassProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(savingName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(18)
        }
    }

    private func save() {
        model.saveCurrentAsPreset(named: savingName)
        showSave = false
    }
}
