import CoreAudio
import Foundation

/// Thin, typed helpers around the Core Audio HAL property API.
public enum CAProperty {
    public static func address(_ selector: AudioObjectPropertySelector,
                               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                               element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    public static func has(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var a = address
        return AudioObjectHasProperty(object, &a)
    }

    public static func isSettable(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var a = address
        var settable: DarwinBoolean = false
        guard AudioObjectHasProperty(object, &a) else { return false }
        return AudioObjectIsPropertySettable(object, &a, &settable) == noErr && settable.boolValue
    }

    public static func get<T>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, as type: T.Type = T.self) -> T? {
        var a = address
        var size = UInt32(MemoryLayout<T>.size)
        let ptr = UnsafeMutableRawPointer.allocate(byteCount: MemoryLayout<T>.size, alignment: MemoryLayout<T>.alignment)
        defer { ptr.deallocate() }
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, ptr) == noErr else { return nil }
        return ptr.load(as: T.self)
    }

    public static func get<T, Q>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, qualifier: Q, as type: T.Type = T.self) -> T? {
        var a = address
        var q = qualifier
        var size = UInt32(MemoryLayout<T>.size)
        let ptr = UnsafeMutableRawPointer.allocate(byteCount: MemoryLayout<T>.size, alignment: MemoryLayout<T>.alignment)
        defer { ptr.deallocate() }
        let err = withUnsafeMutablePointer(to: &q) { qp in
            AudioObjectGetPropertyData(object, &a, UInt32(MemoryLayout<Q>.size), qp, &size, ptr)
        }
        guard err == noErr else { return nil }
        return ptr.load(as: T.self)
    }

    public static func getArray<T>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, of type: T.Type = T.self) -> [T] {
        var a = address
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<T>.stride
        guard count > 0 else { return [] }
        let ptr = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<T>.alignment)
        defer { ptr.deallocate() }
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, ptr) == noErr else { return [] }
        let typed = ptr.bindMemory(to: T.self, capacity: count)
        return Array(UnsafeBufferPointer(start: typed, count: Int(size) / MemoryLayout<T>.stride))
    }

    public static func getString(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> String? {
        var a = address
        var ref: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &ref) == noErr, let ref else { return nil }
        return ref.takeRetainedValue() as String
    }

    @discardableResult
    public static func set<T>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, _ value: T) -> OSStatus {
        var a = address
        var v = value
        return withUnsafeMutablePointer(to: &v) { vp in
            AudioObjectSetPropertyData(object, &a, 0, nil, UInt32(MemoryLayout<T>.size), vp)
        }
    }

    /// Channels per buffer of a device's stream configuration in the given scope.
    public static func bufferChannels(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> [Int] {
        var a = address(kAudioDevicePropertyStreamConfiguration, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &a, 0, nil, &size, raw) == noErr else { return [] }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.map { Int($0.mNumberChannels) }
    }
}

/// Keeps Core Audio property listener blocks alive and removes them on demand.
public final class CAListenerBag {
    private var entries: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private let queue: DispatchQueue

    public init(queue: DispatchQueue = .main) { self.queue = queue }

    public func add(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, _ handler: @escaping () -> Void) {
        var a = address
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        if AudioObjectAddPropertyListenerBlock(object, &a, queue, block) == noErr {
            entries.append((object, address, block))
        }
    }

    public func removeAll() {
        for (object, address, block) in entries {
            var a = address
            AudioObjectRemovePropertyListenerBlock(object, &a, queue, block)
        }
        entries.removeAll()
    }

    deinit { removeAll() }
}

public struct CoreAudioError: LocalizedError, Equatable {
    public let message: String
    public let status: OSStatus
    public init(_ message: String, _ status: OSStatus = noErr) { self.message = message; self.status = status }
    public var errorDescription: String? {
        status == noErr ? message : "\(message) (\(CoreAudioError.fourCC(status)))"
    }
    public static func fourCC(_ s: OSStatus) -> String {
        let n = UInt32(bitPattern: s)
        let chars = [24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((n >> UInt32($0)) & 0xFF))) }
        let printable = chars.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == " " || $0 == "!" || $0 == "?") }
        return printable ? "'\(String(chars))'" : "\(s)"
    }
}
