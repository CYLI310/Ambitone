import CoreAudio
import Foundation
import OpenEQCore

/// One application that gets its own tap (and therefore its own volume) in the mixer.
public struct AppTapRequest: Hashable, Sendable {
    public let bundleID: String
    public let processes: [AudioObjectID]
    public var gain: Float
    public init(bundleID: String, processes: [AudioObjectID], gain: Float) {
        self.bundleID = bundleID; self.processes = processes; self.gain = gain
    }
}

/// Captures everything that is about to be played on an output device, runs it through the
/// OpenEQ DSP engine and plays the result on that same device.
///
/// How it works (no kernel extension, no virtual driver, no admin rights):
///  1. A Core Audio *process tap* is created on the output device's stream, excluding OpenEQ
///     itself. Its mute behaviour is "muted when tapped": while we read it, the original audio no
///     longer reaches the speakers, and the moment we stop (or crash) it plays normally again.
///  2. Apps with a custom volume get their own taps so they can be mixed at their own level.
///  3. A private aggregate device combines the taps (inputs) with the real device (output) on a
///     single clock, so one IOProc reads, processes and writes each cycle with zero added buffering.
///
/// Threading: `start` and `stop` talk to the audio server and can take hundreds of milliseconds,
/// so callers run them on one serial background queue (never the main thread). `setParams` and
/// `setInputGain` are lock-free / atomic and may be called from any thread at any time.
public final class AudioTapEngine: @unchecked Sendable {
    public enum DeviceEvent: Sendable { case sampleRateChanged, layoutChanged, deviceDied, overload }

    /// What a successful `start` set up. Immutable, so it can be handed to the UI thread.
    public struct Session: Sendable {
        public let device: AudioDeviceInfo
        public let sampleRate: Double
        public let tapChannels: Int
        public let bufferFrames: UInt32
        /// bundle ID -> process objects that are individually tapped (for change detection)
        public let appSignature: [String: [AudioObjectID]]
        /// bundle ID -> engine input index (for `setInputGain`)
        public let appInputs: [String: Int32]
    }

    public let core: OpaquePointer
    /// Called on the main queue.
    public var onDeviceEvent: ((DeviceEvent) -> Void)?

    private var mainTap = AudioObjectID(kAudioObjectUnknown)
    private var appTaps: [AudioObjectID] = []
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private let listeners = CAListenerBag()

    public init() {
        core = oeq_engine_create()
    }

    deinit {
        teardown()
        oeq_engine_destroy(core)
    }

    public func setParams(_ params: inout oeq_params) {
        oeq_engine_set_params(core, &params)
    }

    /// Listener head orientation for spatial audio (radians; thread-safe, any thread).
    public func setHeadOrientation(yaw: Float, pitch: Float, roll: Float) {
        oeq_engine_set_head_orientation(core, yaw, pitch, roll)
    }

    public func setInputGain(_ input: Int32, _ gain: Float) {
        oeq_engine_set_input_gain(core, input, gain)
    }

    /// Tears down any previous session and starts processing on `deviceID`. Blocking.
    public func start(deviceID: AudioObjectID, apps: [AppTapRequest], preferredBufferFrames: UInt32? = nil) throws -> Session {
        teardown()
        do {
            return try build(deviceID: deviceID, apps: apps, preferredBufferFrames: preferredBufferFrames)
        } catch {
            teardown()
            throw error
        }
    }

    /// Blocking.
    public func stop() {
        teardown()
    }

    // MARK: - Build / teardown

    private func makeTap(processes: [AudioObjectID], excluding: Bool, deviceUID: String, name: String) throws -> (AudioObjectID, String) {
        let desc = excluding
            ? CATapDescription(excludingProcesses: processes, deviceUID: deviceUID, stream: 0)
            : CATapDescription(processes: processes, deviceUID: deviceUID, stream: 0)
        desc.name = name
        desc.uuid = UUID()
        desc.muteBehavior = .mutedWhenTapped
        desc.isPrivate = true
        var tap = AudioObjectID(kAudioObjectUnknown)
        let err = AudioHardwareCreateProcessTap(desc, &tap)
        guard err == noErr, tap != kAudioObjectUnknown else {
            throw CoreAudioError("Could not create the audio tap", err)
        }
        return (tap, desc.uuid.uuidString)
    }

    private func build(deviceID: AudioObjectID, apps: [AppTapRequest], preferredBufferFrames: UInt32?) throws -> Session {
        guard let info = AudioDevices.info(for: deviceID), info.outputChannels > 0 else {
            throw CoreAudioError("The selected output device is not available")
        }

        // Never capture ourselves (that would be a feedback loop).
        var excluded: [AudioObjectID] = []
        if let me = AudioProcesses.processObject(for: getpid()) { excluded.append(me) }
        let individually = apps.filter { !$0.processes.isEmpty }
        for app in individually { excluded.append(contentsOf: app.processes) }

        let (tap, tapUID) = try makeTap(processes: excluded, excluding: true, deviceUID: info.uid, name: "OpenEQ System Tap")
        mainTap = tap
        var tapChannels = 2

        var tapList: [[String: Any]] = [[kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: false]]
        var signature: [String: [AudioObjectID]] = [:]
        for app in individually {
            let (t, uid) = try makeTap(processes: app.processes, excluding: false, deviceUID: info.uid, name: "OpenEQ \(app.bundleID)")
            appTaps.append(t)
            tapList.append([kAudioSubTapUIDKey: uid, kAudioSubTapDriftCompensationKey: false])
            signature[app.bundleID] = app.processes.sorted()
        }

        // Tap format sanity check: we read float32 interleaved.
        if let fmt = CAProperty.get(mainTap, CAProperty.address(kAudioTapPropertyFormat), as: AudioStreamBasicDescription.self) {
            guard fmt.mFormatID == kAudioFormatLinearPCM, fmt.mFormatFlags & kAudioFormatFlagIsFloat != 0, fmt.mBitsPerChannel == 32 else {
                throw CoreAudioError("Unsupported tap format")
            }
            tapChannels = Int(fmt.mChannelsPerFrame)
        }

        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "OpenEQ",
            kAudioAggregateDeviceUIDKey: AudioDevices.ownUIDPrefix + "aggregate." + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: info.uid,
            kAudioAggregateDeviceClockDeviceKey: info.uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: info.uid]],
            kAudioAggregateDeviceTapListKey: tapList,
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        let aggErr = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &agg)
        guard aggErr == noErr, agg != kAudioObjectUnknown else {
            throw CoreAudioError("Could not create the processing device", aggErr)
        }
        aggregate = agg

        // Wait for the tap streams to be published on the aggregate (normally immediate).
        let tapCount = 1 + appTaps.count
        var inputBuffers = CAProperty.bufferChannels(aggregate, scope: kAudioObjectPropertyScopeInput)
        var tries = 0
        while inputBuffers.count < tapCount && tries < 50 {
            usleep(10_000)
            inputBuffers = CAProperty.bufferChannels(aggregate, scope: kAudioObjectPropertyScopeInput)
            tries += 1
        }
        guard inputBuffers.count >= tapCount else {
            throw CoreAudioError("The audio tap did not come online")
        }
        // Taps follow the sub-device's own input streams, in tap-list order.
        let first = inputBuffers.count - tapCount
        var indices = (0..<tapCount).map { Int32(first + $0) }

        if let frames = preferredBufferFrames, frames > 0 {
            CAProperty.set(aggregate, CAProperty.address(kAudioDevicePropertyBufferFrameSize), UInt32(frames))
        }
        let bufferFrames = CAProperty.get(aggregate, CAProperty.address(kAudioDevicePropertyBufferFrameSize), as: UInt32.self) ?? 0
        let sampleRate = CAProperty.get(aggregate, CAProperty.address(kAudioDevicePropertyNominalSampleRate), as: Float64.self) ?? info.nominalSampleRate
        let (stl, str) = AudioDevices.stereoChannels(info.id)

        oeq_engine_configure(core, sampleRate, Int32(tapCount), &indices, Int32(stl), Int32(str))
        oeq_engine_set_input_gain(core, 0, 1.0)
        var appInputs: [String: Int32] = [:]
        for (i, app) in individually.enumerated() {
            appInputs[app.bundleID] = Int32(i + 1)
            oeq_engine_set_input_gain(core, Int32(i + 1), app.gain)
        }

        var proc: AudioDeviceIOProcID?
        let procErr = AudioDeviceCreateIOProcID(aggregate, oeq_engine_ioproc, UnsafeMutableRawPointer(core), &proc)
        guard procErr == noErr, let proc else { throw CoreAudioError("Could not create the audio callback", procErr) }
        ioProc = proc
        let startErr = AudioDeviceStart(aggregate, proc)
        guard startErr == noErr else { throw CoreAudioError("Could not start audio", startErr) }

        // These notifications also fire spuriously (e.g. when our aggregate attaches to the
        // device), so only report a change that actually happened.
        let dev = info.id
        let runningRate = sampleRate
        let runningChannels = info.outputChannels
        listeners.add(dev, CAProperty.address(kAudioDevicePropertyNominalSampleRate)) { [weak self] in
            let rate = CAProperty.get(dev, CAProperty.address(kAudioDevicePropertyNominalSampleRate), as: Float64.self) ?? 0
            if rate > 0, abs(rate - runningRate) > 0.5 { self?.onDeviceEvent?(.sampleRateChanged) }
        }
        listeners.add(dev, CAProperty.address(kAudioDevicePropertyDeviceIsAlive)) { [weak self] in
            let alive = CAProperty.get(dev, CAProperty.address(kAudioDevicePropertyDeviceIsAlive), as: UInt32.self) ?? 0
            if alive == 0 { self?.onDeviceEvent?(.deviceDied) }
        }
        listeners.add(dev, CAProperty.address(kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeOutput)) { [weak self] in
            let channels = CAProperty.bufferChannels(dev, scope: kAudioObjectPropertyScopeOutput).reduce(0, +)
            if channels != runningChannels { self?.onDeviceEvent?(.layoutChanged) }
        }
        listeners.add(aggregate, CAProperty.address(kAudioDeviceProcessorOverload)) { [weak self] in self?.onDeviceEvent?(.overload) }

        return Session(device: info, sampleRate: sampleRate, tapChannels: tapChannels, bufferFrames: bufferFrames,
                       appSignature: signature, appInputs: appInputs)
    }

    private func teardown() {
        listeners.removeAll()
        if let proc = ioProc {
            AudioDeviceStop(aggregate, proc)
            AudioDeviceDestroyIOProcID(aggregate, proc)
            ioProc = nil
        }
        if aggregate != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregate)
            aggregate = AudioObjectID(kAudioObjectUnknown)
        }
        for t in appTaps { AudioHardwareDestroyProcessTap(t) }
        appTaps.removeAll()
        if mainTap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(mainTap)
            mainTap = AudioObjectID(kAudioObjectUnknown)
        }
    }
}
