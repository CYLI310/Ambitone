import CoreMotion
import Foundation
import IOKit.hid
import os
import simd
import OpenEQKit

/// Follows the listener's head and feeds the orientation straight to the audio engine, so the
/// virtual speakers stay put when the head turns. Two kinds of headphones are supported:
///
/// - **Apple and Beats** (AirPods Pro/Max/3rd generation and later, Beats with motion sensors)
///   through Core Motion.
/// - **Sony** (WH-1000XM5/XM6, WF-1000XM5/XM6, ULT WEAR, LinkBuds S, ...) and any other headset that
///   implements Android's standard head-tracker sensor over Bluetooth HID. See
///   `AndroidHeadTrackerHID` at the end of this file.
///
/// Motion arrives on background threads and goes to the engine through atomics; the UI only gets
/// a throttled copy. Slow drift (and turning your whole body) is taken out by gently re-centering
/// while the head is still, like Apple's spatial audio does.
@MainActor
@Observable
final class HeadTracker: NSObject {
    enum State: Equatable {
        case off                    // tracking not wanted (spatial off, speakers mode or toggle off)
        case waiting                // wanted, no supported headphones connected
        case tracking
        case denied                 // Motion & Fitness permission refused (Apple headphones)
        case needsInputMonitoring   // Sony headphones found, but macOS blocks reading their sensor
    }

    /// Which sensor feeds the scene.
    enum Source: Equatable, Sendable { case apple, android }

    private(set) var state = State.off
    /// Name of the headset being tracked, when it reports one (Sony headsets do, Core Motion doesn't).
    private(set) var deviceName: String?
    var autoRecenter = true {
        didSet { let on = autoRecenter; motion.withLock { $0.autoRecenter = on } }
    }

    @ObservationIgnored private let manager = CMHeadphoneMotionManager()
    @ObservationIgnored private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "io.github.openeq.headtracking"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInteractive
        return q
    }()
    @ObservationIgnored private let motion = OSAllocatedUnfairLock(initialState: MotionState())
    @ObservationIgnored private var wanted = false
    @ObservationIgnored private var staleTimer: Timer?
    @ObservationIgnored private weak var engine: AudioTapEngine?
    @ObservationIgnored private weak var live: LiveData?
    @ObservationIgnored private var hid: AndroidHeadTrackerHID?
    @ObservationIgnored private var appleDenied = false
    @ObservationIgnored private var hidNeedsPermission = false
    @ObservationIgnored private var hidDeviceName: String?

    /// Mutable state of the motion handlers (runs on the sensor threads, under `motion`).
    private struct MotionState {
        var active = false           // false once tracking stops, so late samples are dropped
        var recenterGeneration = 1   // bumped to make every sensor take a new reference
        var autoRecenter = true

        // Shared by both sensors.
        var source: Source?
        var drift = 0.0              // yaw offset removed by auto-recentering (radians)
        var lastYaw = 0.0
        var stillFor = 0.0           // seconds the head has been (nearly) still
        var lastTime: TimeInterval = 0
        var lastUI: TimeInterval = 0
        var lastUpdate: TimeInterval = 0

        // Core Motion
        var appleReference: CMAttitude?
        var appleGeneration = 0

        // Android head tracker (quaternions map head-frame vectors into the headset's reference frame)
        var hidCenter = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        var hidFiltered = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        var hidRelative = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        var hidLastRaw: simd_quatd?
        var hidLastTime: TimeInterval = 0
        var hidGeneration = 0
        var hidResetCounter: Int?
    }

    func attach(engine: AudioTapEngine, live: LiveData) {
        self.engine = engine
        self.live = live
        manager.delegate = self
    }

    /// Starts or stops tracking. Call whenever the spatial settings change.
    func setWanted(_ want: Bool) {
        guard want != wanted else { return }
        wanted = want
        want ? start() : stop()
    }

    func recenter() {
        motion.withLock {
            $0.recenterGeneration += 1
            $0.drift = 0
            $0.stillFor = 0
        }
    }

    private func start() {
        let auto = autoRecenter
        motion.withLock { $0 = MotionState(active: true, autoRecenter: auto) }
        appleDenied = false
        hidNeedsPermission = false
        hidDeviceName = nil
        deviceName = nil
        state = .waiting
        startApple()
        startAndroid()
        refreshState()
        staleTimer?.invalidate()
        staleTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkStale() }
        }
    }

    private func stop() {
        motion.withLock { $0.active = false }
        manager.stopDeviceMotionUpdates()
        hid?.stop()
        hid = nil
        staleTimer?.invalidate()
        staleTimer = nil
        engine?.setHeadOrientation(yaw: 0, pitch: 0, roll: 0)
        live?.head = .zero
        deviceName = nil
        state = .off
    }

    // MARK: Apple and Beats (Core Motion)

    private func startApple() {
        guard manager.isDeviceMotionAvailable else { return }
        switch CMHeadphoneMotionManager.authorizationStatus() {
        case .denied, .restricted:
            appleDenied = true
            return
        default: break
        }
        let engine = self.engine
        let lock = motion
        manager.startDeviceMotionUpdates(to: queue) { [weak self] m, error in
            guard let m else {
                if error != nil { Task { @MainActor in self?.motionFailed() } }
                return
            }
            let sample: (Double, Double, Double, Bool)? = lock.withLock { s in
                guard let o = Self.appleOrientation(from: m, state: &s) else { return nil }
                engine?.setHeadOrientation(yaw: Float(o.0), pitch: Float(o.1), roll: Float(o.2))
                return o
            }
            guard let (yaw, pitch, roll, publish) = sample else { return }
            if publish {
                Task { @MainActor in self?.publish(.apple, yaw: yaw, pitch: pitch, roll: roll) }
            }
        }
    }

    private func motionFailed() {
        guard wanted else { return }
        if CMHeadphoneMotionManager.authorizationStatus() == .denied {
            manager.stopDeviceMotionUpdates()
            appleDenied = true
            refreshState()
        }
    }

    // MARK: Sony and other Android head trackers (Bluetooth HID)

    private func startAndroid() {
        let engine = self.engine
        let lock = motion
        let tracker = AndroidHeadTrackerHID(
            onSample: { [weak self] rotation, gyroSpeed, resetCounter in
                let now = ProcessInfo.processInfo.systemUptime
                let sample: (Double, Double, Double, Bool)? = lock.withLock { s in
                    guard let o = Self.androidOrientation(rotation, gyroSpeed: gyroSpeed, resetCounter: resetCounter,
                                                          time: now, state: &s) else { return nil }
                    engine?.setHeadOrientation(yaw: Float(o.0), pitch: Float(o.1), roll: Float(o.2))
                    return o
                }
                guard let (yaw, pitch, roll, publish) = sample else { return }
                if publish {
                    Task { @MainActor in self?.publish(.android, yaw: yaw, pitch: pitch, roll: roll) }
                }
            },
            onEvent: { [weak self] event in
                Task { @MainActor in self?.androidEvent(event) }
            })
        hid = tracker
        tracker.start()
    }

    private func androidEvent(_ event: AndroidHeadTrackerHID.Event) {
        guard wanted else { return }
        switch event {
        case .connected(let name):
            hidDeviceName = name
            recenter()
        case .disconnected:
            hidDeviceName = nil
            hidNeedsPermission = false
            if motion.withLock({ $0.source }) == .android { centerScene() }
        case .needsPermission:
            hidNeedsPermission = true
        }
        refreshState()
    }

    // MARK: State

    private func publish(_ source: Source, yaw: Double, pitch: Double, roll: Double) {
        guard wanted else { return }
        if state != .tracking { state = .tracking }
        if source == .android { hidNeedsPermission = false }   // reading works after all
        let name = source == .android ? hidDeviceName : nil
        if deviceName != name { deviceName = name }
        live?.head = HeadOrientation(yaw: yaw, pitch: pitch, roll: roll)
    }

    /// The state to show while no head motion is arriving.
    private func refreshState() {
        guard wanted, state != .tracking else { return }
        state = hidNeedsPermission ? .needsInputMonitoring : appleDenied ? .denied : .waiting
    }

    private func checkStale() {
        guard wanted, state == .tracking else { return }
        let last = motion.withLock { $0.lastUpdate }
        if ProcessInfo.processInfo.systemUptime - last > 1.5 { centerScene() }
    }

    /// Headphones gone or taken off: return to a centered scene and wait.
    private func centerScene() {
        engine?.setHeadOrientation(yaw: 0, pitch: 0, roll: 0)
        live?.head = .zero
        motion.withLock { $0.source = nil }
        recenter()
        deviceName = nil
        state = .waiting
        refreshState()
    }

    // MARK: Orientation math (sensor threads)

    /// Head orientation relative to the reference, in the engine's convention
    /// (yaw > 0 = turned right, pitch > 0 = looking up, roll > 0 = right ear down).
    nonisolated private static func appleOrientation(from m: CMDeviceMotion, state s: inout MotionState)
        -> (Double, Double, Double, Bool)? {
        guard s.active else { return nil }
        let attitude = m.attitude
        if s.appleGeneration != s.recenterGeneration || s.appleReference == nil {
            s.appleReference = attitude.copy() as? CMAttitude
            s.appleGeneration = s.recenterGeneration
        }
        if let ref = s.appleReference { attitude.multiply(byInverseOf: ref) }
        // Core Motion's yaw grows counter-clockwise seen from above (turning left).
        return finish(.apple, yaw: -attitude.yaw, pitch: attitude.pitch, roll: attitude.roll, time: m.timestamp, state: &s)
    }

    /// `rotation` maps vectors in the Android head frame (x = right ear, y = nose, z = top of
    /// the head) into the headset's own reference frame.
    nonisolated private static func androidOrientation(_ rotation: simd_quatd, gyroSpeed: Double?, resetCounter: Int?,
                                                       time now: TimeInterval, state s: inout MotionState)
        -> (Double, Double, Double, Bool)? {
        guard s.active else { return nil }
        if s.hidGeneration != s.recenterGeneration || s.hidLastRaw == nil {
            s.hidCenter = rotation
            s.hidFiltered = rotation
            s.hidGeneration = s.recenterGeneration
        } else if let reset = resetCounter, let previous = s.hidResetCounter, reset != previous {
            // The headset re-zeroed its reference frame: keep the head where it was relative to us.
            s.hidCenter = rotation * s.hidRelative.inverse
            s.hidFiltered = rotation
        }
        s.hidResetCounter = resetCounter

        // Adaptive smoothing (tuning from sony-head-tracker): steady while the head is still,
        // no lag when it moves fast.
        let dt = s.hidLastTime > 0 ? min(0.1, max(0.001, now - s.hidLastTime)) : 0.04
        let speed = gyroSpeed ?? s.hidLastRaw.map { angle(between: $0, rotation) / dt } ?? 0
        s.hidLastRaw = rotation
        s.hidLastTime = now
        let alpha = 0.18 + 0.82 * min(1, speed / 2.5)
        s.hidFiltered = simd_slerp(s.hidFiltered, rotation, alpha)

        let rel = s.hidCenter.inverse * s.hidFiltered
        s.hidRelative = rel
        let nose = rel.act(SIMD3(0, 1, 0)), rightEar = rel.act(SIMD3(1, 0, 0)), top = rel.act(SIMD3(0, 0, 1))
        let yaw = atan2(nose.x, nose.y)
        let pitch = asin(max(-1, min(1, nose.z)))
        let roll = atan2(-rightEar.z, top.z)
        return finish(.android, yaw: yaw, pitch: pitch, roll: roll, time: now, state: &s)
    }

    /// Common tail for both sensors: picks one sensor if two are connected, auto-recenters and
    /// throttles UI updates. Returns nil to drop the sample.
    nonisolated private static func finish(_ source: Source, yaw: Double, pitch: Double, roll: Double,
                                           time now: TimeInterval, state s: inout MotionState)
        -> (Double, Double, Double, Bool)? {
        let uptime = ProcessInfo.processInfo.systemUptime
        if let active = s.source, active != source, uptime - s.lastUpdate < 0.5 { return nil }
        if s.source != source {
            s.source = source
            s.lastTime = 0
            s.drift = 0
            s.stillFor = 0
        }
        s.lastUpdate = uptime
        let dt = s.lastTime > 0 ? min(0.2, max(0, now - s.lastTime)) : 0
        s.lastTime = now

        // Auto-recenter: after the head has been still for a few seconds, slowly move the
        // reference to where it is pointing, which removes gyro drift and follows the
        // listener when they turn their chair. Normal head movement is unaffected.
        let rate = dt > 0 ? abs(wrap(yaw - s.lastYaw)) / dt : 0
        s.lastYaw = yaw
        if s.autoRecenter {
            s.stillFor = rate < 0.25 ? s.stillFor + dt : 0
            if s.stillFor > 4 {
                let k = 1 - exp(-dt / 6)
                s.drift += wrap(yaw - s.drift) * k
            }
        } else {
            s.drift = 0
        }

        var publish = false
        if now - s.lastUI > 1.0 / 30 { s.lastUI = now; publish = true }
        return (wrap(yaw - s.drift), pitch, roll, publish)
    }

    nonisolated private static func angle(between a: simd_quatd, _ b: simd_quatd) -> Double {
        2 * acos(min(1, abs(simd_dot(a.vector, b.vector))))
    }

    nonisolated private static func wrap(_ a: Double) -> Double {
        var a = a.truncatingRemainder(dividingBy: 2 * .pi)
        if a > .pi { a -= 2 * .pi } else if a < -.pi { a += 2 * .pi }
        return a
    }
}

extension HeadTracker: CMHeadphoneMotionManagerDelegate {
    nonisolated func headphoneMotionManagerDidConnect(_ manager: CMHeadphoneMotionManager) {
        Task { @MainActor in
            guard self.wanted else { return }
            self.recenter()
        }
    }

    nonisolated func headphoneMotionManagerDidDisconnect(_ manager: CMHeadphoneMotionManager) {
        Task { @MainActor in
            guard self.wanted, self.motion.withLock({ $0.source }) == .apple else { return }
            self.centerScene()
        }
    }
}

struct HeadOrientation: Equatable {
    var yaw = 0.0, pitch = 0.0, roll = 0.0
    static let zero = HeadOrientation()
}

// MARK: - Android Head Tracker HID (Sony)

/// Reads the head tracker in Sony headphones (WH-1000XM5/XM6, WF-1000XM5/XM6, ULT WEAR, LinkBuds S,
/// ...) and any other headset that implements Android's standard head-tracker HID sensor.
///
/// Protocol handling follows sony-head-tracker by Nicholas Slattery and contributors (MIT License,
/// https://github.com/NicholasSlattery/sony-head-tracker), rewritten here in Swift:
///
/// - The headset exposes a HID custom sensor (usage page 0x20, usage 0xE1) whose sensor
///   description contains "#AndroidHeadTracker#". Nothing is matched by model name, vendor or
///   product ID, so new models that speak the protocol work too.
/// - The host switches the sensor on through feature reports: power state Full Power, reporting
///   state All Events and a report interval. Headsets differ in which of IOKit's two ways of
///   writing those they honor, so both are used: IOKit's element values, then the raw feature
///   reports patched bit by bit and read back.
/// - Input reports then carry the head orientation as a rotation vector (radians), the angular
///   velocity (rad/s) and a counter that increments when the headset re-zeros its reference.
///
/// Everything runs on a private thread with its own run loop. macOS may require Input Monitoring
/// permission to read the sensor.
private final class AndroidHeadTrackerHID: @unchecked Sendable {
    enum Event: Sendable {
        case connected(String)
        case disconnected
        case needsPermission
    }

    private enum Usage {
        static let sensorPage: UInt32 = 0x20
        static let customSensor: UInt32 = 0xE1
        static let sensorDescription: UInt32 = 0x0308
        static let reportInterval: UInt32 = 0x030E
        static let reportingStates: ClosedRange<UInt32> = 0x0840...0x0845
        static let reportingNone: UInt32 = 0x0840
        static let reportingAll: UInt32 = 0x0841
        static let powerStates: ClosedRange<UInt32> = 0x0850...0x0855
        static let powerFull: UInt32 = 0x0851
        static let powerOff: UInt32 = 0x0855
        static let rotation: UInt32 = 0x0544
        static let angularVelocity: UInt32 = 0x0545
        static let resetCounter: UInt32 = 0x0546
        static let angularVelocityVector: UInt32 = 0x0456
        static let marker = Data("#AndroidHeadTracker#".utf8)
    }

    /// One element of the HID report descriptor, as IOKit describes it.
    private struct Field {
        let element: IOHIDElement
        let page: UInt32, usage: UInt32, reportID: UInt32
        let count: Int, bits: Int
        let logicalMin: Int, logicalMax: Int, physicalMin: Int, physicalMax: Int, exponent: Int
        let isArray: Bool, isFeature: Bool

        init(_ e: IOHIDElement) {
            element = e
            page = IOHIDElementGetUsagePage(e)
            usage = IOHIDElementGetUsage(e)
            reportID = IOHIDElementGetReportID(e)
            isArray = IOHIDElementIsArray(e)
            isFeature = IOHIDElementGetType(e) == kIOHIDElementTypeFeature
            let count = Int(IOHIDElementGetReportCount(e)), size = Int(IOHIDElementGetReportSize(e))
            self.count = count
            // For a repeated (non-array) element IOKit reports the size of all values together.
            bits = !isArray && count > 1 && size % count == 0 ? size / count : size
            logicalMin = IOHIDElementGetLogicalMin(e)
            logicalMax = IOHIDElementGetLogicalMax(e)
            physicalMin = IOHIDElementGetPhysicalMin(e)
            physicalMax = IOHIDElementGetPhysicalMax(e)
            let nibble = Int(IOHIDElementGetUnitExponent(e) & 0x0F)
            exponent = nibble >= 8 ? nibble - 16 : nibble
        }

        /// Logical (raw) value to physical units, as the descriptor declares.
        func scale(_ raw: Int64) -> Double {
            if logicalMax == logicalMin || (physicalMin == 0 && physicalMax == 0) { return Double(raw) }
            let fraction = (Double(raw) - Double(logicalMin)) / (Double(logicalMax) - Double(logicalMin))
            return (Double(physicalMin) + fraction * Double(physicalMax - physicalMin)) * pow(10, Double(exponent))
        }

        /// Unpacks `count` little-endian bit fields from a value's bytes.
        func decode(_ bytes: UnsafePointer<UInt8>, length: Int) -> [Double] {
            guard bits > 0, bits <= 63 else { return [] }
            return (0..<count).map { i in
                var raw: UInt64 = 0
                for b in 0..<bits {
                    let bit = i * bits + b
                    guard bit / 8 < length else { break }
                    if (bytes[bit / 8] >> (bit % 8)) & 1 != 0 { raw |= 1 << UInt64(b) }
                }
                if logicalMin < 0 {
                    let sign: UInt64 = 1 << UInt64(bits - 1)
                    return scale(Int64(bitPattern: (raw ^ sign) &- sign))
                }
                return scale(Int64(bitPattern: raw))
            }
        }
    }

    private let onSample: @Sendable (simd_quatd, Double?, Int?) -> Void
    private let onEvent: @Sendable (Event) -> Void
    private let stopped = OSAllocatedUnfairLock(initialState: false)
    private let log = Logger(subsystem: "io.github.openeq.OpenEQ", category: "headtracker")

    // Only touched on the tracker thread.
    private var manager: IOHIDManager?
    private var runLoop: CFRunLoop?
    private var device: IOHIDDevice?
    private var inputs: [Field] = []
    private var features: [Field] = []
    private var reportBuffer: UnsafeMutablePointer<UInt8>?
    private var reportBufferSize = 0
    private var rawReportsSeen = false
    private var lastGyro: SIMD3<Double>?
    private var lastReset: Int?
    private var configuredAt: TimeInterval = 0
    private var lastSampleAt: TimeInterval = 0
    private var retries = 0

    init(onSample: @escaping @Sendable (simd_quatd, Double?, Int?) -> Void, onEvent: @escaping @Sendable (Event) -> Void) {
        self.onSample = onSample
        self.onEvent = onEvent
    }

    func start() {
        let thread = Thread { [self] in run() }
        thread.name = "io.github.openeq.android-head-tracker"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Switches the sensor off and ends the thread (within a quarter of a second).
    func stop() {
        stopped.withLock { $0 = true }
    }

    private var context: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }
    private static func instance(_ context: UnsafeMutableRawPointer?) -> AndroidHeadTrackerHID? {
        context.map { Unmanaged<AndroidHeadTrackerHID>.fromOpaque($0).takeUnretainedValue() }
    }
    private static var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func run() {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = manager
        let matching: [String: UInt32] = [kIOHIDDeviceUsagePageKey: Usage.sensorPage, kIOHIDDeviceUsageKey: Usage.customSensor]
        IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, device in
            AndroidHeadTrackerHID.instance(context)?.matched(device)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            AndroidHeadTrackerHID.instance(context)?.removed(device)
        }, context)
        guard let loop = CFRunLoopGetCurrent() else { return }
        runLoop = loop
        IOHIDManagerScheduleWithRunLoop(manager, loop, CFRunLoopMode.defaultMode.rawValue)
        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if result != kIOReturnSuccess { log.info("HID manager open returned \(Self.hex(result), privacy: .public)") }

        while !stopped.withLock({ $0 }) {
            CFRunLoopRunInMode(.defaultMode, 0.25, false)
            watchdog()
        }

        release(switchOff: true)
        IOHIDManagerRegisterDeviceMatchingCallback(manager, nil, nil)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, nil, nil)
        IOHIDManagerUnscheduleFromRunLoop(manager, loop, CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = nil
    }

    // MARK: Discovery

    private func matched(_ candidate: IOHIDDevice) {
        guard device == nil, IOHIDDeviceConformsTo(candidate, Usage.sensorPage, Usage.customSensor) else { return }
        let name = (IOHIDDeviceGetProperty(candidate, kIOHIDProductKey as CFString) as? String) ?? "Headphones"

        let access = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        if access != kIOHIDAccessTypeGranted {
            if access == kIOHIDAccessTypeUnknown { _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) }
            onEvent(.needsPermission)   // shown only until samples arrive
        }
        let opened = IOHIDDeviceOpen(candidate, IOOptionBits(kIOHIDOptionsTypeNone))
        guard opened == kIOReturnSuccess else {
            log.error("Could not open head tracker \(name, privacy: .public): \(Self.hex(opened), privacy: .public)")
            return
        }
        guard let elements = IOHIDDeviceCopyMatchingElements(candidate, nil, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement] else {
            IOHIDDeviceClose(candidate, IOOptionBits(kIOHIDOptionsTypeNone))
            return
        }
        let fields = elements.map(Field.init)
        guard hasMarker(candidate, fields) else {
            log.info("\(name, privacy: .public) has a custom sensor but no Android head tracker")
            IOHIDDeviceClose(candidate, IOOptionBits(kIOHIDOptionsTypeNone))
            return
        }

        device = candidate
        inputs = fields.filter { !$0.isFeature && $0.page == Usage.sensorPage }
        features = fields.filter(\.isFeature)
        let size = max(1, (IOHIDDeviceGetProperty(candidate, kIOHIDMaxInputReportSizeKey as CFString) as? Int) ?? 64)
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        reportBuffer = buffer
        reportBufferSize = size
        rawReportsSeen = false
        lastGyro = nil
        lastReset = nil
        IOHIDDeviceRegisterInputReportCallback(candidate, buffer, size, { context, result, _, type, reportID, _, _ in
            guard result == kIOReturnSuccess, type == kIOHIDReportTypeInput else { return }
            AndroidHeadTrackerHID.instance(context)?.inputReport(reportID)
        }, context)
        IOHIDDeviceRegisterInputValueCallback(candidate, { context, result, _, value in
            guard result == kIOReturnSuccess else { return }
            AndroidHeadTrackerHID.instance(context)?.inputValue(value)
        }, context)
        if let runLoop { IOHIDDeviceScheduleWithRunLoop(candidate, runLoop, CFRunLoopMode.defaultMode.rawValue) }

        let configured = configure(on: true)
        configuredAt = Self.uptime
        lastSampleAt = 0
        retries = 0
        log.notice("Head tracker \(name, privacy: .public) connected, sensor configuration \(configured ? "accepted" : "unconfirmed", privacy: .public)")
        onEvent(.connected(name))
    }

    private func removed(_ gone: IOHIDDevice) {
        guard let current = device, current == gone else { return }
        release(switchOff: false)
        log.notice("Head tracker disconnected")
        onEvent(.disconnected)
        // Another tracker may still be connected.
        if let manager, let others = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> {
            for other in others where other != gone && device == nil { matched(other) }
        }
    }

    private func release(switchOff: Bool) {
        guard let current = device else { return }
        if switchOff { configure(on: false) }
        if let buffer = reportBuffer {
            IOHIDDeviceRegisterInputReportCallback(current, buffer, reportBufferSize, nil, nil)
        }
        IOHIDDeviceRegisterInputValueCallback(current, nil, nil)
        if let runLoop { IOHIDDeviceUnscheduleFromRunLoop(current, runLoop, CFRunLoopMode.defaultMode.rawValue) }
        IOHIDDeviceClose(current, IOOptionBits(kIOHIDOptionsTypeNone))
        device = nil
        inputs = []
        features = []
        reportBuffer?.deallocate()
        reportBuffer = nil
    }

    /// True if the sensor describes itself as an Android head tracker.
    private func hasMarker(_ dev: IOHIDDevice, _ fields: [Field]) -> Bool {
        for f in fields where f.isFeature && f.page == Usage.sensorPage && f.usage == Usage.sensorDescription {
            if let value = value(of: f, on: dev, update: true),
               Data(bytes: IOHIDValueGetBytePtr(value), count: IOHIDValueGetLength(value)).range(of: Usage.marker) != nil {
                return true
            }
        }
        // Some descriptors hide the string; search the feature reports themselves.
        guard let maxSize = maxFeatureReportSize(dev) else { return false }
        for id in Set(fields.filter(\.isFeature).map(\.reportID)) {
            if let report = featureReport(id, on: dev, maxSize: maxSize), Data(report).range(of: Usage.marker) != nil { return true }
        }
        return false
    }

    // MARK: Samples

    private func inputReport(_ reportID: UInt32) {
        rawReportsSeen = true
        guard let dev = device else { return }
        var rotation: SIMD3<Double>?
        var gyro: SIMD3<Double>?
        var reset: Int?
        for f in inputs where f.reportID == 0 || f.reportID == reportID {
            guard let value = value(of: f, on: dev, update: false) else { continue }
            switch f.usage {
            case Usage.rotation: rotation = vector(f, value)
            case Usage.angularVelocity, Usage.angularVelocityVector: gyro = vector(f, value) ?? gyro
            case Usage.resetCounter: reset = IOHIDValueGetIntegerValue(value)
            default: break
            }
        }
        if let rotation { emit(rotation, gyro: gyro, reset: reset) }
    }

    /// Used only if the headset's reports don't come through the report callback.
    private func inputValue(_ value: IOHIDValue) {
        guard !rawReportsSeen else { return }
        let element = IOHIDValueGetElement(value)
        guard let f = inputs.first(where: { $0.element == element }) else { return }
        switch f.usage {
        case Usage.rotation: if let rotation = vector(f, value) { emit(rotation, gyro: lastGyro, reset: lastReset) }
        case Usage.angularVelocity, Usage.angularVelocityVector: lastGyro = vector(f, value) ?? lastGyro
        case Usage.resetCounter: lastReset = IOHIDValueGetIntegerValue(value)
        default: break
        }
    }

    private func vector(_ f: Field, _ value: IOHIDValue) -> SIMD3<Double>? {
        let length = IOHIDValueGetLength(value)
        guard f.count >= 3, length > 0 else { return nil }
        let v = f.decode(IOHIDValueGetBytePtr(value), length: length)
        guard v.count >= 3 else { return nil }
        var out = SIMD3(v[0], v[1], v[2])
        // A descriptor without physical units would leave raw int16 values (the protocol's
        // full scale is pi for the rotation vector and 32 rad/s for the angular velocity).
        if f.physicalMin == 0 && f.physicalMax == 0 && f.logicalMax > 0 {
            out *= (f.usage == Usage.rotation ? Double.pi : 32) / Double(f.logicalMax)
        }
        return out
    }

    private func emit(_ rotationVector: SIMD3<Double>, gyro: SIMD3<Double>?, reset: Int?) {
        lastSampleAt = Self.uptime
        retries = 0
        let angle = simd_length(rotationVector)
        guard angle.isFinite else { return }
        let q = angle < 1e-12 ? simd_quatd(ix: 0, iy: 0, iz: 0, r: 1) : simd_quatd(angle: angle, axis: rotationVector / angle)
        onSample(q, gyro.map { simd_length($0) }, reset)
    }

    /// If a configured sensor stays quiet, configure it again (it may have been asleep).
    private func watchdog() {
        guard device != nil, configuredAt > 0, retries < 3 else { return }
        let now = Self.uptime
        if now - max(lastSampleAt, configuredAt) > 4 {
            retries += 1
            configuredAt = now
            log.info("Head tracker is quiet; configuring it again (attempt \(self.retries))")
            configure(on: true)
        }
    }

    // MARK: Sensor configuration

    @discardableResult
    private func configure(on: Bool) -> Bool {
        guard let dev = device else { return false }
        let power = on ? Usage.powerFull : Usage.powerOff
        let reporting = on ? Usage.reportingAll : Usage.reportingNone
        setSelector(power, among: Usage.powerStates, on: dev)
        setSelector(reporting, among: Usage.reportingStates, on: dev)
        var interval: Int?
        if on, let f = features.first(where: { $0.page == Usage.sensorPage && $0.usage == Usage.reportInterval }),
           let raw = Self.reportInterval(for: f) {
            if let value = IOHIDValueCreateWithIntegerValue(kCFAllocatorDefault, f.element, 0, raw) as IOHIDValue? {
                _ = IOHIDDeviceSetValue(dev, f.element, value)
            }
            interval = raw
        }
        return patchFeatureReports(dev, power: power, reporting: reporting, interval: interval)
    }

    /// Sets a selector (one of a group of mutually exclusive usages) through IOKit's element API.
    private func setSelector(_ desired: UInt32, among group: ClosedRange<UInt32>, on dev: IOHIDDevice) {
        guard let selected = features.first(where: { $0.page == Usage.sensorPage && $0.usage == desired }) else { return }
        let parent = IOHIDElementGetParent(selected.element)
        var keys = kCFTypeDictionaryKeyCallBacks, values = kCFTypeDictionaryValueCallBacks
        guard let dict = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &keys, &values) else { return }
        var count = 0
        for f in features where f.page == Usage.sensorPage && f.reportID == selected.reportID && group.contains(f.usage)
            && IOHIDElementGetParent(f.element) == parent {
            let value = IOHIDValueCreateWithIntegerValue(kCFAllocatorDefault, f.element, 0, f.usage == desired ? 1 : 0)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(f.element).toOpaque(), Unmanaged.passUnretained(value).toOpaque())
            count += 1
        }
        if count > 0 { _ = IOHIDDeviceSetValueMultiple(dev, dict) }
    }

    /// A report interval of 10-20 ms if the sensor allows it, else the fastest it supports.
    private static func reportInterval(for f: Field) -> Int? {
        let scale = pow(10, Double(f.exponent))
        let low = Double(f.physicalMin) * scale, high = Double(f.physicalMax) * scale
        guard high > low, f.logicalMax > f.logicalMin else { return nil }
        var target = max(0.010, low)
        if target > 0.020 || high < 0.010 { target = low }
        target = min(max(target, low), high)
        let fraction = (target / scale - Double(f.physicalMin)) / Double(f.physicalMax - f.physicalMin)
        var raw = Int((Double(f.logicalMin) + fraction * Double(f.logicalMax - f.logicalMin)).rounded())
        raw = min(max(raw, f.logicalMin), f.logicalMax)
        if raw == 0 && f.logicalMax >= 1 {
            let seconds = f.scale(1)
            if seconds >= 0.010 && seconds <= 0.020 { raw = 1 }
        }
        return raw
    }

    // MARK: Raw feature reports

    private struct RawField {
        let identity: ObjectIdentifier
        let reportID: UInt32
        let offset: Int, size: Int
        var members: [Field]
    }

    private struct Assignment {
        let reportID: UInt32
        let offset: Int, size: Int
        let value: UInt64
    }

    /// Where each feature field sits in its report. Array members (selector usages) share their
    /// parent's bits.
    private func featureLayout() -> [RawField] {
        var layout: [RawField] = []
        var next: [UInt32: Int] = [:]
        for f in features {
            let parent = IOHIDElementGetParent(f.element)
            let identity = ObjectIdentifier(f.isArray && parent != nil ? parent! : f.element)
            if let i = layout.firstIndex(where: { $0.reportID == f.reportID && $0.identity == identity }) {
                layout[i].members.append(f)
                continue
            }
            let size = f.bits * max(f.count, 1)
            guard size > 0 else { continue }
            let offset = next[f.reportID, default: 0]
            layout.append(RawField(identity: identity, reportID: f.reportID, offset: offset, size: size, members: [f]))
            next[f.reportID] = offset + size
        }
        return layout
    }

    private func selectorAssignment(_ desired: UInt32, among group: ClosedRange<UInt32>, in layout: [RawField]) -> Assignment? {
        guard let field = layout.first(where: { $0.members.contains { $0.page == Usage.sensorPage && $0.usage == desired } }),
              field.size <= 64 else { return nil }
        var index = 0
        for member in field.members where group.contains(member.usage) {
            if member.usage == desired {
                let raw = member.logicalMin + index
                guard raw >= member.logicalMin, raw <= member.logicalMax, raw >= 0 else { return nil }
                return Assignment(reportID: field.reportID, offset: field.offset, size: field.size, value: UInt64(raw))
            }
            index += 1
        }
        return nil
    }

    /// Writes the power, reporting and interval fields straight into the feature reports and
    /// reads them back. Returns true when the sensor holds the requested configuration.
    private func patchFeatureReports(_ dev: IOHIDDevice, power: UInt32, reporting: UInt32, interval: Int?) -> Bool {
        let ids = Set(features.map(\.reportID))
        // Report IDs are used for every report or for none; a mix can't be written safely.
        guard !(ids.contains(0) && ids.count > 1), let maxSize = maxFeatureReportSize(dev) else { return false }
        let layout = featureLayout()
        guard let powerField = selectorAssignment(power, among: Usage.powerStates, in: layout),
              let reportingField = selectorAssignment(reporting, among: Usage.reportingStates, in: layout) else { return false }
        var assignments = [powerField, reportingField]
        if let interval, interval >= 0,
           let field = layout.first(where: { $0.members.contains { $0.page == Usage.sensorPage && $0.usage == Usage.reportInterval } }),
           field.size <= 64 {
            assignments.append(Assignment(reportID: field.reportID, offset: field.offset, size: field.size, value: UInt64(interval)))
        }

        for (id, group) in Dictionary(grouping: assignments, by: \.reportID) {
            let prefix = id != 0 ? 8 : 0
            guard let before = featureReport(id, on: dev, maxSize: maxSize),
                  prefix == 0 || before.first == UInt8(truncatingIfNeeded: id),
                  group.allSatisfy({ prefix + $0.offset + $0.size <= before.count * 8 }) else { return false }
            var after = before
            for a in group { Self.writeBits(&after, at: prefix + a.offset, size: a.size, value: a.value) }
            if after != before {
                let result = IOHIDDeviceSetReport(dev, kIOHIDReportTypeFeature, CFIndex(id), after, after.count)
                guard result == kIOReturnSuccess else {
                    log.error("Feature report \(id) write failed: \(Self.hex(result), privacy: .public)")
                    return false
                }
            }
            guard let verified = featureReport(id, on: dev, maxSize: maxSize),
                  group.allSatisfy({ prefix + $0.offset + $0.size <= verified.count * 8 }) else { return false }
            for a in group where Self.readBits(verified, at: prefix + a.offset, size: a.size) != a.value { return false }
        }
        return true
    }

    private static func readBits(_ bytes: [UInt8], at offset: Int, size: Int) -> UInt64 {
        var value: UInt64 = 0
        for bit in 0..<size where (bytes[(offset + bit) / 8] >> ((offset + bit) % 8)) & 1 != 0 { value |= 1 << UInt64(bit) }
        return value
    }

    private static func writeBits(_ bytes: inout [UInt8], at offset: Int, size: Int, value: UInt64) {
        for bit in 0..<size {
            let i = (offset + bit) / 8, mask = UInt8(1 << ((offset + bit) % 8))
            if (value >> UInt64(bit)) & 1 != 0 { bytes[i] |= mask } else { bytes[i] &= ~mask }
        }
    }

    // MARK: IOKit helpers

    private func value(of f: Field, on dev: IOHIDDevice, update: Bool) -> IOHIDValue? {
        let slot = UnsafeMutablePointer<Unmanaged<IOHIDValue>>.allocate(capacity: 1)
        defer { slot.deallocate() }
        // kIOHIDDeviceGetValueWithUpdate / kIOHIDDeviceGetValueWithoutUpdate (not imported into Swift)
        let options: IOOptionBits = update ? 0x0002_0000 : 0x0004_0000
        guard IOHIDDeviceGetValueWithOptions(dev, f.element, slot, options) == kIOReturnSuccess else { return nil }
        return slot.pointee.takeUnretainedValue()
    }

    private func maxFeatureReportSize(_ dev: IOHIDDevice) -> Int? {
        guard let size = IOHIDDeviceGetProperty(dev, kIOHIDMaxFeatureReportSizeKey as CFString) as? Int,
              size > 0, size <= 65536 else { return nil }
        return size
    }

    private func featureReport(_ id: UInt32, on dev: IOHIDDevice, maxSize: Int) -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: maxSize)
        var length = CFIndex(maxSize)
        guard IOHIDDeviceGetReport(dev, kIOHIDReportTypeFeature, CFIndex(id), &buffer, &length) == kIOReturnSuccess,
              length > 0, length <= maxSize else { return nil }
        return Array(buffer.prefix(length))
    }

    private static func hex(_ r: IOReturn) -> String { String(format: "0x%08X", UInt32(bitPattern: r)) }
}
