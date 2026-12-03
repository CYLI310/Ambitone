import CoreAudio
import Foundation

/// A physical stream format the device's DAC can run at (bit depth / sample format).
public struct PhysicalFormat: Hashable, Identifiable {
    public let asbd: AudioStreamBasicDescription
    public var id: String { "\(bitsPerChannel)-\(isFloat)-\(channels)-\(isNonMixable)" }
    public var bitsPerChannel: Int { Int(asbd.mBitsPerChannel) }
    public var isFloat: Bool { asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0 }
    public var channels: Int { Int(asbd.mChannelsPerFrame) }
    public var isNonMixable: Bool { asbd.mFormatFlags & kAudioFormatFlagIsNonMixable != 0 }
    public var label: String {
        let kind = isFloat ? "float" : "integer"
        return "\(bitsPerChannel)-bit \(kind)"
    }

    public static func == (a: PhysicalFormat, b: PhysicalFormat) -> Bool { a.id == b.id }
    public func hash(into h: inout Hasher) { h.combine(id) }
}

public struct AudioDeviceInfo: Identifiable, Hashable, Sendable {
    public let id: AudioObjectID
    public let uid: String
    public let name: String
    public let manufacturer: String
    public let transportType: UInt32
    public let outputChannels: Int
    public let nominalSampleRate: Double
    public let availableSampleRates: [Double]
    public let hasVolumeControl: Bool
    public let isAggregate: Bool

    public static func == (a: AudioDeviceInfo, b: AudioDeviceInfo) -> Bool {
        a.id == b.id && a.uid == b.uid && a.nominalSampleRate == b.nominalSampleRate && a.name == b.name
    }
    public func hash(into h: inout Hasher) { h.combine(id); h.combine(uid) }

    public var transportName: String {
        switch transportType {
        case kAudioDeviceTransportTypeBuiltIn: return "Built-in"
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth"
        case kAudioDeviceTransportTypeHDMI: return "HDMI"
        case kAudioDeviceTransportTypeDisplayPort: return "DisplayPort"
        case kAudioDeviceTransportTypeAirPlay: return "AirPlay"
        case kAudioDeviceTransportTypeThunderbolt: return "Thunderbolt"
        case kAudioDeviceTransportTypeFireWire: return "FireWire"
        case kAudioDeviceTransportTypePCI: return "PCI"
        case kAudioDeviceTransportTypeAggregate: return "Aggregate"
        case kAudioDeviceTransportTypeVirtual: return "Virtual"
        default: return "Other"
        }
    }

    /// Real hardware someone plugs in or pairs (as opposed to virtual, aggregate or AirPlay
    /// devices, which come and go on their own and never deserve a "new device" prompt).
    public var isHardwareOutput: Bool {
        switch transportType {
        case kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeBluetooth,
             kAudioDeviceTransportTypeBluetoothLE, kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort,
             kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypeFireWire, kAudioDeviceTransportTypePCI,
             kAudioDeviceTransportTypeAVB:
            return !isAggregate && !uid.hasPrefix(AudioDevices.ownUIDPrefix)
        default:
            return false
        }
    }

    public var symbolName: String {
        let lower = name.lowercased()
        if transportType == kAudioDeviceTransportTypeBluetooth || transportType == kAudioDeviceTransportTypeBluetoothLE {
            if lower.contains("airpods max") { return "airpodsmax" }
            if lower.contains("airpods pro") { return "airpodspro" }
            if lower.contains("airpods") { return "airpods" }
            return "headphones"
        }
        if lower.contains("headphone") { return "headphones" }
        if transportType == kAudioDeviceTransportTypeHDMI || transportType == kAudioDeviceTransportTypeDisplayPort { return "tv" }
        if transportType == kAudioDeviceTransportTypeAirPlay { return "airplayaudio" }
        if transportType == kAudioDeviceTransportTypeUSB || transportType == kAudioDeviceTransportTypeThunderbolt { return "hifispeaker" }
        if transportType == kAudioDeviceTransportTypeBuiltIn { return "laptopcomputer" }
        return "speaker.wave.2"
    }
}

public enum AudioDevices {
    public static let system = AudioObjectID(kAudioObjectSystemObject)
    public static let ownUIDPrefix = "com.openeq."

    public static var defaultOutputDeviceID: AudioObjectID {
        CAProperty.get(system, CAProperty.address(kAudioHardwarePropertyDefaultOutputDevice), as: AudioObjectID.self) ?? kAudioObjectUnknown
    }

    public static func allOutputDevices() -> [AudioDeviceInfo] {
        let ids = CAProperty.getArray(system, CAProperty.address(kAudioHardwarePropertyDevices), of: AudioObjectID.self)
        return ids.compactMap { info(for: $0) }.filter { $0.outputChannels > 0 && !$0.uid.hasPrefix(ownUIDPrefix) }
    }

    public static func device(uid: String) -> AudioObjectID? {
        allOutputDevices().first { $0.uid == uid }?.id
    }

    public static func info(for id: AudioObjectID) -> AudioDeviceInfo? {
        guard id != kAudioObjectUnknown,
              let uid = CAProperty.getString(id, CAProperty.address(kAudioDevicePropertyDeviceUID)) else { return nil }
        let name = CAProperty.getString(id, CAProperty.address(kAudioObjectPropertyName)) ?? "Unknown Device"
        let manufacturer = CAProperty.getString(id, CAProperty.address(kAudioObjectPropertyManufacturer)) ?? ""
        let transport = CAProperty.get(id, CAProperty.address(kAudioDevicePropertyTransportType), as: UInt32.self) ?? 0
        let outCh = CAProperty.bufferChannels(id, scope: kAudioObjectPropertyScopeOutput).reduce(0, +)
        let rate = CAProperty.get(id, CAProperty.address(kAudioDevicePropertyNominalSampleRate), as: Float64.self) ?? 0
        let ranges = CAProperty.getArray(id, CAProperty.address(kAudioDevicePropertyAvailableNominalSampleRates), of: AudioValueRange.self)
        return AudioDeviceInfo(id: id, uid: uid, name: name, manufacturer: manufacturer, transportType: transport,
                               outputChannels: outCh, nominalSampleRate: rate,
                               availableSampleRates: flatten(ranges), hasVolumeControl: hasVolume(id),
                               isAggregate: transport == kAudioDeviceTransportTypeAggregate)
    }

    static let standardRates: [Double] = [8000, 11025, 16000, 22050, 32000, 44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000, 705600, 768000]

    static func flatten(_ ranges: [AudioValueRange]) -> [Double] {
        var out = Set<Double>()
        for r in ranges {
            if r.mMinimum == r.mMaximum { out.insert(r.mMinimum) }
            else { for s in standardRates where s >= r.mMinimum && s <= r.mMaximum { out.insert(s) } }
        }
        return out.sorted()
    }

    static func hasVolume(_ id: AudioObjectID) -> Bool {
        for element: UInt32 in [kAudioObjectPropertyElementMain, 1, 2] {
            if CAProperty.isSettable(id, CAProperty.address(kAudioDevicePropertyVolumeScalar, scope: kAudioObjectPropertyScopeOutput, element: element)) { return true }
        }
        return false
    }

    /// Zero-based device channels carrying the stereo pair.
    public static func stereoChannels(_ id: AudioObjectID) -> (Int, Int) {
        let pair = CAProperty.getArray(id, CAProperty.address(kAudioDevicePropertyPreferredChannelsForStereo, scope: kAudioObjectPropertyScopeOutput), of: UInt32.self)
        let total = CAProperty.bufferChannels(id, scope: kAudioObjectPropertyScopeOutput).reduce(0, +)
        guard pair.count == 2, pair[0] >= 1, pair[1] >= 1, Int(pair[0]) <= total, Int(pair[1]) <= total else {
            return (0, total > 1 ? 1 : 0)
        }
        return (Int(pair[0]) - 1, Int(pair[1]) - 1)
    }

    @discardableResult
    public static func setSampleRate(_ id: AudioObjectID, _ rate: Double) -> OSStatus {
        CAProperty.set(id, CAProperty.address(kAudioDevicePropertyNominalSampleRate), Float64(rate))
    }

    // MARK: physical format (DAC bit depth)

    static func firstOutputStream(_ id: AudioObjectID) -> AudioObjectID? {
        CAProperty.getArray(id, CAProperty.address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput), of: AudioObjectID.self).first
    }

    public static func currentPhysicalFormat(_ id: AudioObjectID) -> PhysicalFormat? {
        guard let s = firstOutputStream(id),
              let asbd = CAProperty.get(s, CAProperty.address(kAudioStreamPropertyPhysicalFormat), as: AudioStreamBasicDescription.self) else { return nil }
        return PhysicalFormat(asbd: asbd)
    }

    /// Physical formats available at the device's current sample rate, best first.
    public static func availablePhysicalFormats(_ id: AudioObjectID) -> [PhysicalFormat] {
        guard let s = firstOutputStream(id) else { return [] }
        let rate = CAProperty.get(id, CAProperty.address(kAudioDevicePropertyNominalSampleRate), as: Float64.self) ?? 0
        let current = currentPhysicalFormat(id)
        let ranged = CAProperty.getArray(s, CAProperty.address(kAudioStreamPropertyAvailablePhysicalFormats), of: AudioStreamRangedDescription.self)
        var seen = Set<String>()
        var result: [PhysicalFormat] = []
        for r in ranged where r.mFormat.mFormatID == kAudioFormatLinearPCM {
            guard rate == 0 || (rate >= r.mSampleRateRange.mMinimum - 0.5 && rate <= r.mSampleRateRange.mMaximum + 0.5) else { continue }
            if let current, Int(r.mFormat.mChannelsPerFrame) != current.channels { continue }
            var asbd = r.mFormat
            if rate > 0 { asbd.mSampleRate = rate }
            let f = PhysicalFormat(asbd: asbd)
            if f.isNonMixable { continue }
            if seen.insert(f.id).inserted { result.append(f) }
        }
        return result.sorted { ($0.bitsPerChannel, $0.isFloat ? 0 : 1) > ($1.bitsPerChannel, $1.isFloat ? 0 : 1) }
    }

    @discardableResult
    public static func setPhysicalFormat(_ id: AudioObjectID, _ format: PhysicalFormat) -> OSStatus {
        guard let s = firstOutputStream(id) else { return kAudioHardwareBadStreamError }
        return CAProperty.set(s, CAProperty.address(kAudioStreamPropertyPhysicalFormat), format.asbd)
    }

    // MARK: volume

    public static func volume(_ id: AudioObjectID) -> Float? {
        for element: UInt32 in [kAudioObjectPropertyElementMain, 1] {
            let a = CAProperty.address(kAudioDevicePropertyVolumeScalar, scope: kAudioObjectPropertyScopeOutput, element: element)
            if CAProperty.has(id, a), let v = CAProperty.get(id, a, as: Float32.self) { return v }
        }
        return nil
    }

    /// Sets the hardware volume (0...1) on the master control, or on each channel when the device
    /// only has per-channel controls. Returns false when the device has no volume control.
    @discardableResult
    public static func setVolume(_ id: AudioObjectID, _ value: Float) -> Bool {
        let v = max(0, min(1, value))
        let main = CAProperty.address(kAudioDevicePropertyVolumeScalar, scope: kAudioObjectPropertyScopeOutput)
        if CAProperty.isSettable(id, main) { return CAProperty.set(id, main, Float32(v)) == noErr }
        var any = false
        let channels = max(2, CAProperty.bufferChannels(id, scope: kAudioObjectPropertyScopeOutput).reduce(0, +))
        for ch in 1...UInt32(channels) {
            let a = CAProperty.address(kAudioDevicePropertyVolumeScalar, scope: kAudioObjectPropertyScopeOutput, element: ch)
            if CAProperty.isSettable(id, a), CAProperty.set(id, a, Float32(v)) == noErr { any = true }
        }
        return any
    }

    // MARK: system output

    @discardableResult
    public static func setDefaultOutputDevice(_ id: AudioObjectID) -> OSStatus {
        CAProperty.set(system, CAProperty.address(kAudioHardwarePropertyDefaultOutputDevice), id)
    }
}

// MARK: - Processes (for the per-app mixer)

public struct AudioProcessInfo: Identifiable, Hashable {
    public let id: AudioObjectID
    public let pid: pid_t
    public let bundleID: String
    public let isRunningOutput: Bool
}

public enum AudioProcesses {
    public static func all() -> [AudioProcessInfo] {
        let ids = CAProperty.getArray(AudioDevices.system, CAProperty.address(kAudioHardwarePropertyProcessObjectList), of: AudioObjectID.self)
        return ids.compactMap { id in
            guard let pid = CAProperty.get(id, CAProperty.address(kAudioProcessPropertyPID), as: pid_t.self) else { return nil }
            let bundle = CAProperty.getString(id, CAProperty.address(kAudioProcessPropertyBundleID)) ?? ""
            let running = (CAProperty.get(id, CAProperty.address(kAudioProcessPropertyIsRunningOutput), as: UInt32.self) ?? 0) != 0
            return AudioProcessInfo(id: id, pid: pid, bundleID: bundle, isRunningOutput: running)
        }
    }

    public static func processObject(for pid: pid_t) -> AudioObjectID? {
        let obj = CAProperty.get(AudioDevices.system, CAProperty.address(kAudioHardwarePropertyTranslatePIDToProcessObject), qualifier: pid, as: AudioObjectID.self)
        guard let obj, obj != kAudioObjectUnknown else { return nil }
        return obj
    }
}
