import AppKit
import OpenEQKit
import SwiftUI

// MARK: - Form rows

/// A form row: label, slider, value readout (double-click the value to reset).
struct ParameterSlider: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 0
    var defaultValue: Double? = nil
    var format: (Double) -> String = { String(format: "%.1f", $0) }
    var help: String? = nil

    var body: some View {
        LabeledContent {
            HStack(spacing: 10) {
                if step > 0 {
                    Slider(value: $value, in: range, step: step)
                } else {
                    Slider(value: $value, in: range)
                }
                Text(format(value))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 74, alignment: .trailing)
                    .onTapGesture(count: 2) { if let d = defaultValue { value = d } }
                    .help(defaultValue != nil ? "Double-click to reset" : "")
            }
        } label: {
            Text(label).help(help ?? "")
        }
    }
}

/// A slider that moves logarithmically (frequency, Q).
func logBinding(_ value: Binding<Double>, _ range: ClosedRange<Double>) -> Binding<Double> {
    let lo = log(range.lowerBound), hi = log(range.upperBound)
    return Binding(
        get: { (log(max(range.lowerBound, min(range.upperBound, value.wrappedValue))) - lo) / (hi - lo) },
        set: { value.wrappedValue = exp(lo + $0 * (hi - lo)) }
    )
}

// MARK: - Glass chip toggle

/// A capsule toggle drawn in Liquid Glass, tinted while on.
struct GlassToggleChip: View {
    let title: String
    let systemImage: String
    @Binding var isOn: Bool
    var tint: Color = .accentColor
    /// Stretch to share the row's width with its neighbours instead of hugging the label.
    var expands = false

    var body: some View {
        Button { isOn.toggle() } label: {
            Label(title, systemImage: systemImage)
                .font(.callout.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(isOn ? Color.white : Color.primary)
                .padding(.horizontal, expands ? 8 : 12)
                .padding(.vertical, 7)
                .frame(maxWidth: expands ? .infinity : nil)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(isOn ? .regular.tint(tint).interactive() : .regular.interactive(), in: .capsule)
        .animation(.snappy(duration: 0.2), value: isOn)
    }
}

/// Lays children out left to right and wraps onto new rows, like text.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    var rowSpacing: CGFloat = 8

    private struct Row { var indices: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func rows(for width: CGFloat, _ sizes: [CGSize]) -> [Row] {
        var rows: [Row] = [Row()]
        for (i, size) in sizes.enumerated() {
            let extra = rows[rows.count - 1].indices.isEmpty ? size.width : spacing + size.width
            if !rows[rows.count - 1].indices.isEmpty, rows[rows.count - 1].width + extra > width {
                rows.append(Row())
            }
            let r = rows.count - 1
            rows[r].width += rows[r].indices.isEmpty ? size.width : spacing + size.width
            rows[r].height = max(rows[r].height, size.height)
            rows[r].indices.append(i)
        }
        return rows
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        // A zero or missing width is a minimum/ideal-size query: answer with a single row, or the
        // window would think it needs one row per item and grow absurdly tall.
        let width = proposal.width.flatMap { $0 > 0 ? $0 : nil } ?? .infinity
        let rows = rows(for: width, sizes)
        let height = rows.map(\.height).reduce(0, +) + rowSpacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        var y = bounds.minY
        for row in rows(for: bounds.width, sizes) {
            var x = bounds.minX
            for i in row.indices {
                subviews[i].place(at: CGPoint(x: x, y: y + (row.height - sizes[i].height) / 2), proposal: ProposedViewSize(sizes[i]))
                x += sizes[i].width + spacing
            }
            y += row.height + rowSpacing
        }
    }
}

/// A segmented control that always fills exactly the width it is given (equal segments), so it
/// lines up with the rows around it. The selection indicator slides between segments.
struct GlassSegmentedPicker<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [Value]
    let title: (Value) -> String
    @Namespace private var indicator

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { value in
                let selected = value == selection
                Button {
                    withAnimation(.snappy(duration: 0.25)) { selection = value }
                } label: {
                    Text(title(value))
                        .font(.callout.weight(selected ? .semibold : .regular))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background {
                            if selected {
                                Capsule().fill(Color.accentColor.gradient)
                                    .matchedGeometryEffect(id: "selection", in: indicator)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .glassEffect(.regular, in: .capsule)
    }
}

// MARK: - Vertical fader (graphic EQ)

struct VerticalFader: View {
    @Binding var value: Double
    var range: ClosedRange<Double>
    var defaultValue: Double = 0
    var tint: Color = .accentColor
    var thumbWidth: CGFloat = 30

    @State private var dragStart: Double?

    var body: some View {
        GeometryReader { geo in
            let h = geo.size.height
            let thumbH: CGFloat = 18
            let usable = h - thumbH
            let span = range.upperBound - range.lowerBound
            let frac = CGFloat((value - range.lowerBound) / span)
            let zeroFrac = CGFloat((defaultValue - range.lowerBound) / span)
            let yThumb = (1 - frac) * usable + thumbH / 2
            let yZero = (1 - zeroFrac) * usable + thumbH / 2
            let mid = geo.size.width / 2
            ZStack {
                Capsule().fill(.quaternary).frame(width: 5)
                Path { p in
                    p.move(to: CGPoint(x: mid, y: yZero))
                    p.addLine(to: CGPoint(x: mid, y: yThumb))
                }
                .stroke(tint.gradient, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                Capsule().fill(.secondary.opacity(0.5)).frame(width: 12, height: 1.5).position(x: mid, y: yZero)
                Capsule()
                    .fill(.clear)
                    .frame(width: min(thumbWidth, geo.size.width - 2), height: thumbH)
                    .overlay(Capsule().fill(tint).frame(width: min(thumbWidth, geo.size.width - 2) * 0.45, height: 2.5))
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .position(x: mid, y: yThumb)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        if dragStart == nil { dragStart = value }
                        let fine = NSEvent.modifierFlags.contains(.option) || NSEvent.modifierFlags.contains(.shift)
                        let delta = -Double(g.translation.height / max(usable, 1)) * span * (fine ? 0.2 : 1)
                        var v = (dragStart ?? value) + delta
                        v = (v * 10).rounded() / 10
                        value = min(range.upperBound, max(range.lowerBound, v))
                    }
                    .onEnded { _ in dragStart = nil }
            )
            .simultaneousGesture(TapGesture(count: 2).onEnded { value = defaultValue })
        }
    }
}

// MARK: - Rotary knob

struct Knob: View {
    @Binding var value: Double
    var range: ClosedRange<Double>
    var defaultValue: Double = 0
    var label: String
    var size: CGFloat = 76
    var bipolar = true
    var format: (Double) -> String = { Format.gain($0) }

    @State private var dragStart: Double?

    private var fraction: Double { (value - range.lowerBound) / (range.upperBound - range.lowerBound) }

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .trim(from: 0, to: 0.75)
                    .stroke(.quaternary, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    .rotationEffect(.degrees(135))
                let f = max(0, min(1, fraction))
                let from = bipolar ? min(0.375, 0.75 * f) : 0
                let to = bipolar ? max(0.375, 0.75 * f) : 0.75 * f
                Circle()
                    .trim(from: from, to: to)
                    .stroke(Color.accentColor.gradient, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    .rotationEffect(.degrees(135))
                Circle()
                    .fill(.clear)
                    .padding(size * 0.14)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .padding(size * 0.14)
                Capsule()
                    .fill(Color.primary.opacity(0.75))
                    .frame(width: 3, height: size * 0.13)
                    .offset(y: -size * 0.22)
                    .rotationEffect(.degrees(-135 + 270 * f))
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        if dragStart == nil { dragStart = value }
                        let fine = NSEvent.modifierFlags.contains(.option) || NSEvent.modifierFlags.contains(.shift)
                        let span = range.upperBound - range.lowerBound
                        let delta = Double(-g.translation.height + g.translation.width) / 180 * span * (fine ? 0.2 : 1)
                        var v = (dragStart ?? value) + delta
                        v = (v * 10).rounded() / 10
                        value = min(range.upperBound, max(range.lowerBound, v))
                    }
                    .onEnded { _ in dragStart = nil }
            )
            .simultaneousGesture(TapGesture(count: 2).onEnded { value = defaultValue })
            .help("Drag to adjust, ⌥ for fine control, double-click to reset")
            Text(label).font(.subheadline.weight(.medium))
            Text(format(value)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

// MARK: - Meters (read only LiveData, so nothing else re-renders at 30 fps)

struct LevelMeter: View {
    var db: Float
    var minDB: Float = -60
    var maxDB: Float = 6
    var vertical = true

    var body: some View {
        Canvas { ctx, size in
            let len = vertical ? size.height : size.width
            let thick = vertical ? size.width : size.height
            let frac = CGFloat(max(0, min(1, (db - minDB) / (maxDB - minDB))))
            let zero = CGFloat((0 - minDB) / (maxDB - minDB))
            let track = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: thick / 2)
            ctx.fill(track, with: .color(.primary.opacity(0.08)))
            let filled = len * frac
            let rect = vertical ? CGRect(x: 0, y: size.height - filled, width: size.width, height: filled)
                                : CGRect(x: 0, y: 0, width: filled, height: size.height)
            ctx.clip(to: track)
            let gradient = Gradient(stops: [
                .init(color: .green, location: 0),
                .init(color: .green, location: zero * 0.85),
                .init(color: .yellow, location: zero * 0.97),
                .init(color: .red, location: zero),
                .init(color: .red, location: 1),
            ])
            ctx.fill(Path(rect), with: .linearGradient(gradient,
                                                     startPoint: vertical ? CGPoint(x: 0, y: size.height) : .zero,
                                                     endPoint: vertical ? .zero : CGPoint(x: size.width, y: 0)))
        }
    }
}

struct LiveMeters: View {
    @Environment(AppModel.self) private var model
    var height: CGFloat = 200

    var body: some View {
        let m = model.live.meters
        HStack(alignment: .bottom, spacing: 12) {
            pair("IN", m.input)
            pair("OUT", m.output)
            VStack(spacing: 6) {
                GeometryReader { geo in
                    let frac = CGFloat(min(1, -m.reduction / 12))
                    ZStack(alignment: .top) {
                        Capsule().fill(.primary.opacity(0.08))
                        Capsule().fill(.orange).frame(height: max(0, geo.size.height * frac))
                    }
                }
                .frame(width: 6)
                Text("GR").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).fixedSize()
            }
            .help(String(format: "Limiter gain reduction: %.1f dB", m.reduction))
        }
        .frame(height: height)
    }

    private func pair(_ label: String, _ v: (Float, Float)) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 3) {
                LevelMeter(db: v.0).frame(width: 6)
                LevelMeter(db: v.1).frame(width: 6)
            }
            Text(label).font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).fixedSize()
        }
        .help(String(format: "%@ peak  L %.1f dB  R %.1f dB", label, v.0, v.1))
    }
}

/// Horizontal output meter for compact places (menu bar, forms).
struct CompactOutputMeter: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let m = model.live.meters
        VStack(spacing: 3) {
            LevelMeter(db: m.output.0, vertical: false).frame(height: 4)
            LevelMeter(db: m.output.1, vertical: false).frame(height: 4)
        }
    }
}

struct DSPLoadLabel: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let load = model.live.meters.load
        Text(load > 0 ? String(format: "DSP %.1f%%", load * 100) : " ")
            .font(.system(size: 9)).monospacedDigit().foregroundStyle(.secondary)
    }
}

struct ClippingWarning: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        if model.live.meters.clipping {
            Label("Clipping — turn the limiter on or lower the boost", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        }
    }
}

// MARK: - Number entry

struct NumberField: View {
    let value: Double
    let format: (Double) -> String
    let parse: (String) -> Double?
    let commit: (Double) -> Void
    var width: CGFloat = 80

    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField("", text: $text)
            .textFieldStyle(.plain)
            .multilineTextAlignment(.trailing)
            .monospacedDigit()
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(width: width)
            .background(.quaternary.opacity(0.6), in: Capsule())
            .focused($focused)
            .onAppear { text = format(value) }
            .onChange(of: value) { _, v in if !focused { text = format(v) } }
            .onChange(of: focused) { _, f in if !f { submit() } }
            .onSubmit { submit() }
    }

    private func submit() {
        if let v = parse(text) { commit(v) }
        text = format(value)
    }

    static func parseFrequency(_ s: String) -> Double? {
        var t = s.lowercased().replacingOccurrences(of: "hz", with: "").replacingOccurrences(of: " ", with: "").replacingOccurrences(of: ",", with: ".")
        var mult = 1.0
        if t.hasSuffix("k") { mult = 1000; t.removeLast() }
        return Double(t).map { $0 * mult }
    }

    static func parsePlain(_ s: String) -> Double? {
        Double(s.lowercased().replacingOccurrences(of: "db", with: "").replacingOccurrences(of: " ", with: "").replacingOccurrences(of: ",", with: ".").replacingOccurrences(of: "+", with: ""))
    }
}

let bandPalette: [Color] = [
    Color(red: 0.36, green: 0.62, blue: 1.0), Color(red: 1.0, green: 0.55, blue: 0.26), Color(red: 0.40, green: 0.85, blue: 0.55),
    Color(red: 0.93, green: 0.40, blue: 0.62), Color(red: 0.75, green: 0.55, blue: 1.0), Color(red: 1.0, green: 0.82, blue: 0.30),
    Color(red: 0.30, green: 0.85, blue: 0.90), Color(red: 1.0, green: 0.42, blue: 0.40),
]

func bandColor(_ index: Int) -> Color { bandPalette[index % bandPalette.count] }

struct StatusDot: View {
    let status: EngineStatus
    var paused = false
    var body: some View {
        Circle().fill(color.gradient).frame(width: 8, height: 8)
    }
    private var color: Color {
        if paused { return .orange }
        switch status {
        case .running: return .green
        case .starting, .needsPermission: return .yellow
        case .off: return .gray
        default: return .red
        }
    }
}
