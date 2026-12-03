import Foundation

/// "System Audio Recording" permission (TCC service kTCCServiceAudioCapture), required to read a
/// Core Audio process tap. Apple does not expose a public query API, so — like Apple's own sample
/// tools and other open-source tap clients — this looks the TCC functions up at runtime and
/// degrades to `.unknown` if they are unavailable.
public enum AudioCapturePermission {
    public enum Status: Equatable { case authorized, denied, unknown }

    private typealias PreflightFn = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias RequestFn = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void

    private static let service = "kTCCServiceAudioCapture" as CFString
    private static let handle: UnsafeMutableRawPointer? = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)

    public static var status: Status {
        guard let handle, let sym = dlsym(handle, "TCCAccessPreflight") else { return .unknown }
        let fn = unsafeBitCast(sym, to: PreflightFn.self)
        switch fn(service, nil) {
        case 0: return .authorized
        case 1: return .denied
        default: return .unknown
        }
    }

    /// Shows the system prompt if the user has not decided yet. Completion runs on the main queue.
    public static func request(_ completion: @escaping (Bool) -> Void) {
        guard let handle, let sym = dlsym(handle, "TCCAccessRequest") else {
            DispatchQueue.main.async { completion(true) }   // let the HAL prompt on first use
            return
        }
        let fn = unsafeBitCast(sym, to: RequestFn.self)
        fn(service, nil) { granted in DispatchQueue.main.async { completion(granted) } }
    }

    public static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!
}
