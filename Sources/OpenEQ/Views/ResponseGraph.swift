import AppKit
import OpenEQKit
import SwiftUI

struct GraphScale {
    let size: CGSize
    let dbRange: Double
    static let fMin = 20.0
    static let fMax = 20000.0
    static let analyzerTop: Float = 6
    static let analyzerBottom: Float = -96

    func x(_ f: Double) -> CGFloat { CGFloat(log(f / Self.fMin) / log(Self.fMax / Self.fMin)) * size.width }
    func freq(_ x: CGFloat) -> Double { Self.fMin * pow(Self.fMax / Self.fMin, Double(x / max(size.width, 1))) }
    func y(_ db: Double) -> CGFloat { size.height / 2 - CGFloat(db / dbRange) * (size.height / 2 - 6) }
    func db(_ y: CGFloat) -> Double { Double((size.height / 2 - y) / (size.height / 2 - 6)) * dbRange }
    func ya(_ db: Float) -> CGFloat {
        let f = (db - Self.analyzerBottom) / (Self.analyzerTop - Self.analyzerBottom)
        return size.height * (1 - CGFloat(max(0, min(1, f))))
    }
}

/// Frequency response display: grid, live spectrum, per-band curves, total curve and (in
/// parametric mode) draggable band handles.
struct ResponseGraph: View {
    @Environment(AppModel.self) private var model
    var interactive = false
    var showLabels = true
    var cornerRadius: CGFloat = 22

    var body: some View {
        GeometryReader { geo in
            let scale = GraphScale(size: geo.size, dbRange: model.graphRange)
            ZStack {
                GridLayer(scale: scale, showLabels: showLabels)
                AnalyzerLayer(scale: scale)
                CurveLayer(scale: scale)
                if interactive && model.eq.mode == .parametric {
                    NodesLayer(scale: scale)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                SpatialTapGesture(count: 2).onEnded { tap in
                    guard interactive, model.eq.mode == .parametric else { return }
                    let g = (scale.db(tap.location.y) * 2).rounded() / 2
                    model.addBand(at: scale.freq(tap.location.x).rounded(), gain: max(-24, min(24, g)))
                }
            )
            .simultaneousGesture(TapGesture(count: 1).onEnded { if interactive { model.selectedBandID = nil } })
        }
        .background {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(.background.secondary)
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(LinearGradient(colors: [Color.accentColor.opacity(0.06), .clear], startPoint: .top, endPoint: .bottom))
                )
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).strokeBorder(.primary.opacity(0.06)))
    }
}

private struct GridLayer: View {
    let scale: GraphScale
    let showLabels: Bool

    var body: some View {
        Canvas { ctx, size in
            let grid = Color.primary.opacity(0.07)
            let major = Color.primary.opacity(0.13)
            for f in [20.0, 30, 40, 50, 60, 70, 80, 90, 100, 200, 300, 400, 500, 600, 700, 800, 900, 1000, 2000, 3000, 4000, 5000, 6000, 7000, 8000, 9000, 10000, 20000] {
                let x = scale.x(f)
                var p = Path(); p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: size.height))
                let isMajor = [100.0, 1000, 10000].contains(f)
                ctx.stroke(p, with: .color(isMajor ? major : grid), lineWidth: 1)
            }
            let step: Double = scale.dbRange <= 6 ? 1 : (scale.dbRange <= 12 ? 3 : 6)
            var d = -scale.dbRange
            while d <= scale.dbRange + 0.001 {
                let y = scale.y(d)
                var p = Path(); p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: size.width, y: y))
                ctx.stroke(p, with: .color(d == 0 ? major.opacity(1.6) : grid), lineWidth: 1)
                if showLabels && d != scale.dbRange && d != -scale.dbRange && y > 52 {   // top strip holds the glass controls
                    ctx.draw(Text(d > 0 ? "+\(Int(d))" : "\(Int(d))").font(.system(size: 9)).foregroundStyle(.secondary),
                             at: CGPoint(x: 6, y: y - 7), anchor: .leading)
                }
                d += step
            }
            if showLabels {
                for (f, label) in [(50.0, "50"), (100, "100"), (200, "200"), (500, "500"), (1000, "1k"), (2000, "2k"), (5000, "5k"), (10000, "10k")] {
                    ctx.draw(Text(label).font(.system(size: 9)).foregroundStyle(.secondary),
                             at: CGPoint(x: scale.x(f) + 3, y: size.height - 8), anchor: .leading)
                }
            }
        }
    }
}

private struct AnalyzerLayer: View {
    @Environment(AppModel.self) private var model
    let scale: GraphScale

    var body: some View {
        Canvas { ctx, size in
            let freqs = model.spectrumOut.displayFrequencies
            func area(_ data: [Float]) -> Path? {
                guard data.count == freqs.count, data.count > 1 else { return nil }
                var p = Path()
                p.move(to: CGPoint(x: scale.x(freqs[0]), y: size.height))
                for (i, f) in freqs.enumerated() { p.addLine(to: CGPoint(x: scale.x(f), y: scale.ya(data[i]))) }
                p.addLine(to: CGPoint(x: scale.x(freqs[freqs.count - 1]), y: size.height))
                p.closeSubpath()
                return p
            }
            let mode = model.analyzerMode
            if mode == .input || mode == .both, let p = area(model.live.spectrumInput) {
                ctx.fill(p, with: .color(Color.primary.opacity(0.10)))
            }
            if mode == .output || mode == .both, let p = area(model.live.spectrumOutput) {
                ctx.fill(p, with: .linearGradient(Gradient(colors: [Color.accentColor.opacity(0.32), Color.accentColor.opacity(0.06)]),
                                                  startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
            }
        }
        .allowsHitTesting(false)
    }
}

private struct CurveLayer: View {
    @Environment(AppModel.self) private var model
    let scale: GraphScale

    var body: some View {
        Canvas { ctx, size in
            let freqs = model.graphFrequencies
            func path(_ data: [Double]) -> Path {
                var p = Path()
                for (i, f) in freqs.enumerated() where i < data.count {
                    let pt = CGPoint(x: scale.x(f), y: scale.y(max(-scale.dbRange * 1.5, min(scale.dbRange * 1.5, data[i]))))
                    i == 0 ? p.move(to: pt) : p.addLine(to: pt)
                }
                return p
            }
            // individual bands (parametric)
            if model.eq.mode == .parametric {
                for (i, band) in model.eq.parametric.enumerated() {
                    guard let curve = model.bandCurves[band.id] else { continue }
                    let color = bandColor(i)
                    let selected = band.id == model.selectedBandID
                    var fill = path(curve)
                    fill.addLine(to: CGPoint(x: scale.x(freqs.last!), y: scale.y(0)))
                    fill.addLine(to: CGPoint(x: scale.x(freqs.first!), y: scale.y(0)))
                    fill.closeSubpath()
                    if band.enabled {
                        ctx.fill(fill, with: .color(color.opacity(selected ? 0.22 : 0.07)))
                        ctx.stroke(path(curve), with: .color(color.opacity(selected ? 0.9 : 0.45)), lineWidth: selected ? 1.5 : 1)
                    }
                }
            }
            let dimmed = model.bypass || !model.powerOn
            let main = dimmed ? Color.secondary : Color.accentColor
            if model.responseRight != model.responseLeft {
                ctx.stroke(path(model.responseLeft), with: .color(Color(red: 0.35, green: 0.65, blue: 1)), lineWidth: 2.2)
                ctx.stroke(path(model.responseRight), with: .color(Color(red: 1, green: 0.4, blue: 0.4)), lineWidth: 2.2)
            } else {
                ctx.stroke(path(model.responseLeft), with: .color(main), style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round))
            }
            if model.appliedPreamp < -0.05 {
                let y = scale.y(model.appliedPreamp)
                var p = Path(); p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: size.width, y: y))
                ctx.stroke(p, with: .color(Color.orange.opacity(0.5)), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                ctx.draw(Text(String(format: "Preamp %.1f dB", model.appliedPreamp)).font(.system(size: 9)).foregroundStyle(Color.orange),
                         at: CGPoint(x: size.width - 6, y: y + 8), anchor: .trailing)
            }
        }
        .allowsHitTesting(false)
    }
}

private struct NodesLayer: View {
    @Environment(AppModel.self) private var model
    let scale: GraphScale

    var body: some View {
        ForEach(Array(model.eq.parametric.enumerated()), id: \.element.id) { i, band in
            BandHandle(band: band, index: i, scale: scale)
        }
        ScrollCatcher { delta in
            guard let id = model.selectedBandID else { return false }
            model.updateBand(id) { $0.q *= pow(2, delta / 40) }
            return true
        }
        .allowsHitTesting(false)
    }
}

private struct BandHandle: View {
    @Environment(AppModel.self) private var model
    let band: EQBand
    let index: Int
    let scale: GraphScale
    @State private var start: EQBand?

    var body: some View {
        let selected = model.selectedBandID == band.id
        let y = band.type.hasGain ? scale.y(band.gain) : scale.y(curveValue)
        let color = bandColor(index)
        let d: CGFloat = selected ? 28 : 22
        Text("\(index + 1)")
            .font(.system(size: selected ? 11 : 9, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: d, height: d)
            .glassEffect(.regular.tint((band.enabled ? color : Color.gray).opacity(selected ? 0.95 : 0.75)).interactive(), in: .circle)
            .overlay(Circle().strokeBorder(.white.opacity(selected ? 0.9 : 0), lineWidth: 1.5))
            .animation(.snappy(duration: 0.18), value: selected)
            .position(x: scale.x(band.frequency), y: y)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { g in
                    if start == nil { start = band; model.selectedBandID = band.id }
                    guard let s = start else { return }
                    let flags = NSEvent.modifierFlags
                    let fine = flags.contains(.shift) ? 0.25 : 1.0
                    if flags.contains(.option) {
                        model.updateBand(band.id) { $0.q = s.q * pow(2, -Double(g.translation.height) / 60 * fine) }
                    } else {
                        let nx = scale.x(s.frequency) + g.translation.width * fine
                        let f = scale.freq(nx)
                        let newGain = scale.db(scale.y(s.gain) + g.translation.height * fine)
                        model.updateBand(band.id) {
                            $0.frequency = f < 1000 ? (f * 10).rounded() / 10 : f.rounded()
                            if $0.type.hasGain { $0.gain = (newGain * 10).rounded() / 10 }
                        }
                    }
                }
                .onEnded { _ in start = nil }
        )
        .onTapGesture(count: 2) { model.updateBand(band.id) { if $0.type.hasGain { $0.gain = 0 } } }
        .contextMenu {
            Picker("Type", selection: Binding(get: { band.type }, set: { t in model.updateBand(band.id) { $0.type = t } })) {
                ForEach(FilterType.allCases) { Text($0.name).tag($0) }
            }
            Toggle("Enabled", isOn: Binding(get: { band.enabled }, set: { v in model.updateBand(band.id) { $0.enabled = v } }))
            Picker("Channel", selection: Binding(get: { band.channel }, set: { c in model.updateBand(band.id) { $0.channel = c } })) {
                ForEach(ChannelTarget.allCases) { Text($0.label).tag($0) }
            }
            Divider()
            Button("Delete Band", role: .destructive) { model.removeBand(band.id) }
        }
        .help("\(band.summary)\nDrag to move · ⌥-drag or scroll for Q · ⇧ for fine · double-click resets gain")
    }

    private var curveValue: Double {
        guard let curve = model.bandCurves[band.id] else { return 0 }
        let freqs = model.graphFrequencies
        let i = freqs.firstIndex { $0 >= band.frequency } ?? (freqs.count - 1)
        return i < curve.count ? curve[i] : 0
    }
}

/// Forwards scroll-wheel events over the graph (used to change the selected band's Q).
private struct ScrollCatcher: NSViewRepresentable {
    let onScroll: (Double) -> Bool

    func makeNSView(context: Context) -> NSView {
        let v = CatcherView()
        v.onScroll = onScroll
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? CatcherView)?.onScroll = onScroll
    }

    final class CatcherView: NSView {
        var onScroll: ((Double) -> Bool)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, let window = self.window, event.window == window else { return event }
                let p = self.convert(event.locationInWindow, from: nil)
                guard self.bounds.contains(p) else { return event }
                let handled = self.onScroll?(Double(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.25 : 2)) ?? false
                return handled ? nil : event
            }
        }

        override func removeFromSuperview() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            super.removeFromSuperview()
        }
    }
}
