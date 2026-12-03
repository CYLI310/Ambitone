import OpenEQCore
@testable import OpenEQKit
import XCTest

final class EqualizerAPOTests: XCTestCase {
    /// The exact shape AutoEQ publishes as "<name> ParametricEQ.txt".
    let autoEQ = """
    Preamp: -6.4 dB
    Filter 1: ON LSC Fc 105 Hz Gain 5.5 dB Q 0.70
    Filter 2: ON PK Fc 186 Hz Gain -2.9 dB Q 0.39
    Filter 3: ON PK Fc 1416 Hz Gain 1.9 dB Q 1.22
    Filter 4: OFF PK Fc 3264 Hz Gain -4.1 dB Q 3.56
    Filter 5: ON HSC Fc 10000 Hz Gain -1.8 dB Q 0.70
    """

    func testParsesAutoEQProfile() throws {
        let doc = try EqualizerAPO.parse(autoEQ)
        XCTAssertEqual(doc.preamp ?? 0, -6.4, accuracy: 1e-9)
        XCTAssertEqual(doc.bands.count, 5)
        XCTAssertEqual(doc.bands[0].type, .lowShelf)
        XCTAssertEqual(doc.bands[0].frequency, 105)
        XCTAssertEqual(doc.bands[0].gain, 5.5, accuracy: 1e-9)
        XCTAssertEqual(doc.bands[0].q, 0.70, accuracy: 1e-9)
        XCTAssertEqual(doc.bands[1].type, .peak)
        XCTAssertEqual(doc.bands[1].gain, -2.9, accuracy: 1e-9)
        XCTAssertFalse(doc.bands[3].enabled)
        XCTAssertEqual(doc.bands[4].type, .highShelf)
        XCTAssertTrue(doc.bands.allSatisfy { $0.channel == .both })
    }

    func testParsesChannelsBandwidthCommentsAndDecimalCommas() throws {
        let doc = try EqualizerAPO.parse("""
        # comment line
        Preamp: -3 dB
        Preamp: -1.5 dB   # preamps accumulate, as in Equalizer APO
        Channel: L
        Filter: ON PK Fc 1000 Hz Gain 3 dB BW Oct 1.0
        Channel: R
        Filter: ON PK Fc 2000,5 Hz Gain -2,5 dB Q 2
        Channel: all
        Filter: ON HP Fc 30 Hz
        Filter: ON LS 6dB Fc 80 Hz Gain 4 dB
        """)
        XCTAssertEqual(doc.preamp ?? 0, -4.5, accuracy: 1e-9)
        XCTAssertEqual(doc.bands.count, 4)
        XCTAssertEqual(doc.bands[0].channel, .left)
        XCTAssertEqual(doc.bands[0].q, sqrt(2.0) / (2 - 1), accuracy: 1e-9)   // 1 octave ≈ Q 1.414
        XCTAssertEqual(doc.bands[1].channel, .right)
        XCTAssertEqual(doc.bands[1].frequency, 2000.5, accuracy: 1e-9)
        XCTAssertEqual(doc.bands[1].gain, -2.5, accuracy: 1e-9)
        XCTAssertEqual(doc.bands[2].type, .highPass)
        XCTAssertEqual(doc.bands[2].q, 0.7071, accuracy: 1e-9)
        XCTAssertEqual(doc.bands[2].channel, .both)
        XCTAssertEqual(doc.bands[3].type, .lowShelf)
        XCTAssertEqual(doc.bands[3].gain, 4, accuracy: 1e-9)
    }

    func testParsesGraphicEQ() throws {
        let doc = try EqualizerAPO.parse("GraphicEQ: 20 -1.2; 1000 0; 10000 3.5; 20000 -6")
        XCTAssertEqual(doc.graphicCurve.count, 4)
        XCTAssertEqual(doc.graphicCurve[2].0, 10000)
        XCTAssertEqual(doc.graphicCurve[2].1, 3.5)
    }

    func testRejectsTextWithoutFilters() {
        XCTAssertThrowsError(try EqualizerAPO.parse("hello world\nthis is not an EQ"))
    }

    func testExportRoundTrip() throws {
        let bands = [
            EQBand(type: .lowShelf, frequency: 105, gain: 5.5, q: 0.7),
            EQBand(type: .peak, frequency: 1416.5, gain: -2.9, q: 1.22),
            EQBand(type: .peak, enabled: false, frequency: 3000, gain: 4, q: 2),
            EQBand(type: .highShelf, frequency: 10000, gain: -1.8, q: 0.7),
            EQBand(type: .highPass, frequency: 25, q: 0.7071),
            EQBand(type: .notch, frequency: 60, q: 8, channel: .right),
        ]
        let text = EqualizerAPO.export(bands: bands, preamp: -6.4)
        let doc = try EqualizerAPO.parse(text)
        XCTAssertEqual(doc.preamp ?? 0, -6.4, accuracy: 1e-9)
        XCTAssertEqual(doc.bands.count, bands.count)
        for (a, b) in zip(bands, doc.bands) {
            XCTAssertEqual(a.type, b.type)
            XCTAssertEqual(a.enabled, b.enabled)
            XCTAssertEqual(a.frequency, b.frequency, accuracy: 0.05)
            XCTAssertEqual(a.q, b.q, accuracy: 0.001)
            XCTAssertEqual(a.channel, b.channel)
            if a.type.hasGain { XCTAssertEqual(a.gain, b.gain, accuracy: 0.05) }
        }
    }

    func testHigherOrderExportsAsButterworthCascade() throws {
        let text = EqualizerAPO.export(bands: [EQBand(type: .highPass, frequency: 40, order: 4)], preamp: 0)
        let doc = try EqualizerAPO.parse(text)
        XCTAssertEqual(doc.bands.count, 2)                       // two 2nd-order sections
        let qs = doc.bands.map(\.q).sorted()
        XCTAssertEqual(qs[0], 0.5412, accuracy: 1e-3)
        XCTAssertEqual(qs[1], 1.3066, accuracy: 1e-3)

        // The cascade's response equals the single 4th-order band's response.
        let freqs = EQMath.logFrequencies(count: 60, from: 10, to: 1000)
        let single = EQMath.response(of: [EQBand(type: .highPass, frequency: 40, order: 4)], freqs: freqs, sampleRate: 48000, design: .matched)
        let cascade = EQMath.response(of: doc.bands, freqs: freqs, sampleRate: 48000, design: .matched)
        for (a, b) in zip(single, cascade) { XCTAssertEqual(a, b, accuracy: 0.01) }
    }
}

final class GraphicEQTests: XCTestCase {
    private func responseAtCenters(_ targets: [Double], centers: [Double], q: Double, solve: Bool) -> [Double] {
        let gains = solve ? GraphicEQ.solve(targets: targets, centers: centers, q: q, sampleRate: 48000, design: .matched) : targets
        let bands = zip(centers, gains).map { EQBand(type: .peak, frequency: $0, gain: $1, q: q) }
        return EQMath.response(of: bands, freqs: centers, sampleRate: 48000, design: .matched)
    }

    func testFlatStaysFlat() {
        let gains = GraphicEQ.solve(targets: Array(repeating: 0, count: 10), centers: GraphicEQ.centers10, q: GraphicEQ.q10, sampleRate: 48000, design: .matched)
        XCTAssertEqual(gains, Array(repeating: 0, count: 10))
    }

    /// Raising neighbouring sliders together must not pile up: the measured response should sit
    /// on the slider positions (a naive bell bank lands several dB too high).
    func testTenBandResponseFollowsSliders() {
        let targets: [Double] = [6, 6, 6, 6, 0, 0, -6, -6, 3, 9]
        let naive = responseAtCenters(targets, centers: GraphicEQ.centers10, q: GraphicEQ.q10, solve: false)
        let solved = responseAtCenters(targets, centers: GraphicEQ.centers10, q: GraphicEQ.q10, solve: true)
        let naiveError = zip(naive, targets).map { abs($0 - $1) }.max()!
        let solvedError = zip(solved, targets).map { abs($0 - $1) }.max()!
        XCTAssertGreaterThan(naiveError, 2.0)
        XCTAssertLessThan(solvedError, 0.6, "solved response \(solved)")
    }

    func testThirtyOneBandResponseFollowsSliders() {
        let centers = GraphicEQ.centers31
        let targets = centers.map { 8 * sin(log2($0 / 20) * 0.9) }   // smooth wavy curve, ±8 dB
        let solved = responseAtCenters(targets, centers: centers, q: GraphicEQ.q31, solve: true)
        let solvedError = zip(solved.dropLast(), targets.dropLast()).map { abs($0 - $1) }.max()!
        XCTAssertLessThan(solvedError, 0.6, "solved response \(solved)")
    }

    func testCurveSamplingInterpolatesInLogFrequency() {
        let curve: [(Double, Double)] = [(100, 0), (400, 6)]
        let v = GraphicEQ.sample(curve: curve, at: [50, 100, 200, 400, 1000])
        XCTAssertEqual(v[0], 0, accuracy: 1e-9)   // held below the first point
        XCTAssertEqual(v[1], 0, accuracy: 1e-9)
        XCTAssertEqual(v[2], 3, accuracy: 1e-9)   // half-way in octaves
        XCTAssertEqual(v[3], 6, accuracy: 1e-9)
        XCTAssertEqual(v[4], 6, accuracy: 1e-9)   // held above the last point
    }
}

final class ModelTests: XCTestCase {
    func testAutoEQIndexParsing() {
        let entries = AutoEQCatalog.parseIndex("""
        # Headphones
        - [Sennheiser HD 600](./oratory1990/over-ear/Sennheiser%20HD%20600) by oratory1990 on GRAS 43AG-7
        - [Moondrop Aria](./crinacle/711%20in-ear/Moondrop%20Aria) by crinacle
        not a list line
        """)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].name, "Sennheiser HD 600")
        XCTAssertEqual(entries[0].source, "oratory1990")
        XCTAssertEqual(entries[0].rig, "GRAS 43AG-7")
        XCTAssertEqual(entries[0].path, "oratory1990/over-ear/Sennheiser%20HD%20600")
        XCTAssertEqual(entries[1].source, "crinacle")
        XCTAssertNil(entries[1].rig)
    }

    func testVolumeTaper() {
        XCTAssertEqual(EQMath.volumeToDB(1), 0, accuracy: 1e-12)
        XCTAssertEqual(EQMath.volumeToDB(0.5), 60 * log10(0.5), accuracy: 1e-12)
        XCTAssertEqual(EQMath.volumeToDB(0), -144)
    }

    func testAutoPreampPreventsClipping() {
        var eq = EQSnapshot()
        eq.mode = .parametric
        eq.parametric = [EQBand(type: .peak, frequency: 100, gain: 9, q: 1), EQBand(type: .highShelf, frequency: 8000, gain: 4, q: 0.7)]
        eq.autoPreamp = true
        let bands = EQMath.bands(for: eq, sampleRate: 48000, design: .matched)
        let pre = EQMath.preamp(for: eq, bands: bands, sampleRate: 48000, design: .matched)
        let peak = EQMath.maxBoost(of: bands, sampleRate: 48000, design: .matched)
        XCTAssertGreaterThan(peak, 8.9)
        XCTAssertLessThanOrEqual(pre + peak, 0.01)
    }

    func testEngineParamsMirrorModel() {
        var fx = EffectsSettings()
        fx.balance = -0.25
        fx.crossfeedEnabled = true
        let bands = [EQBand(type: .peak, frequency: 1000, gain: 3, q: 1), EQBand(type: .lowPass, frequency: 15000, order: 4)]
        let p = EQMath.params(bands: bands, preamp: -3, effects: fx, eqEnabled: true, bypass: false, design: .bilinear)
        XCTAssertEqual(p.band_count, 2)
        XCTAssertEqual(p.design, FilterDesign.bilinear.rawValue)
        XCTAssertEqual(p.preamp_db, -3, accuracy: 1e-12)
        XCTAssertEqual(p.balance, -0.25, accuracy: 1e-12)
        XCTAssertEqual(p.crossfeed_enabled, 1)
        XCTAssertEqual(p.bands.1.order, 4)
        XCTAssertEqual(p.bands.1.type, FilterType.lowPass.rawValue)
    }
}
