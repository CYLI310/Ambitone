import Foundation
import OpenEQCore

/// Graphic equalizers whose *actual* response passes through the slider positions.
///
/// A plain bank of bell filters overshoots badly when neighbouring sliders are raised together
/// (their skirts add up). Here the slider positions are treated as a target curve and the bell
/// gains are solved by least squares against the real filter responses (evaluated at the band
/// centres and half-way between them), then refined once with gain-dependent responses — the
/// "accurate cascade graphic equalizer" approach of Välimäki & Liski (2017).
public enum GraphicEQ {
    public static let centers10: [Double] = (0..<10).map { 1000 * pow(2, Double($0 - 5)) }
    public static let labels10 = ["31", "63", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"]
    public static let centers31: [Double] = (0..<31).map { 1000 * pow(2, Double($0 - 17) / 3) }
    public static let labels31 = ["20", "25", "31", "40", "50", "63", "80", "100", "125", "160", "200", "250", "315", "400",
                                  "500", "630", "800", "1k", "1.25k", "1.6k", "2k", "2.5k", "3.15k", "4k", "5k", "6.3k",
                                  "8k", "10k", "12.5k", "16k", "20k"]
    /// Bandwidths of 1.5x the band spacing (measured between half-gain points) interact the most
    /// smoothly; expressed as RBJ Q values.
    public static let q10 = 0.92
    public static let q31 = 2.87

    public static func solve(targets: [Double], centers: [Double], q: Double, sampleRate: Double, design: FilterDesign) -> [Double] {
        let n = centers.count
        guard n > 0, targets.count == n else { return targets }
        if targets.allSatisfy({ abs($0) < 1e-9 }) { return targets }
        let fLimit = 0.47 * sampleRate

        var points: [Double] = []
        var wanted: [Double] = []
        for i in 0..<n {
            if centers[i] < fLimit { points.append(centers[i]); wanted.append(targets[i]) }
            if i < n - 1 {
                let mid = sqrt(centers[i] * centers[i + 1])
                if mid < fLimit { points.append(mid); wanted.append(0.5 * (targets[i] + targets[i + 1])) }
            }
        }
        let m = points.count

        var gains = targets
        for iteration in 0..<2 {
            // Interaction matrix: dB response of band j (at a reference gain) at point k, per dB of gain.
            var B = [Double](repeating: 0, count: m * n)
            for j in 0..<n {
                var ref: Double
                if iteration == 0 { ref = 12 } else { ref = gains[j]; if abs(ref) < 1 { ref = ref < 0 ? -1 : 1 } }
                var b = oeq_band(type: FilterType.peak.rawValue, enabled: 1, order: 2, channel: 0, freq: centers[j], gain_db: ref, q: q)
                var coefs = [oeq_coefs](repeating: oeq_coefs(), count: Int(OEQ_MAX_SECTIONS))
                let ns = oeq_design_band(&b, sampleRate, design.rawValue, &coefs)
                for k in 0..<m {
                    B[k * n + j] = oeq_sections_response_db(&coefs, ns, points[k], sampleRate) / ref
                }
            }
            // Normal equations with a touch of ridge regularisation.
            var A = [Double](repeating: 0, count: n * n)
            var rhs = [Double](repeating: 0, count: n)
            for i in 0..<n {
                for j in i..<n {
                    var s = 0.0
                    for k in 0..<m { s += B[k * n + i] * B[k * n + j] }
                    A[i * n + j] = s
                    A[j * n + i] = s
                }
                A[i * n + i] += 1e-4
                var r = 0.0
                for k in 0..<m { r += B[k * n + i] * wanted[k] }
                rhs[i] = r
            }
            guard let x = solveLinear(A, rhs, n) else { return targets }
            gains = x.map { min(30, max(-30, $0)) }
        }
        return gains
    }

    /// Gaussian elimination with partial pivoting.
    static func solveLinear(_ Ain: [Double], _ bin: [Double], _ n: Int) -> [Double]? {
        var A = Ain, b = bin
        for col in 0..<n {
            var piv = col
            var best = abs(A[col * n + col])
            for r in (col + 1)..<max(col + 1, n) where abs(A[r * n + col]) > best { best = abs(A[r * n + col]); piv = r }
            if best < 1e-15 { return nil }
            if piv != col {
                for c in 0..<n { A.swapAt(col * n + c, piv * n + c) }
                b.swapAt(col, piv)
            }
            let d = A[col * n + col]
            for r in (col + 1)..<max(col + 1, n) {
                let f = A[r * n + col] / d
                if f == 0 { continue }
                for c in col..<n { A[r * n + c] -= f * A[col * n + c] }
                b[r] -= f * b[col]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for r in stride(from: n - 1, through: 0, by: -1) {
            var s = b[r]
            for c in (r + 1)..<max(r + 1, n) { s -= A[r * n + c] * x[c] }
            x[r] = s / A[r * n + r]
        }
        return x
    }

    /// Sample an arbitrary (frequency, dB) curve at the given centres (log-frequency interpolation).
    public static func sample(curve: [(Double, Double)], at centers: [Double]) -> [Double] {
        let pts = curve.filter { $0.0 > 0 }.sorted { $0.0 < $1.0 }
        guard let first = pts.first, let last = pts.last else { return centers.map { _ in 0 } }
        return centers.map { f in
            if f <= first.0 { return first.1 }
            if f >= last.0 { return last.1 }
            var i = 0
            while i < pts.count - 1 && pts[i + 1].0 < f { i += 1 }
            let (f0, g0) = pts[i], (f1, g1) = pts[i + 1]
            let t = (log(f) - log(f0)) / (log(f1) - log(f0))
            return g0 + (g1 - g0) * t
        }
    }
}

/// Turns the user-facing state into DSP parameters and response curves.
public enum EQMath {
    public static func bands(for eq: EQSnapshot, sampleRate: Double, design: FilterDesign) -> [EQBand] {
        switch eq.mode {
        case .basic:
            return [
                EQBand(type: .lowShelf, frequency: 105, gain: eq.basic.bass, q: 0.7),
                EQBand(type: .peak, frequency: 1100, gain: eq.basic.mids, q: 0.55),
                EQBand(type: .highShelf, frequency: 7000, gain: eq.basic.treble, q: 0.7),
            ].filter { $0.gain != 0 }
        case .graphic10:
            let g = GraphicEQ.solve(targets: eq.graphic10, centers: GraphicEQ.centers10, q: GraphicEQ.q10, sampleRate: sampleRate, design: design)
            return zip(GraphicEQ.centers10, g).compactMap { f, gain in gain == 0 ? nil : EQBand(type: .peak, frequency: f, gain: gain, q: GraphicEQ.q10) }
        case .graphic31:
            let g = GraphicEQ.solve(targets: eq.graphic31, centers: GraphicEQ.centers31, q: GraphicEQ.q31, sampleRate: sampleRate, design: design)
            return zip(GraphicEQ.centers31, g).compactMap { f, gain in gain == 0 ? nil : EQBand(type: .peak, frequency: f, gain: gain, q: GraphicEQ.q31) }
        case .parametric:
            return Array(eq.parametric.prefix(Int(OEQ_MAX_BANDS)))
        }
    }

    /// Log-spaced analysis frequencies.
    public static func logFrequencies(count: Int, from lo: Double = 10, to hi: Double = 24000) -> [Double] {
        (0..<count).map { lo * pow(hi / lo, Double($0) / Double(count - 1)) }
    }

    public static func response(of bands: [EQBand], freqs: [Double], sampleRate: Double, design: FilterDesign, channel: ChannelTarget = .left) -> [Double] {
        var out = [Double](repeating: 0, count: freqs.count)
        var coefs = [oeq_coefs](repeating: oeq_coefs(), count: Int(OEQ_MAX_SECTIONS))
        for band in bands where band.enabled && (band.channel == .both || band.channel == channel) {
            var b = band.cBand
            let ns = oeq_design_band(&b, sampleRate, design.rawValue, &coefs)
            for i in 0..<freqs.count { out[i] += oeq_sections_response_db(&coefs, ns, freqs[i], sampleRate) }
        }
        return out
    }

    public static func bandResponse(_ band: EQBand, freqs: [Double], sampleRate: Double, design: FilterDesign) -> [Double] {
        var coefs = [oeq_coefs](repeating: oeq_coefs(), count: Int(OEQ_MAX_SECTIONS))
        var b = band.cBand
        b.enabled = 1
        let ns = oeq_design_band(&b, sampleRate, design.rawValue, &coefs)
        return freqs.map { oeq_sections_response_db(&coefs, ns, $0, sampleRate) }
    }

    /// The largest boost of the combined curve in the audible band (both channels).
    public static func maxBoost(of bands: [EQBand], sampleRate: Double, design: FilterDesign) -> Double {
        let freqs = logFrequencies(count: 400, from: 10, to: min(22000, 0.49 * sampleRate))
        let l = response(of: bands, freqs: freqs, sampleRate: sampleRate, design: design, channel: .left)
        let r = response(of: bands, freqs: freqs, sampleRate: sampleRate, design: design, channel: .right)
        return max(l.max() ?? 0, r.max() ?? 0)
    }

    public static func volumeToDB(_ v: Double) -> Double {
        v <= 0.0001 ? -144 : 60 * log10(min(1, v))
    }

    /// Builds the DSP parameter block from already-computed bands and preamp.
    public static func params(bands: [EQBand], preamp: Double, effects fx: EffectsSettings, eqEnabled: Bool, bypass: Bool,
                              design: FilterDesign) -> oeq_params {
        var p = oeq_params()
        oeq_params_init(&p)
        p.design = design.rawValue
        p.eq_enabled = eqEnabled ? 1 : 0
        p.bypass = bypass ? 1 : 0
        p.preamp_db = eqEnabled ? preamp : 0
        p.output_gain_db = max(-144, fx.boost + volumeToDB(fx.softwareVolume))
        p.balance = fx.balance
        p.width = fx.width
        p.mono = fx.mono ? 1 : 0
        p.swap_channels = fx.swapChannels ? 1 : 0
        p.invert_left = fx.invertLeft ? 1 : 0
        p.invert_right = fx.invertRight ? 1 : 0
        p.crossfeed_enabled = fx.crossfeedEnabled ? 1 : 0
        p.crossfeed_cutoff_hz = fx.crossfeedCutoff
        p.crossfeed_feed_db = fx.crossfeedFeed
        p.limiter_enabled = fx.limiterEnabled ? 1 : 0
        p.limiter_ceiling_db = fx.limiterCeiling
        p.limiter_release_ms = fx.limiterRelease
        p.band_count = Int32(bands.count)
        withUnsafeMutableBytes(of: &p.bands) { raw in
            let ptr = raw.bindMemory(to: oeq_band.self)
            for (i, b) in bands.enumerated() where i < ptr.count { ptr[i] = b.cBand }
        }
        return p
    }

    public static func preamp(for eq: EQSnapshot, bands: [EQBand], sampleRate: Double, design: FilterDesign) -> Double {
        eq.autoPreamp ? -max(0, maxBoost(of: bands, sampleRate: sampleRate, design: design)) : eq.preamp
    }
}
