import CoreAudio
import Foundation

/// Silences every app on every output device, instantly, while engaged.
///
/// Used by the output guard: when a device is plugged in or disappears, macOS moves apps to
/// another output immediately, often at that device's full volume. The silencer is a global
/// process tap (all processes except OpenEQ) whose mute behaviour is `.muted`, so the audio
/// server drops their output before it reaches any hardware. Nothing is read from it.
///
/// It fails safe: the tap belongs to this process, so if OpenEQ quits or crashes the audio
/// server removes it and sound returns.
public final class AudioSilencer {
    private var tap = AudioObjectID(kAudioObjectUnknown)

    public init() {}

    deinit { release() }

    public var isEngaged: Bool { tap != kAudioObjectUnknown }

    @discardableResult
    public func engage() -> Bool {
        guard tap == kAudioObjectUnknown else { return true }
        var excluded: [AudioObjectID] = []
        if let me = AudioProcesses.processObject(for: getpid()) { excluded.append(me) }
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        desc.name = "OpenEQ Output Guard"
        desc.uuid = UUID()
        desc.isPrivate = true
        desc.muteBehavior = .muted
        var t = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateProcessTap(desc, &t) == noErr, t != kAudioObjectUnknown else { return false }
        tap = t
        return true
    }

    public func release() {
        guard tap != kAudioObjectUnknown else { return }
        AudioHardwareDestroyProcessTap(tap)
        tap = AudioObjectID(kAudioObjectUnknown)
    }
}
