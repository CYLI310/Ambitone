import AppKit
import CoreAudio
import OpenEQKit

/// The output guard: nothing ever starts blasting on a device the user didn't choose.
///
/// - A device is plugged in or paired: OpenEQ asks before switching to it (or switches at a safe
///   volume, or leaves it to macOS, depending on `switchMode`). If macOS already moved the audio
///   there, every app is silenced until the user decides.
/// - The device we were playing on disappears (headphones unplugged, Bluetooth out of range):
///   everything is silenced instead of suddenly coming out of the speakers, and OpenEQ asks.
/// - Any change of output device crossfades: apps are silenced while the engine moves, then the
///   new device fades in over 300 ms.
///
/// Silence comes from two places at once: `AudioSilencer` (a global muted tap that stops every
/// app on every device) and the engine's output hold (for OpenEQ's own output).
extension AppModel {

    var systemDefaultUID: String? {
        AudioDevices.info(for: AudioDevices.defaultOutputDeviceID)?.uid
    }

    var isOutputPaused: Bool { pendingSwitch != nil && outputHeld }

    // MARK: - Hardware events

    func deviceListChanged() {
        let all = AudioDevices.allOutputDevices()
        devices = all
        let uids = Set(all.map(\.uid))
        let added = all.filter { !knownDeviceUIDs.contains($0.uid) }
        let removed = knownDeviceUIDs.subtracting(uids)
        knownDeviceUIDs = uids
        guard powerOn else { return }

        if let pending = pendingSwitch, removed.contains(pending.target.uid), pending.kind == .newDevice {
            pendingSwitch = nil   // the device we were asking about is gone again
        }
        if let active = activeDevice, removed.contains(active.uid) {
            deviceDisconnected(active)
            scheduleRestart(delay: 0.05)
        }
        if let fresh = added.last(where: { $0.isHardwareOutput }) {
            deviceConnected(fresh)
        }
        if !followSystemDevice, status == .running, activeDevice?.uid != selectedDeviceUID, pendingSwitch == nil {
            scheduleRestart(delay: 0.5)
        }
        updateSilencing()
    }

    func systemDefaultOutputChanged() {
        let id = AudioDevices.defaultOutputDeviceID
        let info = AudioDevices.info(for: id)
        // A new device can become the default before the device-list notification arrives.
        if let info, !knownDeviceUIDs.contains(info.uid) {
            deviceListChanged()
        } else {
            devices = AudioDevices.allOutputDevices()
        }
        // macOS chose a different fallback than we assumed: offer that one.
        if var p = pendingSwitch, case .fallback(_, let lostUID) = p.kind, let info,
           info.uid != p.target.uid, info.uid != lostUID {
            p.target = info
            (p.volume, p.usesHardwareVolume) = proposedVolume(for: info)
            pendingSwitch = p
        }
        updateSilencing()
        if followSystemDevice, powerOn, info?.uid != session?.device.uid || status != .running {
            scheduleRestart(delay: 0.02)   // apps are already moving: follow them right away
        }
    }

    private func deviceConnected(_ device: AudioDeviceInfo) {
        // The device we lost came back: resume there.
        if let p = pendingSwitch, case .fallback(_, let lostUID) = p.kind, lostUID == device.uid {
            pendingSwitch = nil
            switchOutput(to: device)
            lastMessage = "Resumed on \(device.name)"
            return
        }
        switch switchMode {
        case .off:
            return
        case .automatic:
            autoSwitch(to: device, capVolume: true)
        case .ask:
            if trustedDevices[device.uid] != nil {
                autoSwitch(to: device, capVolume: false)
                return
            }
            let previous = activeDevice.flatMap { a in
                a.uid != device.uid && devices.contains { $0.uid == a.uid } ? a : nil
            }
            let (volume, hardware) = proposedVolume(for: device)
            pendingSwitch = PendingSwitch(kind: .newDevice, target: device, previous: previous,
                                          volume: volume, usesHardwareVolume: hardware)
        }
    }

    private func deviceDisconnected(_ lost: AudioDeviceInfo) {
        guard guardDisconnect else { return }
        let fallback = AudioDevices.info(for: AudioDevices.defaultOutputDeviceID).flatMap { $0.uid == lost.uid ? nil : $0 }
            ?? devices.first { $0.isHardwareOutput && $0.uid != lost.uid }
        guard let fallback else { return }
        let (volume, hardware) = proposedVolume(for: fallback)
        pendingSwitch = PendingSwitch(kind: .fallback(lostName: lost.name, lostUID: lost.uid), target: fallback,
                                      previous: nil, volume: volume, usesHardwareVolume: hardware)
    }

    private func autoSwitch(to device: AudioDeviceInfo, capVolume: Bool) {
        var note = "Switched to \(device.name)"
        if capVolume {
            let (volume, _) = proposedVolume(for: device)
            applyVolume(volume, to: device)
            note += " at \(Int((volume * 100).rounded()))% volume"
        }
        switchOutput(to: device)
        lastMessage = note
    }

    // MARK: - User decisions

    func confirmPendingSwitch() {
        guard let p = pendingSwitch else { return }
        if p.trust, p.kind == .newDevice { trustedDevices[p.target.uid] = p.target.name }
        applyVolume(p.volume, to: p.target)
        pendingSwitch = nil
        switchOutput(to: p.target)
    }

    func declinePendingSwitch() {
        guard var p = pendingSwitch else { return }
        switch p.kind {
        case .newDevice:
            if let previous = p.previous, devices.contains(where: { $0.uid == previous.uid }) {
                pendingSwitch = nil
                if systemDefaultUID == p.target.uid { switchOutput(to: previous) }
                updateSilencing()
            } else {
                p.minimized = true   // nowhere to go back to: stay silent until resumed
                pendingSwitch = p
            }
        case .fallback:
            p.minimized = true
            pendingSwitch = p
        }
    }

    /// Shows the prompt again after "Stay Silent".
    func reviewPendingSwitch() {
        guard var p = pendingSwitch else { return }
        p.minimized = false
        pendingSwitch = p
    }

    func setPendingVolume(_ v: Double) {
        guard var p = pendingSwitch else { return }
        p.volume = max(0, min(1, v))
        pendingSwitch = p
    }

    func setPendingTrust(_ trust: Bool) {
        guard var p = pendingSwitch else { return }
        p.trust = trust
        pendingSwitch = p
    }

    /// Picks an output from OpenEQ's own menus: sets the system output so apps follow.
    func chooseOutput(_ device: AudioDeviceInfo) {
        if let p = pendingSwitch, p.target.uid == device.uid { confirmPendingSwitch(); return }
        pendingSwitch = nil
        switchOutput(to: device)
    }

    func chooseSystemOutput() {
        followSystemDevice = true
    }

    // MARK: - Switching

    func switchOutput(to device: AudioDeviceInfo) {
        beginTransition(to: device.uid)
        if AudioDevices.defaultOutputDeviceID != device.id {
            AudioDevices.setDefaultOutputDevice(device.id)
        }
        if !followSystemDevice { selectedDeviceUID = device.uid }
        if session?.device.uid != device.uid || status != .running {
            scheduleRestart(delay: 0.02)
        } else {
            engineRunning(on: device)
        }
    }

    /// Silence everything until the engine runs on `uid` (or 4 s pass, so a failure can never
    /// leave the Mac silent).
    func beginTransition(to uid: String) {
        transitionTargetUID = uid
        updateSilencing()
        transitionTimeout?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.endTransition() }
        }
        transitionTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
    }

    func endTransition() {
        transitionTimeout?.cancel()
        transitionTimeout = nil
        transitionTargetUID = nil
        updateSilencing()
    }

    /// Called whenever the engine is up on a device.
    func engineRunning(on device: AudioDeviceInfo) {
        guard transitionTargetUID == device.uid else { return }
        // Give apps a moment to land on the new device's tap, then fade in.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.transitionTargetUID == device.uid else { return }
                self.endTransition()
            }
        }
    }

    func engineFailed() {
        if transitionTargetUID != nil { endTransition() }
    }

    func resetOutputGuard() {
        pendingSwitch = nil
        transitionTimeout?.cancel()
        transitionTimeout = nil
        transitionTargetUID = nil
        silencer.release()
        if outputHeld { outputHeld = false; pushParams() }
    }

    /// Silence while switching, while a fallback device is waiting for approval, and while a
    /// new device that macOS already switched to is waiting for approval.
    func updateSilencing() {
        var silence = transitionTargetUID != nil
        if let p = pendingSwitch {
            switch p.kind {
            case .newDevice: if systemDefaultUID == p.target.uid { silence = true }
            case .fallback: silence = true
            }
        }
        silence = silence && powerOn
        if silence {
            if !silencer.engage() { engineLog.error("Output guard: could not create the silencing tap") }
        } else {
            silencer.release()
        }
        if outputHeld != silence {
            outputHeld = silence
            pushParams()
        }
    }

    // MARK: - Volume

    /// The volume a device should start at: its current level, capped at the safe level.
    func proposedVolume(for device: AudioDeviceInfo) -> (Double, Bool) {
        if device.hasVolumeControl, let v = AudioDevices.volume(device.id) {
            return (min(Double(v), safeVolume), true)
        }
        let software = softwareVolumes[device.uid] ?? (activeDevice?.uid == device.uid ? effects.softwareVolume : 1)
        return (min(software, safeVolume), false)
    }

    func applyVolume(_ v: Double, to device: AudioDeviceInfo) {
        if device.hasVolumeControl, AudioDevices.setVolume(device.id, Float(v)) { return }
        softwareVolumes[device.uid] = v
        if activeDevice?.uid == device.uid { effects.softwareVolume = v }
    }

    // MARK: - Debugging (only with --diagnostics)

    /// Lets the guard be exercised without unplugging anything:
    ///   connect:<device UID>   pretend that device was just plugged in
    ///   disconnect             pretend the active device was unplugged
    ///   page:<name>            show a page of the main window (e.g. page:spatial)
    ///   spatial:<mode|preset>  set the spatial mode (off/headphones/speakers) or apply a room preset
    ///   head:<yaw>,<pitch>,<roll>  fake a head orientation in degrees (no headphones needed)
    func installDebugHooks() {
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("io.github.openeq.debug"), object: nil, queue: .main) { [weak self] note in
            let command = note.object as? String ?? ""
            MainActor.assumeIsolated {
                guard let self else { return }
                engineLog.notice("debug command \(command, privacy: .public)")
                if command.hasPrefix("connect:") {
                    let uid = String(command.dropFirst("connect:".count))
                    if let d = self.devices.first(where: { $0.uid == uid }) { self.deviceConnected(d); self.updateSilencing() }
                } else if command == "disconnect", let active = self.activeDevice {
                    self.deviceDisconnected(active)
                    self.updateSilencing()
                } else if command == "fallback", let active = self.activeDevice {
                    // As if headphones we were playing on vanished and macOS picked `active`.
                    let (volume, hardware) = self.proposedVolume(for: active)
                    self.pendingSwitch = PendingSwitch(kind: .fallback(lostName: "Test Headphones", lostUID: "debug-lost"),
                                                       target: active, previous: nil, volume: volume, usesHardwareVolume: hardware)
                    self.updateSilencing()
                } else if command == "confirm" {
                    self.confirmPendingSwitch()
                } else if command == "decline" {
                    self.declinePendingSwitch()
                } else if command == "review" {
                    self.reviewPendingSwitch()
                } else if command == "preview-menubar" {
                    MenuBarPreview.show(self)
                } else if command.hasPrefix("page:") {
                    self.requestedPage = String(command.dropFirst("page:".count))
                } else if command.hasPrefix("spatial:") {
                    // spatial:<off|headphones|speakers> or spatial:<preset name>
                    let arg = String(command.dropFirst("spatial:".count))
                    if let mode = SpatialSettings.Mode(rawValue: arg) {
                        self.spatial.mode = mode
                    } else if let preset = SpatialPreset.all.first(where: { $0.name == arg }) {
                        self.spatial.applyScene(preset)
                    }
                } else if command.hasPrefix("head:") {
                    // head:<yaw>,<pitch>,<roll> in degrees, to check the scene without headphones.
                    let v = command.dropFirst("head:".count).split(separator: ",").compactMap { Double($0) }.map { $0 * .pi / 180 }
                    if v.count == 3 {
                        self.live.head = HeadOrientation(yaw: v[0], pitch: v[1], roll: v[2])
                        self.engine.setHeadOrientation(yaw: Float(v[0]), pitch: Float(v[1]), roll: Float(v[2]))
                    }
                } else if command.hasPrefix("resize-main:") {
                    // resize-main:<width>x<height> (points), for checking layouts at any size.
                    let dims = command.dropFirst("resize-main:".count).split(separator: "x").compactMap { Double($0) }
                    if dims.count == 2, let w = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" }) {
                        w.setContentSize(NSSize(width: dims[0], height: dims[1]))
                        w.orderFrontRegardless()
                    }
                }
                let p = self.pendingSwitch
                engineLog.notice("guard pending=\(p.map { "\($0.kind)" } ?? "none", privacy: .public) minimized=\(p?.minimized ?? false) held=\(self.outputHeld) silencer=\(self.silencer.isEngaged)")
            }
        }
    }
}
