import SwiftUI
import simd
import OpenEQKit

typealias V3 = SIMD3<Double>

// MARK: - Page

struct SpatialAudioPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let s = model.spatial
        Form {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        GlassSegmentedPicker(selection: $model.spatial.mode, options: SpatialSettings.Mode.allCases, title: \.label)
                            .frame(maxWidth: 360)
                        Spacer(minLength: 0)
                        if s.mode == .headphones && s.headTracking { HeadTrackingBadge() }
                    }
                    SpatialScene()
                        .frame(height: 380)
                    SpatialPresetRow()
                }
                .padding(.vertical, 4)
            } footer: {
                Text(s.mode.detail)
            }

            Section {
                ParameterSlider(label: "Angle", value: $model.spatial.azimuth, range: 0...90, step: 1, defaultValue: 30,
                                format: { "±\(Int($0.rounded()))°" },
                                help: "How far each speaker is from straight ahead. Studio monitors sit at ±30°.")
                ParameterSlider(label: "Distance", value: logBinding($model.spatial.distance, Self.distanceRange), range: 0...1,
                                defaultValue: Self.logPosition(1.5, Self.distanceRange),
                                format: { Self.formatDistance(exp(log(0.3) + $0 * (log(20.0) - log(0.3)))) },
                                help: "Distance from your head to each speaker")
                ParameterSlider(label: "Height", value: $model.spatial.elevation, range: -40...60, step: 1, defaultValue: 0,
                                format: { $0 == 0 ? "Ear level" : String(format: "%+.0f°", $0) },
                                help: "Raise or lower the speakers relative to your ears")
            } header: {
                SectionTitle("Speakers", systemImage: "hifispeaker.2")
            } footer: {
                Text("You can also drag the speakers in the room above. Drag empty space to look around; double-click to reset the view.")
            }

            Section {
                ParameterSlider(label: "Size", value: $model.spatial.roomSize, range: 0...1, step: 0.01, defaultValue: 0.3,
                                format: { SpatialGeometry.roomName($0) })
                ParameterSlider(label: "Room sound", value: $model.spatial.roomAmount, range: 0...1, step: 0.01, defaultValue: 0.3,
                                format: { $0 == 0 ? "Dry" : "\(Int(($0 * 100).rounded()))%" },
                                help: "Level of the reflections and reverb. Dry = only the direct sound (anechoic).")
                ParameterSlider(label: "Damping", value: $model.spatial.damping, range: 0...1, step: 0.01, defaultValue: 0.5,
                                format: { "\(Int(($0 * 100).rounded()))%" },
                                help: "Low = hard, bright surfaces (stone, glass). High = soft, dark surfaces (curtains, carpet).")
            } header: {
                SectionTitle("Room", systemImage: "cube.transparent")
            } footer: {
                Text(String(format: "Reverb time (RT60) about %.1f s. Six first-order reflections per speaker plus a diffuse 8-line reverb tail.",
                            s.decayTime))
            }

            HeadTrackingSection()
        }
        .formStyle(.grouped)
    }

    static let distanceRange = 0.3...20.0
    static func logPosition(_ v: Double, _ r: ClosedRange<Double>) -> Double {
        (log(v) - log(r.lowerBound)) / (log(r.upperBound) - log(r.lowerBound))
    }
    static func formatDistance(_ m: Double) -> String {
        m < 10 ? String(format: "%.1f m", m) : String(format: "%.0f m", m)
    }
}

extension SpatialSettings.Mode {
    var detail: String {
        switch self {
        case .off:
            "Audio plays unchanged. Turn on Headphones to hear your music from speakers in a room around you instead of inside your head."
        case .headphones:
            "Binaural rendering for any headphones: two virtual speakers in a simulated room, with the time, level and ear-shape cues of a real head (Brown & Duda spherical-head model)."
        case .speakers:
            "Adds the simulated room's reflections and reverb to real speakers, without binaural processing."
        }
    }
}

// MARK: - Presets

private struct SpatialPresetRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            FlowLayout(spacing: 8, rowSpacing: 8) {
                ForEach(SpatialPreset.all) { preset in
                    let on = model.spatial.isOn && model.spatial.matches(preset)
                    Button {
                        var s = model.spatial
                        s.applyScene(preset)
                        if !s.isOn { s.mode = s.lastActiveMode }
                        model.spatial = s
                    } label: {
                        Label(preset.name, systemImage: preset.symbol)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                            .foregroundStyle(on ? Color.white : Color.primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(on ? .regular.tint(.accentColor).interactive() : .regular.interactive(), in: .capsule)
                    .animation(.snappy(duration: 0.2), value: on)
                }
            }
        }
    }
}

// MARK: - Head tracking

private struct HeadTrackingSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let headphones = model.spatial.mode == .headphones
        Section {
            DetailToggle(title: "Head tracking",
                         detail: "Keeps the speakers fixed in the room when you turn your head. Works with AirPods Pro, AirPods Max, AirPods (3rd generation and later), Beats headphones with motion sensors, and Sony WH-1000XM5, WH-1000XM6, WF-1000XM5, WF-1000XM6, ULT WEAR and LinkBuds S.",
                         isOn: $model.spatial.headTracking)
            if model.spatial.headTracking {
                LabeledContent("Status") {
                    HStack(spacing: 10) {
                        TrackingStatusLabel(state: headphones ? model.headTracker.state : .off,
                                            device: headphones ? model.headTracker.deviceName : nil)
                        Button("Recenter", systemImage: "scope") { model.headTracker.recenter() }
                            .buttonStyle(.glass)
                            .disabled(model.headTracker.state != .tracking)
                    }
                }
                DetailToggle(title: "Auto-recenter",
                             detail: "Slowly re-centers while your head is still, so the speakers follow you when you turn your chair and sensor drift goes away.",
                             isOn: $model.autoRecenter)
                if model.headTracker.state == .denied {
                    PrivacyRow(title: "Motion access is off",
                               detail: "Allow OpenEQ under Privacy & Security → Motion & Fitness.",
                               pane: "Privacy_Motion")
                }
                if model.headTracker.state == .needsInputMonitoring {
                    PrivacyRow(title: "Input Monitoring needed for Sony headphones",
                               detail: "macOS only lets apps read the head tracker in Sony headphones with Input Monitoring. Allow OpenEQ under Privacy & Security → Input Monitoring, then quit and reopen OpenEQ.",
                               pane: "Privacy_ListenEvent")
                }
            }
        } header: {
            SectionTitle("Head Tracking", systemImage: "rotate.3d")
        } footer: {
            if !headphones { Text("Head tracking is used in Headphones mode.") }
        }
        .disabled(!headphones)
    }
}

private struct PrivacyRow: View {
    let title: String
    let detail: String
    let pane: String

    var body: some View {
        LabeledContent {
            Button("Open Privacy Settings") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
                    NSWorkspace.shared.open(url)
                }
            }
            .buttonStyle(.glass)
        } label: {
            Text(title)
            Text(detail)
        }
    }
}

private struct TrackingStatusLabel: View {
    let state: HeadTracker.State
    var device: String?

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(state.color).frame(width: 7, height: 7)
            if state == .tracking, let device {
                Text("\(state.label) · \(device)").foregroundStyle(.secondary)
            } else {
                Text(state.label).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .fixedSize()
    }
}

private struct HeadTrackingBadge: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let state = model.headTracker.state
        HStack(spacing: 8) {
            TrackingStatusLabel(state: state, device: model.headTracker.deviceName)
            if state == .tracking {
                Button { model.headTracker.recenter() } label: { Image(systemName: "scope") }
                    .buttonStyle(.plain)
                    .help("Recenter")
            }
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .frame(height: 30)
        .glassEffect(.regular, in: .capsule)
        .fixedSize()
    }
}

extension HeadTracker.State {
    var label: String {
        switch self {
        case .off: "Off"
        case .waiting: "Waiting for headphones"
        case .tracking: "Tracking"
        case .denied: "Motion access denied"
        case .needsInputMonitoring: "Input Monitoring needed"
        }
    }
    var color: Color {
        switch self {
        case .off: .gray
        case .waiting: .yellow
        case .tracking: .green
        case .denied, .needsInputMonitoring: .orange
        }
    }
}

// MARK: - Scene geometry (mirrors oeq_spatial.c)

struct SceneFit: Equatable {
    var radius: Double
    var targetY: Double
    var targetZ: Double
}

/// Listener at the origin, x to the right, y up, z straight ahead (meters).
struct SpatialGeometry {
    let speakers: [V3]
    let xw, zb, zf, yf, yc: Double

    init(_ s: SpatialSettings) {
        let az = s.azimuth * .pi / 180, el = s.elevation * .pi / 180, r = s.distance
        speakers = [-az, az].map { a in V3(r * cos(el) * sin(a), r * sin(el), r * cos(el) * cos(a)) }
        let s2 = s.roomSize * s.roomSize
        let W = 3.5 + 21.5 * s2, D = 4.5 + 27.5 * s2, H = 2.5 + 9.5 * s2
        let maxx = speakers.map { abs($0.x) }.max() ?? 0
        let maxz = speakers.map(\.z).max() ?? 0
        let maxy = speakers.map(\.y).max() ?? 0, miny = speakers.map(\.y).min() ?? 0
        xw = max(0.5 * W, maxx + 0.6)
        zf = max(0.4 * D, maxz + 0.6)
        zb = max(D - zf, 1.0)
        yf = min(-1.2, miny - 0.3)
        yc = max(H - 1.2, maxy + 0.5)
    }

    static func roomName(_ size: Double) -> String {
        switch size {
        case ..<0.18: "Studio"
        case ..<0.4: "Living room"
        case ..<0.62: "Large room"
        case ..<0.8: "Cinema"
        case ..<0.94: "Concert hall"
        default: "Cathedral"
        }
    }

    var dimensions: (w: Double, d: Double, h: Double) { (2 * xw, zf + zb, yc - yf) }

    /// Corner i has x from bit 0, y from bit 1, z from bit 2.
    var corners: [V3] {
        (0..<8).map { i in V3(i & 1 != 0 ? xw : -xw, i & 2 != 0 ? yc : yf, i & 4 != 0 ? zf : -zb) }
    }

    /// Mirror image of a source in wall j: 0 left, 1 right, 2 front, 3 back, 4 floor, 5 ceiling.
    func image(_ p: V3, wall j: Int) -> (image: V3, plane: Double, axis: Int) {
        switch j {
        case 0: (V3(-2 * xw - p.x, p.y, p.z), -xw, 0)
        case 1: (V3(2 * xw - p.x, p.y, p.z), xw, 0)
        case 2: (V3(p.x, p.y, 2 * zf - p.z), zf, 2)
        case 3: (V3(p.x, p.y, -2 * zb - p.z), -zb, 2)
        case 4: (V3(p.x, 2 * yf - p.y, p.z), yf, 1)
        default: (V3(p.x, 2 * yc - p.y, p.z), yc, 1)
        }
    }

    /// Where the sound from `p` bounces off wall j on its way to the listener.
    func reflectionPoint(_ p: V3, wall j: Int) -> V3 {
        let (img, plane, axis) = image(p, wall: j)
        return img * (plane / img[axis])
    }

    /// What the camera keeps in view: the listener and the speakers (big rooms run out of the frame).
    var fit: SceneFit {
        var pts: [V3] = [.zero, V3(0, yf, 0)]
        for p in speakers { pts += [p, V3(p.x, yf, p.z)] }
        let lo = pts.reduce(V3(repeating: .infinity)) { simd_min($0, $1) }
        let hi = pts.reduce(V3(repeating: -.infinity)) { simd_max($0, $1) }
        let target = (lo + hi) / 2
        let r = pts.map { simd_length($0 - target) }.max() ?? 1
        return SceneFit(radius: max(1.1, r * 1.12), targetY: target.y, targetZ: target.z)
    }
}

/// A pinhole camera orbiting the scene, with near-plane clipping.
struct SceneCamera {
    let eye, right, up, fwd: V3
    let focal, cx, cy, depth: Double
    static let near = 0.05

    init(size: CGSize, fit: SceneFit, yaw: Double, pitch: Double) {
        let w = max(Double(size.width), 1), h = max(Double(size.height), 1)
        focal = min(h * 1.15, w * 0.8)
        let halfFov = atan(min(w, h) * 0.5 / focal)
        depth = fit.radius / sin(halfFov)
        let target = V3(0, fit.targetY, fit.targetZ)
        eye = target + depth * V3(cos(pitch) * sin(yaw), sin(pitch), -cos(pitch) * cos(yaw))
        fwd = simd_normalize(target - eye)
        right = simd_normalize(simd_cross(V3(0, 1, 0), fwd))
        up = simd_cross(fwd, right)
        cx = w / 2
        cy = h / 2
    }

    func view(_ p: V3) -> V3 {
        let d = p - eye
        return V3(simd_dot(d, right), simd_dot(d, up), simd_dot(d, fwd))
    }

    func screen(_ c: V3) -> CGPoint {
        CGPoint(x: cx + c.x / c.z * focal, y: cy - c.y / c.z * focal)
    }

    func point(_ p: V3) -> CGPoint? {
        let c = view(p)
        return c.z > Self.near ? screen(c) : nil
    }

    /// Size in points of something `size` meters across at `p`.
    func pixels(_ size: Double, at p: V3) -> Double {
        let c = view(p)
        return c.z > Self.near ? size * focal / c.z : 0
    }

    func segment(_ a: V3, _ b: V3) -> Path? {
        var a = view(a), b = view(b)
        let n = Self.near
        if a.z < n && b.z < n { return nil }
        if a.z < n { a += (b - a) * ((n - a.z) / (b.z - a.z)) } else if b.z < n { b += (a - b) * ((n - b.z) / (a.z - b.z)) }
        var path = Path()
        path.move(to: screen(a))
        path.addLine(to: screen(b))
        return path
    }

    func polyline(_ pts: [V3]) -> Path {
        var path = Path()
        for i in pts.indices.dropFirst() { if let s = segment(pts[i - 1], pts[i]) { path.addPath(s) } }
        return path
    }

    func polygon(_ pts: [V3]) -> Path? {
        let n = Self.near
        let v = pts.map(view)
        var out: [V3] = []
        for i in v.indices {
            let a = v[i], b = v[(i + 1) % v.count]
            if a.z >= n { out.append(a) }
            if (a.z >= n) != (b.z >= n) { out.append(a + (b - a) * ((n - a.z) / (b.z - a.z))) }
        }
        guard out.count >= 3 else { return nil }
        var path = Path()
        path.addLines(out.map(screen))
        path.closeSubpath()
        return path
    }

    /// The point under the pointer on the horizontal plane at height `planeY`.
    func hit(_ pt: CGPoint, planeY: Double) -> V3? {
        let dir = simd_normalize(fwd + right * ((Double(pt.x) - cx) / focal) + up * (-(Double(pt.y) - cy) / focal))
        guard abs(dir.y) > 1e-6 else { return nil }
        let t = (planeY - eye.y) / dir.y
        guard t > 0 else { return nil }
        return eye + dir * t
    }

    func circle(center: V3, radius: Double, segments: Int = 28) -> [V3] {
        (0..<segments).map { i in
            let t = Double(i) / Double(segments) * 2 * .pi
            return center + V3(radius * cos(t), 0, radius * sin(t))
        }
    }
}

// MARK: - Scene view

struct SpatialScene: View {
    @Environment(AppModel.self) private var model
    @State private var orbit = SpatialScene.home
    @State private var frozen: SceneFit?

    static let home = SIMD2<Double>(-0.42, 0.45)
    static let speakerColors: [Color] = [Color(red: 0.26, green: 0.6, blue: 1.0), Color(red: 1.0, green: 0.45, blue: 0.36)]

    var body: some View {
        let s = model.spatial
        let g = SpatialGeometry(s)
        let fit = frozen ?? g.fit
        SceneContent(settings: s, geometry: g, fit: fit, yaw: orbit.x, pitch: orbit.y, orbit: $orbit, frozen: $frozen)
            .animation(.smooth(duration: 0.45), value: fit)
            .opacity(s.isOn ? 1 : 0.4)
            .saturation(s.isOn ? 1 : 0.2)
            .allowsHitTesting(s.isOn)
            .background(Color.primary.opacity(0.035))
            .clipShape(.rect(cornerRadius: 14))
            .overlay(alignment: .topLeading) {
                let d = g.dimensions
                Text("\(SpatialGeometry.roomName(s.roomSize)) · \(Self.meters(d.w)) × \(Self.meters(d.d)) × \(Self.meters(d.h)) m · RT60 \(String(format: "%.1f", s.decayTime)) s")
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .glassEffect(.regular, in: .capsule)
                    .padding(10)
                    .opacity(s.isOn ? 1 : 0)
            }
            .overlay(alignment: .topTrailing) {
                if s.isOn && orbit != Self.home {
                    Button("Reset View", systemImage: "arrow.counterclockwise") {
                        withAnimation(.smooth(duration: 0.5)) { orbit = Self.home }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                    .help("Reset the view")
                    .padding(10)
                }
            }
            .overlay {
                if !s.isOn {
                    VStack(spacing: 8) {
                        Image(systemName: "person.wave.2")
                            .font(.system(size: 30, weight: .light))
                            .foregroundStyle(.tint)
                        Text("Spatial Audio is off").font(.headline)
                        Text("Hear your music from speakers in a room around you.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Button("Turn On") { model.spatial.setOn(true) }
                            .buttonStyle(.glassProminent)
                            .controlSize(.large)
                            .padding(.top, 4)
                    }
                    .multilineTextAlignment(.center)
                    .padding(22)
                    .glassEffect(.regular, in: .rect(cornerRadius: 22))
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Virtual room with the listener and two speakers")
    }

    static func meters(_ v: Double) -> String { v < 10 ? String(format: "%.1f", v) : String(format: "%.0f", v) }
}

private struct SceneContent: View, Animatable {
    @Environment(AppModel.self) private var model
    var settings: SpatialSettings
    var geometry: SpatialGeometry
    var fit: SceneFit
    var yaw: Double
    var pitch: Double
    @Binding var orbit: SIMD2<Double>
    @Binding var frozen: SceneFit?

    @State private var orbitStart: SIMD2<Double>?
    @State private var dragPlane: Double?
    @State private var grabOffset = CGSize.zero
    private static let space = "spatialScene"

    nonisolated var animatableData: AnimatablePair<AnimatablePair<Double, Double>, AnimatablePair<Double, AnimatablePair<Double, Double>>> {
        get { AnimatablePair(AnimatablePair(yaw, pitch), AnimatablePair(fit.radius, AnimatablePair(fit.targetY, fit.targetZ))) }
        set {
            yaw = newValue.first.first
            pitch = newValue.first.second
            fit.radius = newValue.second.first
            fit.targetY = newValue.second.second.first
            fit.targetZ = newValue.second.second.second
        }
    }

    var body: some View {
        let tracking = settings.mode == .headphones && settings.headTracking
        let head = tracking ? model.live.head : .zero
        let animating = settings.isOn && model.powerOn && model.status == .running && !model.outputHeld
        GeometryReader { proxy in
            let cam = SceneCamera(size: proxy.size, fit: fit, yaw: yaw, pitch: pitch)
            ZStack(alignment: .topLeading) {
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animating)) { timeline in
                    let levels = animating ? Self.levels(model.live.meters.input) : (0, 0)
                    let drawing = SceneDrawing(cam: cam, g: geometry, s: settings, head: head,
                                               time: timeline.date.timeIntervalSinceReferenceDate, levels: levels,
                                               animating: animating)
                    Canvas { ctx, _ in drawing.draw(&ctx) }
                }
                .contentShape(Rectangle())
                .gesture(orbitGesture)
                .onTapGesture(count: 2) { withAnimation(.smooth(duration: 0.5)) { orbit = SpatialScene.home } }

                ForEach(0..<2, id: \.self) { k in
                    if let pt = cam.point(geometry.speakers[k]) {
                        let scale = min(1.2, max(0.75, cam.depth / max(cam.view(geometry.speakers[k]).z, 0.1)))
                        SpeakerHandle(label: k == 0 ? "L" : "R", color: SpatialScene.speakerColors[k], scale: scale,
                                      active: dragPlane != nil)
                            .position(pt)
                            .gesture(speakerGesture(k, cam: cam))
                            .help(k == 0 ? "Left speaker — drag to move both speakers" : "Right speaker — drag to move both speakers")
                    }
                }
            }
            .coordinateSpace(.named(Self.space))
        }
    }

    private var orbitGesture: some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { v in
                let start = orbitStart ?? orbit
                if orbitStart == nil { orbitStart = start }
                orbit = SIMD2(start.x - Double(v.translation.width) * 0.008,
                              min(1.35, max(0.08, start.y + Double(v.translation.height) * 0.006)))
            }
            .onEnded { _ in orbitStart = nil }
    }

    private func speakerGesture(_ k: Int, cam: SceneCamera) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.space))
            .onChanged { v in
                if dragPlane == nil {
                    dragPlane = geometry.speakers[k].y
                    frozen = fit
                    // Keep the point that was grabbed under the pointer, so the speaker doesn't jump.
                    let center = cam.point(geometry.speakers[k]) ?? v.startLocation
                    grabOffset = CGSize(width: v.startLocation.x - center.x, height: v.startLocation.y - center.y)
                }
                let target = CGPoint(x: v.location.x - grabOffset.width, y: v.location.y - grabOffset.height)
                guard let plane = dragPlane, let hit = cam.hit(target, planeY: plane) else { return }
                var s = model.spatial
                let side = k == 0 ? -1.0 : 1.0
                let az = min(90, max(0, atan2(side * hit.x, hit.z) * 180 / .pi))
                let r = hypot(hit.x, hit.z) / max(0.2, cos(s.elevation * .pi / 180))
                s.azimuth = az.rounded()
                s.distance = min(20, max(0.3, (r * 20).rounded() / 20))
                if s != model.spatial { model.spatial = s }
            }
            .onEnded { _ in
                dragPlane = nil
                frozen = nil
            }
    }

    private static func levels(_ db: (Float, Float)) -> (Double, Double) {
        func f(_ v: Float) -> Double { min(1, max(0, (Double(v) + 48) / 42)) }
        return (f(db.0), f(db.1))
    }
}

private struct SpeakerHandle: View {
    let label: String
    let color: Color
    let scale: Double
    let active: Bool

    var body: some View {
        VStack(spacing: 1) {
            Image(systemName: "hifispeaker.fill")
                .font(.system(size: 17 * scale, weight: .medium))
                .foregroundStyle(color.gradient)
            Text(label)
                .font(.system(size: 9 * scale, weight: .heavy, design: .rounded))
                .foregroundStyle(.secondary)
        }
        .frame(width: 40 * scale, height: 46 * scale)
        .contentShape(.rect(cornerRadius: 12 * scale))
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 12 * scale))
        .pointerStyle(active ? .grabActive : .grabIdle)
    }
}

// MARK: - Drawing

private struct SceneDrawing {
    let cam: SceneCamera
    let g: SpatialGeometry
    let s: SpatialSettings
    let head: HeadOrientation
    let time: Double
    let levels: (Double, Double)
    let animating: Bool

    private var colors: [Color] { SpatialScene.speakerColors }
    /// Drawn head radius: life size would be invisible in a hall, so it grows with the view.
    private var headRadius: Double { max(0.14, cam.depth * 0.018) }

    func draw(_ ctx: inout GraphicsContext) {
        drawRoom(&ctx)
        if s.roomAmount > 0.005 { drawReflections(&ctx) }
        drawSpeakerStems(&ctx)
        drawDirectSound(&ctx)
        drawListener(&ctx)
    }

    private func drawRoom(_ ctx: inout GraphicsContext) {
        let (xw, zb, zf, yf, yc) = (g.xw, g.zb, g.zf, g.yf, g.yc)
        let floor = [V3(-xw, yf, -zb), V3(xw, yf, -zb), V3(xw, yf, zf), V3(-xw, yf, zf)]
        if let p = cam.polygon(floor) { ctx.fill(p, with: .color(.primary.opacity(0.05))) }

        // Walls the camera looks at from inside (the ones nearer to it are cut away).
        let e = cam.eye
        let walls: [(Bool, [V3])] = [
            (e.x > -xw, [V3(-xw, yf, -zb), V3(-xw, yf, zf), V3(-xw, yc, zf), V3(-xw, yc, -zb)]),
            (e.x < xw, [V3(xw, yf, -zb), V3(xw, yf, zf), V3(xw, yc, zf), V3(xw, yc, -zb)]),
            (e.z < zf, [V3(-xw, yf, zf), V3(xw, yf, zf), V3(xw, yc, zf), V3(-xw, yc, zf)]),
            (e.z > -zb, [V3(-xw, yf, -zb), V3(xw, yf, -zb), V3(xw, yc, -zb), V3(-xw, yc, -zb)]),
        ]
        for (inside, quad) in walls where inside {
            if let p = cam.polygon(quad) { ctx.fill(p, with: .color(.primary.opacity(0.03))) }
        }

        // Floor grid.
        let span = max(2 * xw, zf + zb)
        let step = [0.5, 1, 2, 5, 10].first { span / $0 <= 24 } ?? 10
        var grid = Path()
        var x = (-xw / step).rounded(.up) * step
        while x <= xw + 1e-9 {
            if let seg = cam.segment(V3(x, yf, -zb), V3(x, yf, zf)) { grid.addPath(seg) }
            x += step
        }
        var z = (-zb / step).rounded(.up) * step
        while z <= zf + 1e-9 {
            if let seg = cam.segment(V3(-xw, yf, z), V3(xw, yf, z)) { grid.addPath(seg) }
            z += step
        }
        ctx.stroke(grid, with: .color(.primary.opacity(0.08)), lineWidth: 0.75)

        // Room edges.
        let c = g.corners
        var edges = Path()
        for i in 0..<8 {
            for bit in [1, 2, 4] where i & bit == 0 {
                if let seg = cam.segment(c[i], c[i | bit]) { edges.addPath(seg) }
            }
        }
        ctx.stroke(edges, with: .color(.primary.opacity(0.22)), lineWidth: 1)
    }

    private func drawReflections(_ ctx: inout GraphicsContext) {
        let alpha = 0.1 + 0.4 * s.roomAmount
        for (k, src) in g.speakers.enumerated() {
            var rays = Path()
            var hits = Path()
            for wall in 0..<6 {
                let p = g.reflectionPoint(src, wall: wall)
                if let a = cam.segment(src, p) { rays.addPath(a) }
                if let b = cam.segment(p, .zero) { rays.addPath(b) }
                if let q = cam.point(p) { hits.addEllipse(in: CGRect(x: q.x - 2.5, y: q.y - 2.5, width: 5, height: 5)) }
            }
            ctx.stroke(rays, with: .color(colors[k].opacity(alpha)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            ctx.fill(hits, with: .color(colors[k].opacity(min(1, alpha * 1.8))))
        }
    }

    private func drawSpeakerStems(_ ctx: inout GraphicsContext) {
        for (k, src) in g.speakers.enumerated() {
            let foot = V3(src.x, g.yf, src.z)
            if let disc = cam.polygon(cam.circle(center: foot, radius: headRadius * 1.6)) {
                ctx.fill(disc, with: .color(colors[k].opacity(0.2)))
            }
            if let stem = cam.segment(src, foot) {
                ctx.stroke(stem, with: .color(colors[k].opacity(0.5)), style: StrokeStyle(lineWidth: 1.2, dash: [2, 3]))
            }
        }
    }

    private func drawDirectSound(_ ctx: inout GraphicsContext) {
        for (k, src) in g.speakers.enumerated() {
            guard let a = cam.point(src), let b = cam.point(.zero), let line = cam.segment(src, .zero) else { continue }
            ctx.stroke(line, with: .linearGradient(Gradient(colors: [colors[k].opacity(0.85), colors[k].opacity(0.2)]),
                                                   startPoint: a, endPoint: b), lineWidth: 2)
            guard animating else { continue }
            let level = k == 0 ? levels.0 : levels.1
            guard level > 0.02 else { continue }
            for i in 0..<4 {
                let f = (time * 0.55 + Double(i) / 4).truncatingRemainder(dividingBy: 1)
                let p = src * (1 - f)
                guard let q = cam.point(p) else { continue }
                let r = 2 + 2.5 * level
                ctx.fill(Path(ellipseIn: CGRect(x: q.x - r, y: q.y - r, width: 2 * r, height: 2 * r)),
                         with: .color(colors[k].opacity(sin(.pi * f) * (0.35 + 0.65 * level))))
            }
        }
    }

    /// Head-local vector to world: roll, then pitch, then yaw (engine conventions).
    private func rotate(_ v: V3) -> V3 {
        let (y, p, r) = (head.yaw, head.pitch, head.roll)
        var v = V3(v.x * cos(r) + v.y * sin(r), -v.x * sin(r) + v.y * cos(r), v.z)
        v = V3(v.x, v.y * cos(p) + v.z * sin(p), -v.y * sin(p) + v.z * cos(p))
        return V3(v.x * cos(y) + v.z * sin(y), v.y, -v.x * sin(y) + v.z * cos(y))
    }

    private func drawListener(_ ctx: inout GraphicsContext) {
        let rh = headRadius
        let headphones = s.mode == .headphones

        if let shadow = cam.polygon(cam.circle(center: V3(0, g.yf, 0), radius: rh * 1.8)) {
            ctx.fill(shadow, with: .color(.black.opacity(0.14)))
        }

        // Where the head points.
        let spread = 22 * Double.pi / 180, length = rh * 5
        let left = rotate(V3(-sin(spread), 0, cos(spread)) * length), right = rotate(V3(sin(spread), 0, cos(spread)) * length)
        if let cone = cam.polygon([.zero, left, right]), let a = cam.point(.zero), let b = cam.point((left + right) / 2) {
            ctx.fill(cone, with: .linearGradient(Gradient(colors: [Color.accentColor.opacity(0.35), Color.accentColor.opacity(0)]),
                                                 startPoint: a, endPoint: b))
        }

        // Shoulders (the body doesn't turn with the head).
        let shoulders = (0..<28).map { i -> V3 in
            let t = Double(i) / 28 * 2 * .pi
            return V3(2.0 * rh * cos(t), -1.6 * rh, 0.9 * rh * sin(t))
        }
        if let body = cam.polygon(shoulders), let c = cam.point(V3(0, -1.6 * rh, 0)) {
            let w = cam.pixels(2.3 * rh, at: V3(0, -1.6 * rh, 0))
            ctx.fill(body, with: .radialGradient(Gradient(colors: [Color(white: 0.52), Color(white: 0.3)]),
                                                 center: c, startRadius: 0, endRadius: max(1, w)))
        }

        let center = cam.view(.zero)
        guard center.z > SceneCamera.near else { return }
        let pc = cam.screen(center)
        let pr = rh * cam.focal / center.z

        // Features, split into those behind the head (drawn first) and in front.
        var behind: [(GraphicsContext) -> Void] = []
        var front: [(GraphicsContext) -> Void] = []
        func add(_ at: V3, _ draw: @escaping (GraphicsContext) -> Void) {
            if cam.view(at).z > center.z { behind.append(draw) } else { front.append(draw) }
        }
        for side in [-1.0, 1.0] {
            let ear = rotate(V3(side * rh, 0, 0))
            guard let q = cam.point(ear) else { continue }
            let er = (headphones ? 0.42 : 0.26) * rh * cam.focal / max(cam.view(ear).z, 0.1)
            let fill: Color = headphones ? Color(white: 0.18) : Color(white: 0.72)
            add(ear) { c in c.fill(Path(ellipseIn: CGRect(x: q.x - er, y: q.y - er, width: 2 * er, height: 2 * er)), with: .color(fill)) }
        }
        let nose = [V3(-0.24, 0, 0.93), V3(0, -0.1, 1.32), V3(0.24, 0, 0.93)].map { rotate($0 * rh) }
        if let nosePath = cam.polygon(nose) {
            add(rotate(V3(0, 0, rh))) { c in c.fill(nosePath, with: .color(Color(white: 0.8))) }
        }

        for draw in behind { draw(ctx) }
        let sphere = Path(ellipseIn: CGRect(x: pc.x - pr, y: pc.y - pr, width: 2 * pr, height: 2 * pr))
        ctx.fill(sphere, with: .radialGradient(Gradient(colors: [Color(white: 0.97), Color(white: 0.72), Color(white: 0.5)]),
                                               center: CGPoint(x: pc.x - pr * 0.35, y: pc.y - pr * 0.45),
                                               startRadius: 0, endRadius: pr * 1.6))
        for draw in front { draw(ctx) }

        // Eyes, when the face is towards the camera.
        for side in [-1.0, 1.0] {
            let eye = rotate(V3(side * 0.36, 0.22, 0.9) * rh)
            if cam.view(eye).z < center.z - rh * 0.3, let q = cam.point(eye) {
                let er = max(1, pr * 0.09)
                ctx.fill(Path(ellipseIn: CGRect(x: q.x - er, y: q.y - er, width: 2 * er, height: 2 * er)), with: .color(Color(white: 0.25)))
            }
        }

        if headphones {
            let band = (0...16).map { i -> V3 in
                let t = Double(i) / 16 * .pi
                return rotate(V3(1.06 * rh * cos(t), 1.06 * rh * sin(t), 0))
            }
            ctx.stroke(cam.polyline(band), with: .color(Color(white: 0.2)),
                       style: StrokeStyle(lineWidth: max(1.5, pr * 0.16), lineCap: .round, lineJoin: .round))
        }
    }
}
