import Foundation

public enum BuiltInPresets {
    /// 10-band curves (31 Hz ... 16 kHz, dB). In 31-band mode they are interpolated.
    static let curves: [(String, [Double])] = [
        ("Flat", [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
        ("Bass Boost", [6, 5, 4, 2.5, 1, 0, 0, 0, 0, 0]),
        ("Bass Reducer", [-6, -5, -4, -2.5, -1, 0, 0, 0, 0, 0]),
        ("Treble Boost", [0, 0, 0, 0, 0, 0.5, 1.5, 3, 4.5, 5.5]),
        ("Treble Reducer", [0, 0, 0, 0, 0, -0.5, -1.5, -3, -4.5, -5.5]),
        ("Vocal Booster", [-2, -2, -1, 0.5, 2, 3, 3, 2, 0.5, -1]),
        ("Loudness", [5, 4, 1.5, 0, -1, -0.5, 0, 1, 3, 4.5]),
        ("Rock", [4.5, 3.5, 2, 0.5, -1, -0.5, 1, 2.5, 3.5, 4]),
        ("Pop", [-1, 0, 1.5, 3, 3.5, 2.5, 1, 0, -0.5, -1]),
        ("Jazz", [3, 2, 1, 1.5, -1, -1, 0, 1, 2, 3]),
        ("Classical", [3.5, 2.5, 2, 1, -0.5, -0.5, 0, 1.5, 2.5, 3]),
        ("Electronic", [4, 3.5, 1, 0, -1.5, 1, 0.5, 1, 3.5, 4.5]),
        ("Hip-Hop", [5, 4, 1.5, 3, -1, -1, 1, -0.5, 1.5, 2.5]),
        ("Acoustic", [3.5, 3, 2.5, 1, 1.5, 1, 2, 2.5, 2, 1.5]),
        ("Deep", [5, 4, 2, 1, 2, 1.5, 0, -2, -3.5, -4.5]),
        ("Spoken Word", [-3, -1.5, 0, 1, 3, 4, 4, 3, 1.5, 0]),
        ("Laptop Speakers", [-6, -3, 2, 3, 1, 0, 0, 1, 2, 1]),
        ("Late Night", [-4, -2.5, -1, 0, 1, 1.5, 1.5, 0.5, -1, -2]),
    ]

    public static let all: [Preset] = curves.enumerated().map { i, item in
        var eq = EQSnapshot()
        eq.mode = .graphic10
        eq.graphic10 = item.1
        eq.graphic31 = interpolate31(item.1)
        // Stable IDs so a selected built-in survives relaunches.
        let id = UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", i + 1))!
        return Preset(id: id, name: item.0, eq: eq, isBuiltIn: true)
    }

    public static func interpolate31(_ ten: [Double]) -> [Double] {
        let curve = zip(GraphicEQ.centers10, ten).map { ($0, $1) }
        return GraphicEQ.sample(curve: curve, at: GraphicEQ.centers31)
    }
}
