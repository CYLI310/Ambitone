import XCTest
import OpenEQCore

private func band(_ type: Int32, _ f: Double, _ g: Double = 0, _ q: Double = 0.7071, order: Int32 = 2, channel: Int32 = 0) -> oeq_band {
    oeq_band(type: type, enabled: 1, order: order, channel: channel, freq: f, gain_db: g, q: q)
}

private func resp(_ b: oeq_band, _ sr: Double, _ f: Double, design: Int32 = Int32(OEQ_DESIGN_MATCHED)) -> Double {
    var b = b
    return oeq_band_response_db(&b, sr, design, f)
}

/// Analog RBJ prototype magnitude in dB.
private func analogDB(_ type: Int32, f0: Double, dB: Double, Q: Double, f: Double) -> Double {
    let A = pow(10, dB / 40), sA = sqrt(A)
    var n = [0.0, 0, 0], d = [0.0, 0, 0]
    switch Int(type) {
    case Int(OEQ_FILTER_PEAK): n = [1, A / Q, 1]; d = [1, 1 / (A * Q), 1]
    case Int(OEQ_FILTER_LOW_SHELF): n = [A * A, A * sA / Q, A]; d = [1, sA / Q, A]
    case Int(OEQ_FILTER_HIGH_SHELF): n = [A, A * sA / Q, A * A]; d = [A, sA / Q, 1]
    default: return 0
    }
    let W = f / f0
    let nr = n[0] - n[2] * W * W, ni = n[1] * W
    let dr = d[0] - d[2] * W * W, di = d[1] * W
    return 10 * log10((nr * nr + ni * ni) / (dr * dr + di * di))
}

final class FilterDesignTests: XCTestCase {
    let rates: [Double] = [44100, 48000, 88200, 96000, 176400, 192000, 384000]

    func testPeakCenterGainIsExact() {
        for sr in rates {
            for f in [20.0, 100, 1000, 10000, 16000, 20000] where f < 0.49 * sr {
                for g in [-12.0, -3, 3, 12] {
                    for q in [0.5, 1, 4] {
                        let b = band(Int32(OEQ_FILTER_PEAK), f, g, q)
                        XCTAssertEqual(resp(b, sr, f), g, accuracy: 0.01, "sr \(sr) f \(f) g \(g) q \(q)")
                        XCTAssertEqual(resp(b, sr, 0.0001), 0, accuracy: 0.01)
                    }
                }
            }
        }
    }

    func testMatchedTracksAnalogBetterThanBilinear() {
        // A treble bell at 44.1 kHz: the bilinear transform cramps it, the matched design does not.
        let sr = 44100.0
        let b = band(Int32(OEQ_FILTER_PEAK), 12000, 9, 1.0)
        var maxMatched = 0.0, maxBilinear = 0.0
        var f = 20.0
        while f < 20000 {
            let a = analogDB(Int32(OEQ_FILTER_PEAK), f0: 12000, dB: 9, Q: 1, f: f)
            maxMatched = max(maxMatched, abs(resp(b, sr, f) - a))
            maxBilinear = max(maxBilinear, abs(resp(b, sr, f, design: Int32(OEQ_DESIGN_BILINEAR)) - a))
            f *= 1.02
        }
        XCTAssertLessThan(maxMatched, 1.0)   // only the last octave before Nyquist deviates
        XCTAssertGreaterThan(maxBilinear, maxMatched * 2)
    }

    func testShelvesFollowAnalog() {
        for sr in rates {
            for (type, f0) in [(Int32(OEQ_FILTER_LOW_SHELF), 20.0), (Int32(OEQ_FILTER_LOW_SHELF), 105), (Int32(OEQ_FILTER_HIGH_SHELF), 2000), (Int32(OEQ_FILTER_HIGH_SHELF), 8000)] {
                for g in [-10.0, 6, 12] {
                    let b = band(type, f0, g, 0.7)
                    var f = 10.0
                    while f < min(16000, 0.4 * sr) {
                        let err = abs(resp(b, sr, f) - analogDB(type, f0: f0, dB: g, Q: 0.7, f: f))
                        XCTAssertLessThan(err, 0.35, "type \(type) f0 \(f0) g \(g) sr \(sr) at \(f)")
                        f *= 1.1
                    }
                }
            }
        }
    }

    func testButterworthSlopes() {
        let sr = 48000.0
        for order in Int32(1)...8 {
            let lp = band(Int32(OEQ_FILTER_LOW_PASS), 1000, 0, 0.7071, order: order)
            XCTAssertEqual(resp(lp, sr, 1000), -3.0103, accuracy: 0.05, "LP order \(order)")
            let expected = -10 * log10(1 + pow(4.0, Double(2 * order)))
            XCTAssertEqual(resp(lp, sr, 4000), expected, accuracy: 1.0, "LP order \(order) @4k")
            let hp = band(Int32(OEQ_FILTER_HIGH_PASS), 1000, 0, 0.7071, order: order)
            XCTAssertEqual(resp(hp, sr, 1000), -3.0103, accuracy: 0.05, "HP order \(order)")
            XCTAssertEqual(resp(hp, sr, 250), expected, accuracy: 0.5, "HP order \(order) @250")
        }
        // Subsonic filter at a very high rate stays exact.
        let hp = band(Int32(OEQ_FILTER_HIGH_PASS), 20, 0, 0.7071, order: 4)
        XCTAssertEqual(resp(hp, 384000, 20), -3.0103, accuracy: 0.01)
    }

    func testAllDesignsAreStable() {
        var coefs = [oeq_coefs](repeating: oeq_coefs(), count: Int(OEQ_MAX_SECTIONS))
        for sr in rates {
            for type in Int32(0)...7 {
                for design in [Int32(OEQ_DESIGN_MATCHED), Int32(OEQ_DESIGN_BILINEAR)] {
                    var f = 5.0
                    while f < 0.5 * sr {
                        for q in [0.1, 0.7, 3, 30] {
                            for g in [-24.0, 0, 24] {
                                var b = band(type, f, g, q, order: 5)
                                let n = Int(oeq_design_band(&b, sr, design, &coefs))
                                for s in 0..<n {
                                    let c = coefs[s]
                                    XCTAssertTrue(c.b0.isFinite && c.b1.isFinite && c.b2.isFinite && c.a1.isFinite && c.a2.isFinite)
                                    XCTAssertLessThan(abs(c.a2), 1.0)
                                    XCTAssertLessThan(abs(c.a1), 1.0 + c.a2 + 1e-12, "type \(type) f \(f) q \(q) sr \(sr)")
                                }
                            }
                        }
                        f *= 1.7
                    }
                }
            }
        }
    }
}

final class EngineTests: XCTestCase {
    private func makeEngine(sr: Double = 48000, _ configure: (inout oeq_params) -> Void = { _ in }) -> OpaquePointer {
        let e = oeq_engine_create()!
        var p = oeq_params()
        oeq_params_init(&p)
        configure(&p)
        oeq_engine_set_params(e, &p)
        var idx: Int32 = 0
        oeq_engine_configure(e, sr, 1, &idx, 0, 1)
        return e
    }

    private func setBands(_ p: inout oeq_params, _ bands: [oeq_band]) {
        p.band_count = Int32(bands.count)
        withUnsafeMutableBytes(of: &p.bands) { raw in
            let ptr = raw.bindMemory(to: oeq_band.self)
            for (i, b) in bands.enumerated() { ptr[i] = b }
        }
    }

    func testFlatChainIsBitExactWithConstantLatency() {
        let e = makeEngine()
        defer { oeq_engine_destroy(e) }
        let n = 4800
        var l = (0..<n).map { _ in Float.random(in: -0.9...0.9) }
        var r = (0..<n).map { _ in Float.random(in: -0.9...0.9) }
        var ol = [Float](repeating: 0, count: n), or = [Float](repeating: 0, count: n)
        oeq_engine_process(e, &l, &r, &ol, &or, Int32(n))
        let lat = Int(oeq_engine_latency_frames(e))
        XCTAssertEqual(lat, 72)
        for i in lat..<n {
            XCTAssertEqual(ol[i], l[i - lat])
            XCTAssertEqual(or[i], r[i - lat])
        }
    }

    func testBypassIsBitExact() {
        let e = makeEngine { p in
            p.bypass = 1
            p.preamp_db = -6
            p.crossfeed_enabled = 1
            self.setBands(&p, [band(Int32(OEQ_FILTER_PEAK), 1000, 12, 1)])
        }
        defer { oeq_engine_destroy(e) }
        let n = 2000
        var l = (0..<n).map { _ in Float.random(in: -1...1) }
        var r = (0..<n).map { _ in Float.random(in: -1...1) }
        var ol = [Float](repeating: 0, count: n), or = [Float](repeating: 0, count: n)
        oeq_engine_process(e, &l, &r, &ol, &or, Int32(n))
        XCTAssertEqual(ol, l)
        XCTAssertEqual(or, r)
    }

    func testSineThroughBellMatchesDesign() {
        let sr = 48000.0
        let e = makeEngine(sr: sr) { p in
            p.limiter_enabled = 0
            self.setBands(&p, [band(Int32(OEQ_FILTER_PEAK), 1000, 6, 1), band(Int32(OEQ_FILTER_HIGH_SHELF), 8000, -4, 0.7)])
        }
        defer { oeq_engine_destroy(e) }
        for f in [100.0, 1000, 3000, 12000] {
            oeq_engine_reset(e)
            let n = 48000
            var l = (0..<n).map { Float(0.1 * sin(2 * .pi * f * Double($0) / sr)) }
            var r = l
            var ol = [Float](repeating: 0, count: n), or = [Float](repeating: 0, count: n)
            oeq_engine_process(e, &l, &r, &ol, &or, Int32(n))
            let rmsIn = sqrt(l[24000...].reduce(0) { $0 + Double($1 * $1) } / 24000)
            let rmsOut = sqrt(ol[24000...].reduce(0) { $0 + Double($1 * $1) } / 24000)
            let measured = 20 * log10(rmsOut / rmsIn)
            let expected = resp(band(Int32(OEQ_FILTER_PEAK), 1000, 6, 1), sr, f) + resp(band(Int32(OEQ_FILTER_HIGH_SHELF), 8000, -4, 0.7), sr, f)
            XCTAssertEqual(measured, expected, accuracy: 0.02, "f \(f)")
        }
    }

    func testLimiterNeverExceedsCeiling() {
        let e = makeEngine { p in
            p.output_gain_db = 18
            p.limiter_ceiling_db = -1
        }
        defer { oeq_engine_destroy(e) }
        let n = 96000
        var l = (0..<n).map { i in Float(0.8 * sin(Double(i) * 0.05) + 0.2 * Double.random(in: -1...1)) }
        var r = (0..<n).map { _ in Float.random(in: -1...1) }
        var ol = [Float](repeating: 0, count: n), or = [Float](repeating: 0, count: n)
        oeq_engine_process(e, &l, &r, &ol, &or, Int32(n))
        let ceiling = Float(pow(10, -1.0 / 20))
        XCTAssertLessThanOrEqual(ol.map(abs).max()!, ceiling + 1e-6)
        XCTAssertLessThanOrEqual(or.map(abs).max()!, ceiling + 1e-6)
        var m = oeq_meters()
        oeq_engine_read_meters(e, &m)
        XCTAssertLessThan(m.limiter_gain_db, -10)
    }

    func testParameterChangesAreClickFree() {
        // Abruptly change a big bell while a low tone plays; the output must stay smooth.
        let sr = 48000.0
        var p = oeq_params()
        oeq_params_init(&p)
        p.limiter_enabled = 0
        setBands(&p, [band(Int32(OEQ_FILTER_PEAK), 100, 0, 1)])
        let e = oeq_engine_create()!
        defer { oeq_engine_destroy(e) }
        oeq_engine_set_params(e, &p)
        var idx: Int32 = 0
        oeq_engine_configure(e, sr, 1, &idx, 0, 1)
        let n = 4800
        var maxStep: Float = 0
        var phase = 0.0
        for block in 0..<20 {
            if block == 5 { setBands(&p, [band(Int32(OEQ_FILTER_PEAK), 100, 15, 1)]); oeq_engine_set_params(e, &p) }
            if block == 10 { setBands(&p, [band(Int32(OEQ_FILTER_HIGH_SHELF), 100, -10, 1)]); oeq_engine_set_params(e, &p) } // structural
            if block == 15 { p.bypass = 1; oeq_engine_set_params(e, &p) }
            var l = [Float](repeating: 0, count: n)
            for i in 0..<n { l[i] = Float(0.2 * sin(phase)); phase += 2 * .pi * 50 / sr }
            var r = l
            var ol = [Float](repeating: 0, count: n), or = [Float](repeating: 0, count: n)
            oeq_engine_process(e, &l, &r, &ol, &or, Int32(n))
            for i in 1..<n { maxStep = max(maxStep, abs(ol[i] - ol[i - 1])) }
        }
        // A 50 Hz sine at <= ~1.1 amplitude changes by at most ~0.0073 per sample.
        XCTAssertLessThan(maxStep, 0.012)
    }

    /// The device-switch hold silences everything (even in bypass) and fades back in without a click.
    func testOutputHoldSilencesAndFadesInSmoothly() {
        let sr = 48000.0
        var p = oeq_params()
        oeq_params_init(&p)
        p.bypass = 1          // hold must win over bypass
        p.mute = 1
        let e = oeq_engine_create()!
        defer { oeq_engine_destroy(e) }
        oeq_engine_set_params(e, &p)
        var idx: Int32 = 0
        oeq_engine_configure(e, sr, 1, &idx, 0, 1)   // starts already held: silent from the first sample

        let n = 4800
        var phase = 0.0
        func block() -> [Float] {
            var l = [Float](repeating: 0, count: n)
            for i in 0..<n { l[i] = Float(0.5 * sin(phase)); phase += 2 * .pi * 100 / sr }
            var r = l
            var ol = [Float](repeating: 0, count: n), or = [Float](repeating: 0, count: n)
            oeq_engine_process(e, &l, &r, &ol, &or, Int32(n))
            return ol
        }
        XCTAssertEqual(block().map(abs).max() ?? 1, 0)

        p.mute = 0
        oeq_engine_set_params(e, &p)
        var out: [Float] = []
        for _ in 0..<5 { out += block() }                  // 500 ms
        var maxStep: Float = 0
        for i in 1..<out.count { maxStep = max(maxStep, abs(out[i] - out[i - 1])) }
        XCTAssertLessThan(maxStep, 0.0075)                 // 100 Hz at 0.5 moves <= 0.0066 per sample
        XCTAssertLessThan(out[0..<480].map(abs).max()!, 0.01)        // still quiet after 10 ms
        XCTAssertEqual(out[(out.count - 480)...].map(abs).max()!, 0.5, accuracy: 0.01) // fully back

        // Once released, bypass is bit-exact again.
        var l = (0..<512).map { _ in Float.random(in: -1...1) }
        var r = l
        var ol = [Float](repeating: 0, count: 512), or = [Float](repeating: 0, count: 512)
        oeq_engine_process(e, &l, &r, &ol, &or, 512)
        XCTAssertEqual(ol, l)
    }

    func testCrossfeedKeepsMonoLevel() {
        let sr = 48000.0
        let e = makeEngine(sr: sr) { p in
            p.crossfeed_enabled = 1
            p.limiter_enabled = 0
        }
        defer { oeq_engine_destroy(e) }
        let n = 48000
        var l = (0..<n).map { Float(0.25 * sin(2 * .pi * 1000 * Double($0) / sr)) }
        var r = l
        var ol = [Float](repeating: 0, count: n), or = [Float](repeating: 0, count: n)
        oeq_engine_process(e, &l, &r, &ol, &or, Int32(n))
        let rmsIn = sqrt(l[24000...].reduce(0) { $0 + Double($1 * $1) } / 24000)
        let rmsOut = sqrt(ol[24000...].reduce(0) { $0 + Double($1 * $1) } / 24000)
        // BS2B pads the level by ~1.8 dB at high frequencies so that the bass build-up of
        // crossfed mono content cannot clip; mid-band mono content lands between 0 and -2 dB.
        let change = 20 * log10(rmsOut / rmsIn)
        XCTAssertLessThan(change, 0)
        XCTAssertGreaterThan(change, -2)
    }
}
