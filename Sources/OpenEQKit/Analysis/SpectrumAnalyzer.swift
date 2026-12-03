import Accelerate
import Foundation

/// Real-time FFT analyzer (Blackman-Harris window, log-frequency display bins, peak-decay
/// ballistics). Runs on the UI thread from samples copied out of the engine's lock-free ring.
public final class SpectrumAnalyzer {
    public let displayFrequencies: [Double]
    public private(set) var spectrum: [Float]          // dB per display point, smoothed
    public var tiltDBPerOctave: Float = 3              // pink-noise compensation for readability
    public var decayDBPerFrame: Float = 1.6

    private var fftSize = 0
    private var log2n: vDSP_Length = 0
    private var setup: FFTSetup?
    private var window: [Float] = []
    private var windowGain: Float = 1
    private var real: [Float] = []
    private var imag: [Float] = []
    private var mags: [Float] = []
    private var samples: [Float] = []

    public init(points: Int = 220, from lo: Double = 20, to hi: Double = 22000) {
        displayFrequencies = (0..<points).map { lo * pow(hi / lo, Double($0) / Double(points - 1)) }
        spectrum = Array(repeating: -120, count: points)
        configure(size: 8192)
    }

    deinit { if let setup { vDSP_destroy_fftsetup(setup) } }

    private func configure(size: Int) {
        guard size != fftSize else { return }
        if let setup { vDSP_destroy_fftsetup(setup) }
        fftSize = size
        log2n = vDSP_Length(log2(Double(size)))
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))
        // 4-term Blackman-Harris: -92 dB side lobes
        window = (0..<size).map { i in
            let x = 2 * Double.pi * Double(i) / Double(size)
            return Float(0.35875 - 0.48829 * cos(x) + 0.14128 * cos(2 * x) - 0.01168 * cos(3 * x))
        }
        windowGain = window.reduce(0, +)
        real = Array(repeating: 0, count: size / 2)
        imag = Array(repeating: 0, count: size / 2)
        mags = Array(repeating: 0, count: size / 2)
        samples = Array(repeating: 0, count: size)
    }

    public var requiredSamples: Int { fftSize }

    public func requiredSamples(for sampleRate: Double) -> Int {
        sampleRate > 100_000 ? (sampleRate > 200_000 ? 32768 : 16384) : 8192
    }

    /// Feed the latest `requiredSamples(for:)` samples; updates `spectrum`.
    public func process(_ input: UnsafePointer<Float>, count: Int, sampleRate: Double) {
        configure(size: requiredSamples(for: sampleRate))
        guard count >= fftSize, let setup else { return }
        let start = count - fftSize
        vDSP_vmul(input + start, 1, window, 1, &samples, 1, vDSP_Length(fftSize))
        real.withUnsafeMutableBufferPointer { rp in
            imag.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                samples.withUnsafeBufferPointer { sp in
                    sp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: fftSize / 2) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(fftSize / 2))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                split.imagp[0] = 0 // packed Nyquist
                vDSP_zvmags(&split, 1, &mags, 1, vDSP_Length(fftSize / 2))
            }
        }
        // Peak amplitude of a full-scale sine == 0 dB.
        let norm = 1 / (windowGain * windowGain)
        let binHz = sampleRate / Double(fftSize)
        let nb = fftSize / 2
        for (i, f) in displayFrequencies.enumerated() {
            let lo = i == 0 ? f : sqrt(f * displayFrequencies[i - 1])
            let hi = i == displayFrequencies.count - 1 ? f : sqrt(f * displayFrequencies[i + 1])
            var b0 = Int(lo / binHz), b1 = Int(hi / binHz)
            b0 = max(1, min(nb - 1, b0)); b1 = max(b0, min(nb - 1, b1))
            var peak: Float = 0
            if b1 > b0 {
                for b in b0...b1 { peak = max(peak, mags[b]) }
            } else {
                // Sparse low end: interpolate between neighbouring bins.
                let pos = f / binHz
                let k = max(1, min(nb - 2, Int(pos)))
                let t = Float(pos - Double(k))
                peak = mags[k] * (1 - t) + mags[k + 1] * t
            }
            var db = 10 * log10(max(peak * norm, 1e-14))
            db += tiltDBPerOctave * Float(log2(f / 1000))
            let prev = spectrum[i]
            spectrum[i] = db > prev ? db : max(db, prev - decayDBPerFrame)
        }
    }

    public func reset() {
        for i in spectrum.indices { spectrum[i] = -120 }
    }
}
