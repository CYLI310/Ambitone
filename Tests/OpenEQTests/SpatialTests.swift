import XCTest
import OpenEQCore

/// Tests for the 3D audio renderer: the binaural cues have to point where the virtual speakers
/// are, head tracking has to keep them fixed in space, and nothing may click, blow up or change
/// the level unexpectedly.
final class SpatialTests: XCTestCase {
    private let sr = 48000.0
    private let latency = 72   // limiter look-ahead at 48 kHz

    private func makeEngine(_ configure: (inout oeq_params) -> Void) -> OpaquePointer {
        let e = oeq_engine_create()!
        var p = oeq_params()
        oeq_params_init(&p)
        p.limiter_enabled = 0
        p.spatial_mode = Int32(OEQ_SPATIAL_HEADPHONES)
        p.spatial_room_amount = 0   // anechoic unless a test asks for a room
        configure(&p)
        oeq_engine_set_params(e, &p)
        var idx: Int32 = 0
        oeq_engine_configure(e, sr, 1, &idx, 0, 1)
        return e
    }

    /// Processes in 512-frame blocks; `perBlock` runs before each block (block index).
    private func run(_ e: OpaquePointer, _ l: [Float], _ r: [Float], perBlock: ((Int) -> Void)? = nil) -> ([Float], [Float]) {
        var ol = [Float](repeating: 0, count: l.count), or = [Float](repeating: 0, count: l.count)
        var off = 0, block = 0
        while off < l.count {
            let n = min(512, l.count - off)
            perBlock?(block)
            l.withUnsafeBufferPointer { lp in r.withUnsafeBufferPointer { rp in
                ol.withUnsafeMutableBufferPointer { olp in or.withUnsafeMutableBufferPointer { orp in
                    oeq_engine_process(e, lp.baseAddress! + off, rp.baseAddress! + off,
                                       olp.baseAddress! + off, orp.baseAddress! + off, Int32(n))
                } }
            } }
            off += n
            block += 1
        }
        return (ol, or)
    }

    private func energy(_ x: ArraySlice<Float>) -> Double { x.reduce(0) { $0 + Double($1) * Double($1) } }

    /// Lag (samples) by which `b` trails `a`, from the cross-correlation peak.
    private func lag(_ a: ArraySlice<Float>, _ b: ArraySlice<Float>, maxLag: Int = 48) -> Int {
        let a = Array(a), b = Array(b)
        var best = 0, bestV = -Double.infinity
        for k in -maxLag...maxLag {
            var s = 0.0
            for i in max(0, -k)..<min(a.count, b.count - k) { s += Double(a[i]) * Double(b[i + k]) }
            if s > bestV { bestV = s; best = k }
        }
        return best
    }

    private func impulse(_ count: Int, at: Int) -> [Float] {
        var x = [Float](repeating: 0, count: count)
        x[at] = 0.5
        return x
    }

    // MARK: -

    func testOffLeavesAudioBitExact() {
        let e = makeEngine { p in
            p.spatial_mode = Int32(OEQ_SPATIAL_OFF)
            p.spatial_room_amount = 1
            p.spatial_head_tracking = 1
        }
        defer { oeq_engine_destroy(e) }
        oeq_engine_set_head_orientation(e, 0.7, 0.2, 0.1)
        let n = 4096
        let l = (0..<n).map { _ in Float.random(in: -0.9...0.9) }
        let r = (0..<n).map { _ in Float.random(in: -0.9...0.9) }
        let (ol, or) = run(e, l, r)
        for i in latency..<n {
            XCTAssertEqual(ol[i], l[i - latency])
            XCTAssertEqual(or[i], r[i - latency])
        }
    }

    func testLeftSpeakerIsHeardOnTheLeft() {
        let e = makeEngine { p in p.spatial_azimuth_deg = 30 }
        defer { oeq_engine_destroy(e) }
        let n = 4096
        let (ol, or) = run(e, impulse(n, at: 1000), [Float](repeating: 0, count: n))
        let win = 900..<1600
        // Woodworth ITD for 30 degrees: (a/c)(theta + sin theta) = 261 us = 12.5 samples at 48 kHz
        let itd = lag(ol[win], or[win])
        XCTAssertEqual(Double(itd), 12.5, accuracy: 2.0, "interaural time difference")
        let ild = 10 * log10(energy(ol[win]) / energy(or[win]))
        XCTAssertGreaterThan(ild, 3.0, "the left ear must be louder")
        XCTAssertLessThan(ild, 20.0)
    }

    func testWiderSpeakersGiveLargerTimeDifference() {
        var itds: [Int] = []
        for az in [10.0, 30.0, 60.0, 90.0] {
            let e = makeEngine { p in p.spatial_azimuth_deg = az }
            let n = 4096
            let (ol, or) = run(e, impulse(n, at: 1000), [Float](repeating: 0, count: n))
            itds.append(lag(ol[900..<1600], or[900..<1600]))
            oeq_engine_destroy(e)
        }
        XCTAssertEqual(itds, itds.sorted(), "ITD grows with the speaker angle: \(itds)")
        // 90 degrees: (a/c)(pi/2 + 1) = 656 us = 31.5 samples
        XCTAssertEqual(Double(itds.last!), 31.5, accuracy: 3.0)
    }

    func testCenterSoundStaysCentered() {
        let e = makeEngine { _ in }
        defer { oeq_engine_destroy(e) }
        let n = 9600
        let x = (0..<n).map { _ in Float.random(in: -0.5...0.5) }
        let (ol, or) = run(e, x, x)
        for i in 0..<n { XCTAssertEqual(ol[i], or[i], accuracy: 1e-6) }
    }

    func testCenterLevelIsPreserved() {
        let e = makeEngine { _ in }
        defer { oeq_engine_destroy(e) }
        let n = 48000
        let x = (0..<n).map { _ in Float.random(in: -0.3...0.3) }
        let (ol, _) = run(e, x, x)
        let db = 10 * log10(energy(ol[4800...]) / energy(x[4800...]))
        XCTAssertEqual(db, 0, accuracy: 4.0, "broadband level change \(db) dB")
    }

    func testHeadTrackingKeepsSpeakersFixedInSpace() {
        let e = makeEngine { p in
            p.spatial_azimuth_deg = 30
            p.spatial_head_tracking = 1
        }
        defer { oeq_engine_destroy(e) }
        // Turn the head 30 degrees to the left: the left speaker is now straight ahead.
        oeq_engine_set_head_orientation(e, Float(-30 * Double.pi / 180), 0, 0)
        let n = 48000
        let (ol, or) = run(e, impulse(n, at: 30000), [Float](repeating: 0, count: n))
        let win = 29900..<30600
        XCTAssertEqual(lag(ol[win], or[win]), 0, "a source straight ahead reaches both ears at once")
        let ild = 10 * log10(energy(ol[win]) / energy(or[win]))
        XCTAssertEqual(ild, 0, accuracy: 0.5)

        // Turned 30 degrees to the right instead: the left speaker is now 60 degrees to the left.
        oeq_engine_set_head_orientation(e, Float(30 * Double.pi / 180), 0, 0)
        let (ol2, or2) = run(e, impulse(n, at: 30000), [Float](repeating: 0, count: n))
        let itd = lag(ol2[win], or2[win])
        XCTAssertGreaterThan(itd, 18, "the source moved further left relative to the head")
    }

    func testHeadMotionIsClickFree() {
        let e = makeEngine { p in
            p.spatial_head_tracking = 1
            p.spatial_room_amount = 0.6
            p.spatial_room_size = 0.5
        }
        defer { oeq_engine_destroy(e) }
        let n = 96000
        let x = (0..<n).map { Float(0.4 * sin(2 * Double.pi * 200 * Double($0) / 48000)) }
        // Still for the first second, then a violent head shake: 10 degrees per 512 frames.
        let (ol, or) = run(e, x, x, perBlock: { block in
            let t = max(0, block - 94)
            oeq_engine_set_head_orientation(e, Float(Double(t) * 10 * Double.pi / 180), 0, 0)
        })
        func maxStep(_ y: [Float], _ range: Range<Int>) -> Float {
            var m: Float = 0
            for i in range.dropFirst() { m = max(m, abs(y[i] - y[i - 1])) }
            return m
        }
        let still = max(maxStep(ol, 24000..<48000), maxStep(or, 24000..<48000))
        let moving = max(maxStep(ol, 48000..<n), maxStep(or, 48000..<n))
        XCTAssertGreaterThan(still, 0)
        XCTAssertLessThan(moving, still * 1.6, "no discontinuities while the head moves")
        XCTAssertTrue(ol.allSatisfy { $0.isFinite } && or.allSatisfy { $0.isFinite })
    }

    func testHallReverbIsStableAndDecays() {
        let e = makeEngine { p in
            p.spatial_room_size = 1
            p.spatial_room_amount = 1
            p.spatial_damping = 0
            p.spatial_distance_m = 12
        }
        defer { oeq_engine_destroy(e) }
        let noise = 48000, total = 48000 * 7
        var x = [Float](repeating: 0, count: total)
        for i in 0..<noise { x[i] = Float.random(in: -0.2...0.2) }
        let (ol, or) = run(e, x, x)
        XCTAssertTrue(ol.allSatisfy { $0.isFinite && abs($0) < 2 } && or.allSatisfy { $0.isFinite && abs($0) < 2 })
        let during = energy(ol[24000..<48000]) / 24000
        let tail = energy(ol[(noise + 9600)..<(noise + 14400)]) / 4800   // 200-300 ms after the noise stops
        let end = energy(ol[(total - 24000)...]) / 24000
        XCTAssertGreaterThan(10 * log10(tail / during), -30, "a hall has an audible tail")
        XCTAssertLessThan(10 * log10(end / during), -60, "and it dies away")
        // Left and right reverb are decorrelated (that's what makes it wide).
        let tl = Array(ol[(noise + 9600)..<(noise + 14400)]), tr = Array(or[(noise + 9600)..<(noise + 14400)])
        var cross = 0.0
        for i in 0..<tl.count { cross += Double(tl[i]) * Double(tr[i]) }
        let corr = cross / sqrt(energy(tl[...]) * energy(tr[...]))
        XCTAssertLessThan(abs(corr), 0.6)
    }

    func testSpeakersModeKeepsTheDirectSound() {
        let e = makeEngine { p in p.spatial_mode = Int32(OEQ_SPATIAL_SPEAKERS) }
        defer { oeq_engine_destroy(e) }
        let n = 4800
        let l = (0..<n).map { _ in Float.random(in: -0.5...0.5) }
        let r = (0..<n).map { _ in Float.random(in: -0.5...0.5) }
        let (ol, or) = run(e, l, r)
        for i in latency..<n {
            XCTAssertEqual(ol[i], l[i - latency], accuracy: 1e-6)
            XCTAssertEqual(or[i], r[i - latency], accuracy: 1e-6)
        }
    }

    func testSwitchingModesIsSmooth() {
        let e = makeEngine { p in p.spatial_room_amount = 0.5 }
        defer { oeq_engine_destroy(e) }
        let n = 48000
        let x = (0..<n).map { Float(0.4 * sin(2 * Double.pi * 150 * Double($0) / 48000)) }
        var p = oeq_params()
        oeq_params_init(&p)
        p.limiter_enabled = 0
        p.spatial_room_amount = 0.5
        let modes: [Int32] = [Int32(OEQ_SPATIAL_SPEAKERS), Int32(OEQ_SPATIAL_OFF), Int32(OEQ_SPATIAL_HEADPHONES)]
        let (ol, _) = run(e, x, x, perBlock: { block in
            if block % 20 == 10 {
                p.spatial_mode = modes[(block / 20) % modes.count]
                oeq_engine_set_params(e, &p)
            }
        })
        var worst: Float = 0
        for i in 1..<n { worst = max(worst, abs(ol[i] - ol[i - 1])) }
        // A 150 Hz sine of amplitude <= ~1.2 changes by at most 2*pi*150/48000*1.2 = 0.024 per sample.
        XCTAssertLessThan(worst, 0.04, "mode changes crossfade instead of clicking")
    }

    func testRendersFarFasterThanRealTime() {
        let e = oeq_engine_create()!
        defer { oeq_engine_destroy(e) }
        var p = oeq_params()
        oeq_params_init(&p)
        p.spatial_mode = Int32(OEQ_SPATIAL_HEADPHONES)
        p.spatial_head_tracking = 1
        p.spatial_room_size = 1
        p.spatial_room_amount = 0.8
        oeq_engine_set_params(e, &p)
        var idx: Int32 = 0
        oeq_engine_configure(e, 96000, 1, &idx, 0, 1)
        let n = 512, blocks = 96000 * 5 / n   // 5 s at 96 kHz
        let l = (0..<n).map { _ in Float.random(in: -0.5...0.5) }, r = l
        var ol = [Float](repeating: 0, count: n), or = ol
        let start = Date()
        for b in 0..<blocks {
            oeq_engine_set_head_orientation(e, Float(b % 360) * .pi / 180, 0, 0)
            oeq_engine_process(e, l, r, &ol, &or, Int32(n))
        }
        let elapsed = Date().timeIntervalSince(start)
        print("spatial + EQ chain at 96 kHz: \(String(format: "%.0f", 5 / elapsed))x real time")
        XCTAssertLessThan(elapsed, 0.5, "must run at least 10x faster than real time")
    }
}
