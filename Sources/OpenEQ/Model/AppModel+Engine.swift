import AppKit
import CoreAudio
import OpenEQCore
import OpenEQKit

/// Engine lifecycle, the per-app mixer and the live meters.
///
/// Building or tearing down a tap + aggregate device talks to the audio server and can take
/// from a few hundred milliseconds up to seconds, so it never runs on the main thread: requests
/// are coalesced and executed on `engineQueue`, and the result is applied back on the main thread.
extension AppModel {

    // MARK: - Start / stop

    func start() {
        // A start supersedes any restart still queued (e.g. one queued while settings loaded).
        restartWork?.cancel()
        restartWork = nil
        guard powerOn else { return }
        switch AudioCapturePermission.status {
        case .authorized:
            launchEngine()
        case .denied:
            status = .permissionDenied
            engineLog.notice("System audio recording permission denied")
        case .unknown:
            status = .needsPermission
            // Only one prompt at a time: device/process events can call start() again while the
            // system dialog is still open, and each extra request would start the engine again.
            guard !permissionRequestInFlight else { return }
            permissionRequestInFlight = true
            AudioCapturePermission.request { [weak self] granted in
                guard let self else { return }
                self.permissionRequestInFlight = false
                guard self.powerOn else { return }
                if granted { self.launchEngine() } else { self.status = .permissionDenied }
            }
        }
    }

    func stop() {
        restartWork?.cancel()
        restartWork = nil
        enginePending = false
        engineGeneration += 1
        let engine = self.engine
        engineQueue.async { engine.stop() }
        session = nil
        status = .off
        resetOutputGuard()
        updateMixerWatch()
    }

    func scheduleRestart(delay: TimeInterval = 0.15) {
        restartWork?.cancel()
        guard powerOn, !loading else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.start() }
        }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    var targetDeviceID: AudioObjectID? {
        if !followSystemDevice, let uid = selectedDeviceUID, let id = AudioDevices.device(uid: uid) { return id }
        let d = AudioDevices.defaultOutputDeviceID
        return d == kAudioObjectUnknown ? nil : d
    }

    private func launchEngine() {
        guard powerOn else { return }
        if engineBusy { enginePending = true; return }
        guard let deviceID = targetDeviceID, let info = AudioDevices.info(for: deviceID) else {
            engineGeneration += 1
            let engine = self.engine
            engineQueue.async { engine.stop() }
            session = nil
            activeDevice = nil
            status = .noDevice
            return
        }
        // Moving to another device: keep the change burst- and click-free.
        if let current = session?.device, current.uid != info.uid, transitionTargetUID == nil {
            beginTransition(to: info.uid)
        }
        if status != .running { status = .starting }
        switchDeviceProfile(to: info.uid)
        // Compute parameters for the device's rate first so the engine starts with them.
        sampleRate = info.nominalSampleRate > 0 ? info.nominalSampleRate : 48000
        recomputeEQ()
        pushParams()
        refreshMixer(checkTaps: false)
        let apps = tapRequests()
        let frames: UInt32? = bufferFrames > 0 ? UInt32(bufferFrames) : nil

        engineBusy = true
        engineGeneration += 1
        let generation = engineGeneration
        let engine = self.engine
        engineQueue.async {
            let result = Result { try engine.start(deviceID: deviceID, apps: apps, preferredBufferFrames: frames) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.engineDidStart(result, info: info, generation: generation) }
            }
        }
    }

    private func engineDidStart(_ result: Result<AudioTapEngine.Session, Error>, info: AudioDeviceInfo, generation: Int) {
        engineBusy = false
        if generation == engineGeneration {
            switch result {
            case .success(let s):
                session = s
                activeDevice = s.device
                tapChannels = s.tapChannels
                ioBufferFrames = s.bufferFrames
                latencyFrames = oeq_engine_latency_frames(engine.core)
                if s.sampleRate != sampleRate {
                    sampleRate = s.sampleRate
                    recomputeEQ()
                    pushParams()
                }
                refreshFormats()
                status = .running
                engineLog.notice("Running on \(info.name, privacy: .public) @ \(self.sampleRate) Hz, tap channels \(self.tapChannels), buffer \(self.ioBufferFrames) frames, app taps \(s.appSignature.count)")
                engineRunning(on: s.device)
            case .failure(let error):
                session = nil
                activeDevice = info
                status = .error(error.localizedDescription)
                engineLog.error("Engine failed on \(info.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
                engineFailed()
            }
            updateMixerWatch()
        }
        if enginePending {
            enginePending = false
            launchEngine()
        }
    }

    // MARK: - Diagnostics

    /// `open OpenEQ.app --args --diagnostics` logs the signal levels once per second
    /// (view with: log stream --predicate 'subsystem == "io.github.openeq.OpenEQ"').
    func startDiagnostics() {
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                var now = oeq_meters()
                oeq_engine_read_meters(self.engine.core, &now)
                self.foldIntoDiagnostics(now)
                let m = self.diagAccum
                self.diagAccum = oeq_meters()
                func db(_ v: Float) -> String { String(format: "%.1f", 20 * log10(max(v, 1e-7))) }
                engineLog.notice("diag status=\(self.status.label, privacy: .public) held=\(self.outputHeld) silencer=\(self.silencer.isEngaged) callbacks=\(m.callbacks) in=\(db(m.input_peak.0), privacy: .public)/\(db(m.input_peak.1), privacy: .public) dBFS out=\(db(m.output_peak.0), privacy: .public)/\(db(m.output_peak.1), privacy: .public) dBFS gr=\(m.limiter_gain_db) load=\(m.dsp_load) sr=\(m.sample_rate)")
            }
        }
        RunLoop.main.add(t, forMode: .common)
        installDebugHooks()
    }

    /// Reading the engine meters resets them, so while the UI is also reading them every
    /// frame, its readings are folded in here for the once-a-second diagnostics line.
    func foldIntoDiagnostics(_ m: oeq_meters) {
        var a = diagAccum
        a.input_peak = (max(a.input_peak.0, m.input_peak.0), max(a.input_peak.1, m.input_peak.1))
        a.output_peak = (max(a.output_peak.0, m.output_peak.0), max(a.output_peak.1, m.output_peak.1))
        a.limiter_gain_db = min(a.limiter_gain_db, m.limiter_gain_db)
        a.clip_count += m.clip_count
        a.callbacks += m.callbacks
        a.dsp_load = max(a.dsp_load, m.dsp_load)
        a.sample_rate = m.sample_rate
        a.latency_frames = m.latency_frames
        diagAccum = a
    }

    // MARK: - Mixer

    func tapRequests() -> [AppTapRequest] {
        let tapped = Set(session?.appSignature.keys.map { $0 } ?? [])
        return appVolumes.compactMap { id, vol in
            guard !vol.isDefault || tapped.contains(id), let group = appGroups[id], !group.processes.isEmpty else { return nil }
            return AppTapRequest(bundleID: id, processes: group.processes, gain: vol.effectiveGain)
        }.sorted { $0.bundleID < $1.bundleID }
    }

    func volume(for app: MixerApp) -> AppVolume { appVolumes[app.id] ?? AppVolume() }

    func setVolume(_ v: AppVolume, for app: MixerApp) {
        appVolumes[app.id] = v
        if let input = session?.appInputs[app.id] {
            engine.setInputGain(input, v.effectiveGain)
        } else if !v.isDefault {
            scheduleRestart(delay: 0.05)
        }
        scheduleSave()
        updateMixerWatch()
    }

    /// Process lists churn constantly (browsers spawn helpers all the time): coalesce.
    func scheduleMixerRefresh() {
        mixerRefreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.refreshMixer(checkTaps: true) }
        }
        mixerRefreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    func refreshMixer(checkTaps: Bool) {
        let me = getpid()
        var groups: [String: AppGroup] = [:]
        var alive = Set<pid_t>()
        for proc in AudioProcesses.all() where proc.pid != me {
            alive.insert(proc.pid)
            let desc = describe(proc)
            guard !desc.key.isEmpty else { continue }
            var g = groups[desc.key] ?? AppGroup(name: desc.name, icon: desc.icon)
            g.processes.append(proc.id)
            if proc.isRunningOutput { g.playing.append(proc.id) }
            groups[desc.key] = g
        }
        processNames = processNames.filter { alive.contains($0.key) }
        appGroups = groups

        let apps = groups.map { key, g in
            MixerApp(id: key, name: g.name, icon: g.icon, isPlaying: !g.playing.isEmpty,
                     processes: g.processes.sorted(), playingProcesses: g.playing.sorted())
        }
        let visible = apps
            .filter { $0.isPlaying || !(appVolumes[$0.id]?.isDefault ?? true) || session?.appSignature[$0.id] != nil }
            .sorted { ($0.isPlaying ? 0 : 1, $0.name.lowercased()) < ($1.isPlaying ? 0 : 1, $1.name.lowercased()) }
        if visible != mixerApps { mixerApps = visible }

        if checkTaps { checkAppTaps() }
    }

    /// Restart only when an individually mixed app has a process that is *playing* outside its
    /// own tap. Idle helpers coming and going are ignored, so browsers don't cause restarts.
    private func checkAppTaps() {
        guard status == .running, let s = session, !engineBusy else { return }
        for (id, vol) in appVolumes where !vol.isDefault || s.appSignature[id] != nil {
            guard let group = appGroups[id] else { continue }
            let tapped = Set(s.appSignature[id] ?? [])
            if group.playing.contains(where: { !tapped.contains($0) }) {
                scheduleRestart(delay: 0.2)
                return
            }
        }
    }

    /// While any app has its own volume, look for its new playing processes every 2 s
    /// (a process starting to play doesn't change the process list).
    func updateMixerWatch() {
        let needed = status == .running && appVolumes.values.contains { !$0.isDefault }
        if needed, mixerWatchTimer == nil {
            let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshMixer(checkTaps: true) }
            }
            RunLoop.main.add(t, forMode: .common)
            mixerWatchTimer = t
        } else if !needed {
            mixerWatchTimer?.invalidate()
            mixerWatchTimer = nil
        }
    }

    /// Maps helper processes (e.g. "Google Chrome Helper") to the app the user knows. Cached per pid.
    private func describe(_ proc: AudioProcessInfo) -> ProcessName {
        if let cached = processNames[proc.pid] { return cached }
        let running = NSRunningApplication(processIdentifier: proc.pid)
        var bundleID = proc.bundleID.isEmpty ? (running?.bundleIdentifier ?? "") : proc.bundleID
        var url = running?.bundleURL
        // Walk up to the outermost .app bundle so helpers group under their parent app.
        if let path = url?.path, let range = path.range(of: ".app/") {
            let outer = URL(fileURLWithPath: String(path[..<range.lowerBound]) + ".app")
            if let outerID = Bundle(url: outer)?.bundleIdentifier { bundleID = outerID; url = outer }
        }
        guard !bundleID.isEmpty else { return ProcessName(key: "", name: "", icon: nil) }
        var name = running?.localizedName ?? bundleID
        var icon: NSImage? = running?.icon
        if let url {
            name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            icon = NSWorkspace.shared.icon(forFile: url.path)
        }
        if bundleID.hasPrefix("com.apple.WebKit") { name = "Safari & Web Content" }
        let result = ProcessName(key: bundleID, name: name, icon: icon)
        processNames[proc.pid] = result
        return result
    }

    // MARK: - Live meters (only while something shows them)

    func attachUI() {
        uiClients += 1
        guard meterTimer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        meterTimer = t
    }

    func detachUI() {
        uiClients = max(0, uiClients - 1)
        if uiClients == 0 {
            meterTimer?.invalidate()
            meterTimer = nil
        }
    }

    func attachMixer() {
        mixerClients += 1
        refreshMixer(checkTaps: false)
        guard mixerTimer == nil else { return }
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshMixer(checkTaps: false) }
        }
        RunLoop.main.add(t, forMode: .common)
        mixerTimer = t
    }

    func detachMixer() {
        mixerClients = max(0, mixerClients - 1)
        if mixerClients == 0 { mixerTimer?.invalidate(); mixerTimer = nil }
    }

    private func tick() {
        var m = oeq_meters()
        oeq_engine_read_meters(engine.core, &m)
        if diagnosticsEnabled { foldIntoDiagnostics(m) }
        let running = status == .running
        func db(_ v: Float) -> Float { running ? 20 * log10(max(v, 1e-6)) : -120 }
        func fall(_ old: Float, _ new: Float) -> Float { new >= old ? new : max(new, old - 1.5) }
        var meters = live.meters
        meters.input = (fall(meters.input.0, db(m.input_peak.0)), fall(meters.input.1, db(m.input_peak.1)))
        meters.output = (fall(meters.output.0, db(m.output_peak.0)), fall(meters.output.1, db(m.output_peak.1)))
        meters.reduction = m.limiter_gain_db < meters.reduction ? m.limiter_gain_db : min(0, meters.reduction + 0.8)
        meters.load = m.dsp_load
        if m.clip_count > 0 && !effects.limiterEnabled { meters.clipUntil = Date().addingTimeInterval(1.5) }
        live.meters = meters

        guard running, analyzerMode != .off else { return }
        let n = spectrumOut.requiredSamples(for: sampleRate)
        if analyzerMode == .output || analyzerMode == .both {
            analyzerBuffer.withUnsafeMutableBufferPointer { buf in
                _ = oeq_engine_read_analyzer(engine.core, 1, buf.baseAddress, Int32(n))
                spectrumOut.process(buf.baseAddress!, count: n, sampleRate: sampleRate)
            }
            live.spectrumOutput = spectrumOut.spectrum
        }
        if analyzerMode == .input || analyzerMode == .both {
            analyzerBuffer.withUnsafeMutableBufferPointer { buf in
                _ = oeq_engine_read_analyzer(engine.core, 0, buf.baseAddress, Int32(n))
                spectrumIn.process(buf.baseAddress!, count: n, sampleRate: sampleRate)
            }
            live.spectrumInput = spectrumIn.spectrum
        }
    }
}
