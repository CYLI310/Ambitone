import Foundation
import OpenEQCore

// MARK: - Decoding helper (missing keys fall back to defaults so old settings files keep working)

extension KeyedDecodingContainer {
    func value<T: Decodable>(_ key: Key, _ fallback: @autoclosure () -> T) -> T {
        (try? decodeIfPresent(T.self, forKey: key)) ?? fallback()
    }
}

// MARK: - Filters

public enum FilterType: Int32, Codable, CaseIterable, Identifiable {
    case peak = 0, lowShelf, highShelf, lowPass, highPass, bandPass, notch, allPass

    public var id: Int32 { rawValue }

    public var name: String {
        switch self {
        case .peak: return "Bell"
        case .lowShelf: return "Low Shelf"
        case .highShelf: return "High Shelf"
        case .lowPass: return "Low Pass"
        case .highPass: return "High Pass"
        case .bandPass: return "Band Pass"
        case .notch: return "Notch"
        case .allPass: return "All Pass"
        }
    }

    public var symbol: String {
        switch self {
        case .peak: return "waveform.path"
        case .lowShelf: return "arrow.down.left"
        case .highShelf: return "arrow.up.right"
        case .lowPass: return "line.diagonal.arrow"
        case .highPass: return "line.diagonal"
        case .bandPass: return "triangle"
        case .notch: return "chevron.down"
        case .allPass: return "circle.dotted"
        }
    }

    public var hasGain: Bool { self == .peak || self == .lowShelf || self == .highShelf }
    public var hasOrder: Bool { self == .lowPass || self == .highPass }
    public var hasQ: Bool { true }
}

public enum ChannelTarget: Int32, Codable, CaseIterable, Identifiable {
    case both = 0, left, right
    public var id: Int32 { rawValue }
    public var label: String { self == .both ? "L+R" : (self == .left ? "L" : "R") }
}

public enum FilterDesign: Int32, Codable, CaseIterable, Identifiable {
    case matched = 0, bilinear = 1
    public var id: Int32 { rawValue }
    public var label: String { self == .matched ? "Analog-matched (no cramping)" : "Bilinear (Equalizer APO compatible)" }
    public var shortLabel: String { self == .matched ? "Analog-matched" : "Bilinear" }
}

public struct EQBand: Codable, Identifiable, Hashable {
    public var id = UUID()
    public var type: FilterType = .peak
    public var enabled = true
    public var frequency: Double = 1000
    public var gain: Double = 0
    public var q: Double = 0.7071
    public var order: Int = 2
    public var channel: ChannelTarget = .both

    public init(id: UUID = UUID(), type: FilterType = .peak, enabled: Bool = true, frequency: Double = 1000,
                gain: Double = 0, q: Double = 0.7071, order: Int = 2, channel: ChannelTarget = .both) {
        self.id = id; self.type = type; self.enabled = enabled; self.frequency = frequency
        self.gain = gain; self.q = q; self.order = order; self.channel = channel
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.value(.id, UUID())
        type = c.value(.type, .peak)
        enabled = c.value(.enabled, true)
        frequency = c.value(.frequency, 1000)
        gain = c.value(.gain, 0)
        q = c.value(.q, 0.7071)
        order = c.value(.order, 2)
        channel = c.value(.channel, .both)
    }

    public var cBand: oeq_band {
        oeq_band(type: type.rawValue, enabled: enabled ? 1 : 0, order: Int32(order), channel: channel.rawValue,
                 freq: frequency, gain_db: type.hasGain ? gain : 0, q: q)
    }

    public var summary: String {
        var s = "\(type.name) \(Format.frequency(frequency))"
        if type.hasGain { s += " \(Format.gain(gain))" }
        if type.hasOrder { s += " \(order * 6) dB/oct" } else { s += " Q \(String(format: "%.2f", q))" }
        return s
    }
}

// MARK: - Equalizer state

public enum EQMode: String, Codable, CaseIterable, Identifiable {
    case basic, graphic10, graphic31, parametric
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .basic: return "Basic"
        case .graphic10: return "10-Band"
        case .graphic31: return "31-Band"
        case .parametric: return "Parametric"
        }
    }
    public var detail: String {
        switch self {
        case .basic: return "Bass, mids and treble"
        case .graphic10: return "Octave graphic EQ"
        case .graphic31: return "⅓-octave graphic EQ"
        case .parametric: return "Unlimited bands, any filter type"
        }
    }
}

public struct BasicEQ: Codable, Hashable {
    public var bass: Double = 0
    public var mids: Double = 0
    public var treble: Double = 0
    public init() {}
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bass = c.value(.bass, 0); mids = c.value(.mids, 0); treble = c.value(.treble, 0)
    }
}

public struct EQSnapshot: Codable, Hashable {
    public var mode: EQMode = .graphic10
    public var basic = BasicEQ()
    public var graphic10: [Double] = Array(repeating: 0, count: 10)
    public var graphic31: [Double] = Array(repeating: 0, count: 31)
    public var parametric: [EQBand] = EQSnapshot.defaultParametric
    public var preamp: Double = 0
    public var autoPreamp: Bool = true

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = c.value(.mode, .graphic10)
        basic = c.value(.basic, BasicEQ())
        graphic10 = c.value(.graphic10, Array(repeating: 0, count: 10))
        graphic31 = c.value(.graphic31, Array(repeating: 0, count: 31))
        parametric = c.value(.parametric, EQSnapshot.defaultParametric)
        preamp = c.value(.preamp, 0)
        autoPreamp = c.value(.autoPreamp, true)
        if graphic10.count != 10 { graphic10 = Array(repeating: 0, count: 10) }
        if graphic31.count != 31 { graphic31 = Array(repeating: 0, count: 31) }
    }

    public static let defaultParametric: [EQBand] = [
        EQBand(type: .lowShelf, frequency: 105, gain: 0, q: 0.7),
        EQBand(type: .peak, frequency: 250, gain: 0, q: 1.0),
        EQBand(type: .peak, frequency: 1000, gain: 0, q: 1.0),
        EQBand(type: .peak, frequency: 3500, gain: 0, q: 1.0),
        EQBand(type: .highShelf, frequency: 10000, gain: 0, q: 0.7),
    ]

    public var isFlat: Bool {
        switch mode {
        case .basic: return basic.bass == 0 && basic.mids == 0 && basic.treble == 0
        case .graphic10: return graphic10.allSatisfy { $0 == 0 }
        case .graphic31: return graphic31.allSatisfy { $0 == 0 }
        case .parametric: return parametric.allSatisfy { !$0.enabled || ($0.type.hasGain && $0.gain == 0) }
        }
    }
}

public struct EffectsSettings: Codable, Hashable {
    public var balance: Double = 0
    public var width: Double = 1
    public var mono = false
    public var swapChannels = false
    public var invertLeft = false
    public var invertRight = false

    public var crossfeedEnabled = false
    public var crossfeedCutoff: Double = 700
    public var crossfeedFeed: Double = 4.5

    public var boost: Double = 0            // dB
    public var softwareVolume: Double = 1   // 0...1
    public var limiterEnabled = true
    public var limiterCeiling: Double = -0.3
    public var limiterRelease: Double = 80

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        balance = c.value(.balance, 0); width = c.value(.width, 1); mono = c.value(.mono, false)
        swapChannels = c.value(.swapChannels, false); invertLeft = c.value(.invertLeft, false); invertRight = c.value(.invertRight, false)
        crossfeedEnabled = c.value(.crossfeedEnabled, false); crossfeedCutoff = c.value(.crossfeedCutoff, 700); crossfeedFeed = c.value(.crossfeedFeed, 4.5)
        boost = c.value(.boost, 0); softwareVolume = c.value(.softwareVolume, 1)
        limiterEnabled = c.value(.limiterEnabled, true); limiterCeiling = c.value(.limiterCeiling, -0.3); limiterRelease = c.value(.limiterRelease, 80)
    }
}

/// 3D audio: the left and right channels become two virtual speakers in a simulated room.
public struct SpatialSettings: Codable, Hashable {
    public enum Mode: String, Codable, CaseIterable, Identifiable {
        case off, headphones, speakers
        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .off: "Off"
            case .headphones: "Headphones"
            case .speakers: "Speakers"
            }
        }
        var cValue: Int32 {
            switch self {
            case .off: Int32(OEQ_SPATIAL_OFF)
            case .headphones: Int32(OEQ_SPATIAL_HEADPHONES)
            case .speakers: Int32(OEQ_SPATIAL_SPEAKERS)
            }
        }
    }

    public var mode = Mode.off
    /// Angle of each speaker from straight ahead, degrees (0...90).
    public var azimuth: Double = 30
    /// Height of the speakers relative to the ears, degrees (-40...60).
    public var elevation: Double = 0
    /// Distance from the listener, meters (0.3...20).
    public var distance: Double = 1.5
    /// 0 = small studio, 1 = large hall.
    public var roomSize: Double = 0.3
    /// Room sound level, 0 = dry (anechoic), 1 = very reverberant.
    public var roomAmount: Double = 0.3
    /// Absorption of the walls, 0 = hard and bright, 1 = soft and dark.
    public var damping: Double = 0.5
    /// Follow the listener's head with supported headphones (AirPods, Beats).
    public var headTracking = true
    /// The mode to return to when spatial audio is switched back on.
    public var lastActiveMode = Mode.headphones

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = c.value(.mode, .off); azimuth = c.value(.azimuth, 30); elevation = c.value(.elevation, 0)
        distance = c.value(.distance, 1.5); roomSize = c.value(.roomSize, 0.3); roomAmount = c.value(.roomAmount, 0.3)
        damping = c.value(.damping, 0.5); headTracking = c.value(.headTracking, true)
        lastActiveMode = c.value(.lastActiveMode, .headphones)
        if lastActiveMode == .off { lastActiveMode = .headphones }
    }

    public var isOn: Bool { mode != .off }

    /// Switches between off and the last mode that was used.
    public mutating func setOn(_ on: Bool) {
        mode = on ? lastActiveMode : .off
    }

    /// Room decay time (RT60) of the simulated room in seconds, as rendered by the engine.
    public var decayTime: Double {
        (0.25 + 3 * pow(roomSize, 1.5)) * (1 - 0.35 * damping)
    }

    public func apply(to p: inout oeq_params) {
        p.spatial_mode = mode.cValue
        p.spatial_head_tracking = headTracking ? 1 : 0
        p.spatial_azimuth_deg = azimuth
        p.spatial_elevation_deg = elevation
        p.spatial_distance_m = distance
        p.spatial_room_size = roomSize
        p.spatial_room_amount = roomAmount
        p.spatial_damping = damping
    }

    /// True if the scene (not the mode or tracking) matches a preset.
    public func matches(_ preset: SpatialPreset) -> Bool {
        let s = preset.scene
        return abs(azimuth - s.azimuth) < 0.5 && abs(elevation - s.elevation) < 0.5 && abs(distance - s.distance) < 0.01
            && abs(roomSize - s.roomSize) < 0.005 && abs(roomAmount - s.roomAmount) < 0.005 && abs(damping - s.damping) < 0.005
    }

    public mutating func applyScene(_ preset: SpatialPreset) {
        let s = preset.scene
        azimuth = s.azimuth; elevation = s.elevation; distance = s.distance
        roomSize = s.roomSize; roomAmount = s.roomAmount; damping = s.damping
    }
}

public struct SpatialPreset: Identifiable, Hashable {
    public let name: String
    public let symbol: String
    public let scene: SpatialSettings
    public var id: String { name }

    init(_ name: String, _ symbol: String, az: Double, el: Double = 0, dist: Double, size: Double, amount: Double, damping: Double) {
        self.name = name; self.symbol = symbol
        var s = SpatialSettings()
        s.azimuth = az; s.elevation = el; s.distance = dist; s.roomSize = size; s.roomAmount = amount; s.damping = damping
        scene = s
    }

    public static let all: [SpatialPreset] = [
        SpatialPreset("Studio", "hifispeaker.2", az: 30, dist: 1.2, size: 0.12, amount: 0.12, damping: 0.75),
        SpatialPreset("Living Room", "sofa", az: 30, dist: 2.5, size: 0.3, amount: 0.3, damping: 0.55),
        SpatialPreset("Cinema", "film", az: 40, el: 5, dist: 5, size: 0.62, amount: 0.4, damping: 0.45),
        SpatialPreset("Concert Hall", "music.mic", az: 35, el: 8, dist: 9, size: 0.88, amount: 0.62, damping: 0.3),
        SpatialPreset("Cathedral", "building.columns", az: 40, el: 10, dist: 14, size: 1, amount: 0.85, damping: 0.1),
        SpatialPreset("Dry", "dot.scope", az: 30, dist: 1.5, size: 0.2, amount: 0, damping: 0.5),
    ]
}

public struct CrossfeedPreset: Identifiable, Hashable {
    public let name: String
    public let cutoff: Double
    public let feed: Double
    public var id: String { name }
    public static let all: [CrossfeedPreset] = [
        CrossfeedPreset(name: "Default (Bauer)", cutoff: 700, feed: 4.5),
        CrossfeedPreset(name: "Chu Moy", cutoff: 700, feed: 6.0),
        CrossfeedPreset(name: "Jan Meier", cutoff: 650, feed: 9.5),
        CrossfeedPreset(name: "Subtle", cutoff: 800, feed: 2.5),
    ]
}

public struct Preset: Codable, Identifiable, Hashable {
    public var id = UUID()
    public var name: String
    public var eq: EQSnapshot
    public var isBuiltIn = false

    public init(id: UUID = UUID(), name: String, eq: EQSnapshot, isBuiltIn: Bool = false) {
        self.id = id; self.name = name; self.eq = eq; self.isBuiltIn = isBuiltIn
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.value(.id, UUID()); name = c.value(.name, "Preset"); eq = c.value(.eq, EQSnapshot()); isBuiltIn = false
    }
}

public struct AppVolume: Codable, Hashable {
    public var gain: Double = 1
    public var muted = false
    public init(gain: Double = 1, muted: Bool = false) { self.gain = gain; self.muted = muted }
    public var isDefault: Bool { gain == 1 && !muted }
    public var effectiveGain: Float { muted ? 0 : Float(gain) }
}

// MARK: - Formatting

public enum Format {
    static func trimmed(_ s: String) -> String {
        guard s.contains(".") else { return s }
        var t = s
        while t.hasSuffix("0") { t.removeLast() }
        if t.hasSuffix(".") { t.removeLast() }
        return t
    }

    public static func frequency(_ f: Double) -> String {
        if f >= 1000 {
            let k = f / 1000
            return trimmed(String(format: k >= 10 ? "%.1f" : "%.2f", k)) + " kHz"
        }
        if f >= 100 { return String(format: "%.0f Hz", f) }
        return trimmed(String(format: "%.1f", f)) + " Hz"
    }

    public static func shortFrequency(_ f: Double) -> String {
        if f >= 1000 {
            let k = f / 1000
            return k == k.rounded() ? "\(Int(k))k" : String(format: "%.1fk", k)
        }
        return f == f.rounded() ? "\(Int(f))" : String(format: "%.1f", f)
    }

    public static func gain(_ g: Double) -> String {
        let v = abs(g) < 0.05 ? 0 : g
        return String(format: "%+.1f dB", v)
    }

    public static func sampleRate(_ sr: Double) -> String {
        let k = sr / 1000
        return k == k.rounded() ? "\(Int(k)) kHz" : String(format: "%.1f kHz", k)
    }
}
