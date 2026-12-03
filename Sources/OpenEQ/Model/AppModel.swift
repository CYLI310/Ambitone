import AppKit
import CoreAudio
import Observation
import OpenEQCore
import OpenEQKit
import ServiceManagement
import os
import SwiftUI
import UniformTypeIdentifiers

enum EngineStatus: Equatable {
    case off
    case starting
    case running
    case needsPermission
    case permissionDenied
    case noDevice
    case error(String)

    var label: String {
        switch self {
        case .off: return "Off"
        case .starting: return "Starting…"
        case .running: return "Running"
        case .needsPermission: return "Waiting for permission"
        case .permissionDenied: return "Permission needed"
        case .noDevice: return "No output device"
        case .error(let m): return m
        }
    }
}

enum AnalyzerMode: String, Codable, CaseIterable, Identifiable {
    case off, output, input, both
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: return "Off"
        case .output: return "Output"
        case .input: return "Input"
        case .both: return "Input + Output"
        }
    }
}

/// What happens when an output device is plugged in or paired.
enum DeviceSwitchMode: String, Codable, CaseIterable, Identifiable {
    case ask, automatic, off
    var id: String { rawValue }
    var label: String {
        switch self {
        case .ask: return "Ask before switching"
        case .automatic: return "Switch at a safe volume"
        case .off: return "Let macOS decide"
        }
    }
}

struct MeterState {
    var input: (Float, Float) = (-120, -120)
    var output: (Float, Float) = (-120, -120)
    var reduction: Float = 0
    var load: Float = 0
    var clipUntil: Date = .distantPast
    var clipping: Bool { Date() < clipUntil }
}

/// Values that change every frame. Kept out of `AppModel` so that only the meter and analyzer
/// views re-render 30 times a second, not every view that reads the model.
@MainActor
@Observable
final class LiveData {
    var meters = MeterState()
    var spectrumInput: [Float] = []
    var spectrumOutput: [Float] = []
    var head = HeadOrientation.zero
}

struct MixerApp: Identifiable, Hashable {
    let id: String          // bundle ID used as the mixer key
    let name: String
    let icon: NSImage?
    var isPlaying: Bool
    var processes: [AudioObjectID]
    var playingProcesses: [AudioObjectID]
}

/// A device change waiting for the user's decision. While it is shown, OpenEQ keeps every app
/// silent on any device the user has not approved.
struct PendingSwitch: Equatable, Identifiable {
    enum Kind: Equatable {
        /// `target` was just plugged in or paired.
        case newDevice
        /// The device we were playing on went away; `target` is where macOS sent the audio.
        case fallback(lostName: String, lostUID: String)
    }

    let id = UUID()
    var kind: Kind
    var target: AudioDeviceInfo
    var previous: AudioDeviceInfo?
    var volume: Double
    var usesHardwareVolume: Bool
    var trust = false
    /// "Stay Silent": the prompt is hidden but audio stays paused until the user resumes.
    var minimized = false
}

/// Everything that is saved between launches.
struct PersistedState: Codable {
    var eq = EQSnapshot()
    var effects = EffectsSettings()
    var spatial = SpatialSettings()
    var autoRecenter = true
    var powerOn = true
    var bypass = false
    var design = FilterDesign.matched
    var userPresets: [Preset] = []
    var currentPresetID: UUID?
    var followSystemDevice = true
    var selectedDeviceUID: String?
    var perDeviceProfiles = false
    var deviceProfiles: [String: EQSnapshot] = [:]
    var appVolumes: [String: AppVolume] = [:]
    var analyzerMode = AnalyzerMode.output
    var graphRange = 12.0
    var bufferFrames = 0
    var showInDock = false
    var switchMode = DeviceSwitchMode.ask
    var guardDisconnect = true
    var safeVolume = 0.35
    var trustedDevices: [String: String] = [:]
    var softwareVolumes: [String: Double] = [:]

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        eq = c.value(.eq, EQSnapshot()); effects = c.value(.effects, EffectsSettings())
        spatial = c.value(.spatial, SpatialSettings()); autoRecenter = c.value(.autoRecenter, true)
        powerOn = c.value(.powerOn, true); bypass = c.value(.bypass, false); design = c.value(.design, .matched)
        userPresets = c.value(.userPresets, []); currentPresetID = c.value(.currentPresetID, nil)
        followSystemDevice = c.value(.followSystemDevice, true); selectedDeviceUID = c.value(.selectedDeviceUID, nil)
        perDeviceProfiles = c.value(.perDeviceProfiles, false); deviceProfiles = c.value(.deviceProfiles, [:])
        appVolumes = c.value(.appVolumes, [:]); analyzerMode = c.value(.analyzerMode, .output)
        graphRange = c.value(.graphRange, 12); bufferFrames = c.value(.bufferFrames, 0); showInDock = c.value(.showInDock, false)
        switchMode = c.value(.switchMode, .ask); guardDisconnect = c.value(.guardDisconnect, true)
        safeVolume = c.value(.safeVolume, 0.35); trustedDevices = c.value(.trustedDevices, [:])
        softwareVolumes = c.value(.softwareVolumes, [:])
    }
}

private extension KeyedDecodingContainer {
    func value<T: Decodable>(_ key: Key, _ fallback: @autoclosure () -> T) -> T {
        (try? decodeIfPresent(T.self, forKey: key)) ?? fallback()
    }
}

let engineLog = Logger(subsystem: "io.github.openeq.OpenEQ", category: "engine")

@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    // MARK: persisted settings
    var eq = EQSnapshot() { didSet { if eq != oldValue { eqDidChange() } } }
    var effects = EffectsSettings() { didSet { if effects != oldValue { effectsDidChange(oldValue) } } }
    var spatial = SpatialSettings() { didSet { if spatial != oldValue { spatialDidChange(oldValue) } } }
    var autoRecenter = true { didSet { headTracker.autoRecenter = autoRecenter; scheduleSave() } }
    var bypass = false { didSet { if bypass != oldValue { pushParams(); scheduleSave() } } }
    var design = FilterDesign.matched { didSet { if design != oldValue { recomputeEQ(); pushParams(); scheduleSave() } } }
    var powerOn = true { didSet { if powerOn != oldValue { powerOn ? start() : stop(); updateHeadTracking(); scheduleSave() } } }
    var userPresets: [Preset] = [] { didSet { scheduleSave() } }
    var currentPresetID: UUID? { didSet { scheduleSave() } }
    var followSystemDevice = true { didSet { if followSystemDevice != oldValue { scheduleRestart(); scheduleSave() } } }
    var selectedDeviceUID: String? { didSet { if selectedDeviceUID != oldValue { scheduleRestart(); scheduleSave() } } }
    var perDeviceProfiles = false { didSet { scheduleSave() } }
    var deviceProfiles: [String: EQSnapshot] = [:]
    var appVolumes: [String: AppVolume] = [:]
    var analyzerMode = AnalyzerMode.output { didSet { scheduleSave(); spectrumIn.reset(); spectrumOut.reset() } }
    var graphRange = 12.0 { didSet { scheduleSave() } }
    var bufferFrames = 0 { didSet { if bufferFrames != oldValue { scheduleRestart(); scheduleSave() } } }
    var showInDock = false { didSet { applyActivationPolicy(); scheduleSave() } }
    var switchMode = DeviceSwitchMode.ask { didSet { scheduleSave() } }
    var guardDisconnect = true { didSet { scheduleSave() } }
    var safeVolume = 0.35 { didSet { scheduleSave() } }
    /// UID -> name of devices that may be switched to without asking.
    var trustedDevices: [String: String] = [:] { didSet { scheduleSave() } }
    @ObservationIgnored var softwareVolumes: [String: Double] = [:]

    // MARK: runtime state
    var status: EngineStatus = .off
    var devices: [AudioDeviceInfo] = []
    var activeDevice: AudioDeviceInfo?
    var sampleRate: Double = 48000
    var ioBufferFrames: UInt32 = 0
    var tapChannels = 2
    var physicalFormats: [PhysicalFormat] = []
    var currentPhysicalFormat: PhysicalFormat?
    var overloads = 0
    var latencyFrames: Int32 = 0

    var effectiveBands: [EQBand] = []
    var appliedPreamp: Double = 0
    let graphFrequencies = EQMath.logFrequencies(count: 480, from: 18, to: 24000)
    var responseLeft: [Double] = []
    var responseRight: [Double] = []
    var bandCurves: [UUID: [Double]] = [:]
    var selectedBandID: UUID?

    let live = LiveData()
    let headTracker = HeadTracker()
    let spectrumIn = SpectrumAnalyzer()
    let spectrumOut = SpectrumAnalyzer()

    var mixerApps: [MixerApp] = []
    var autoEQEntries: [AutoEQEntry] = []
    var autoEQLoading = false
    var autoEQError: String?
    var lastMessage: String?
    /// Page the main window should show (diagnostics hook).
    var requestedPage: String?
    var launchAtLoginEnabled = SMAppService.mainApp.status == .enabled

    /// A device change the user has to confirm (drives the floating prompt).
    var pendingSwitch: PendingSwitch? { didSet { prompt.update(self) } }
    /// True while the output guard holds everything silent.
    var outputHeld = false

    // MARK: engine plumbing (see AppModel+Engine.swift)
    let engine = AudioTapEngine()
    @ObservationIgnored let engineQueue = DispatchQueue(label: "io.github.openeq.engine", qos: .userInitiated)
    @ObservationIgnored var session: AudioTapEngine.Session?
    @ObservationIgnored var engineBusy = false
    @ObservationIgnored var enginePending = false
    @ObservationIgnored var engineGeneration = 0
    @ObservationIgnored var restartWork: DispatchWorkItem?
    @ObservationIgnored var permissionRequestInFlight = false
    @ObservationIgnored var lastDeviceUID: String?

    // MARK: output guard (see AppModel+OutputGuard.swift)
    @ObservationIgnored let silencer = AudioSilencer()
    @ObservationIgnored let prompt = SwitchPromptController()
    @ObservationIgnored var knownDeviceUIDs: Set<String> = []
    @ObservationIgnored var transitionTargetUID: String?
    @ObservationIgnored var transitionTimeout: DispatchWorkItem?

    // MARK: UI plumbing
    @ObservationIgnored var diagAccum = oeq_meters()
    @ObservationIgnored let diagnosticsEnabled = CommandLine.arguments.contains("--diagnostics")
    @ObservationIgnored var saveWork: DispatchWorkItem?
    @ObservationIgnored var meterTimer: Timer?
    @ObservationIgnored var mixerTimer: Timer?
    @ObservationIgnored var mixerWatchTimer: Timer?
    @ObservationIgnored var mixerRefreshWork: DispatchWorkItem?
    @ObservationIgnored var uiClients = 0
    @ObservationIgnored var mixerClients = 0
    @ObservationIgnored let systemListeners = CAListenerBag()
    @ObservationIgnored var analyzerBuffer = [Float](repeating: 0, count: Int(OEQ_ANALYZER_SIZE))
    @ObservationIgnored var appGroups: [String: AppGroup] = [:]
    @ObservationIgnored var processNames: [pid_t: ProcessName] = [:]
    @ObservationIgnored var loading = false

    struct AppGroup {
        var name: String
        var icon: NSImage?
        var processes: [AudioObjectID] = []
        var playing: [AudioObjectID] = []
    }

    struct ProcessName {
        let key: String
        let name: String
        let icon: NSImage?
    }

    private init() {
        headTracker.attach(engine: engine, live: live)
        load()
        headTracker.autoRecenter = autoRecenter
        updateHeadTracking()
        devices = AudioDevices.allOutputDevices()
        knownDeviceUIDs = Set(devices.map(\.uid))
        recomputeEQ()
        engine.onDeviceEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .overload: self.overloads += 1
            default: self.scheduleRestart(delay: 0.3)
            }
        }
        let sys = AudioDevices.system
        systemListeners.add(sys, CAProperty.address(kAudioHardwarePropertyDefaultOutputDevice)) { [weak self] in
            self?.systemDefaultOutputChanged()
        }
        systemListeners.add(sys, CAProperty.address(kAudioHardwarePropertyDevices)) { [weak self] in
            self?.deviceListChanged()
        }
        systemListeners.add(sys, CAProperty.address(kAudioHardwarePropertyProcessObjectList)) { [weak self] in
            self?.scheduleMixerRefresh()
        }
        applyActivationPolicy()
        if diagnosticsEnabled { startDiagnostics() }
    }

    var launchAtLogin: Bool {
        get { launchAtLoginEnabled }
        set {
            do { newValue ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() }
            catch { lastMessage = "Launch at login: \(error.localizedDescription)" }
            launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
        }
    }

    // MARK: - Devices

    func refreshDevices() {
        devices = AudioDevices.allOutputDevices()
    }

    func refreshFormats() {
        guard let id = activeDevice?.id else { physicalFormats = []; currentPhysicalFormat = nil; return }
        physicalFormats = AudioDevices.availablePhysicalFormats(id)
        currentPhysicalFormat = AudioDevices.currentPhysicalFormat(id)
        if let fresh = AudioDevices.info(for: id) { activeDevice = fresh }
    }

    func setDeviceSampleRate(_ rate: Double) {
        guard let id = activeDevice?.id else { return }
        let err = AudioDevices.setSampleRate(id, rate)
        if err != noErr { lastMessage = "The device refused \(Format.sampleRate(rate)) (\(CoreAudioError.fourCC(err)))" }
        scheduleRestart(delay: 0.4)
    }

    func setPhysicalFormat(_ format: PhysicalFormat) {
        guard let id = activeDevice?.id else { return }
        let err = AudioDevices.setPhysicalFormat(id, format)
        if err != noErr { lastMessage = "The device refused \(format.label) (\(CoreAudioError.fourCC(err)))" }
        scheduleRestart(delay: 0.4)
    }

    func useHighestSampleRate() {
        guard let rates = activeDevice?.availableSampleRates, let best = rates.max() else { return }
        setDeviceSampleRate(best)
    }

    /// Per-device software volume and (optionally) per-device EQ.
    func switchDeviceProfile(to uid: String) {
        defer { lastDeviceUID = uid }
        guard let previous = lastDeviceUID, previous != uid else {
            if lastDeviceUID == nil, let v = softwareVolumes[uid] { effects.softwareVolume = v }
            return
        }
        softwareVolumes[previous] = effects.softwareVolume
        effects.softwareVolume = softwareVolumes[uid] ?? 1
        if perDeviceProfiles {
            deviceProfiles[previous] = eq
            if let stored = deviceProfiles[uid] {
                eq = stored
                currentPresetID = nil
            }
        }
    }

    // MARK: - EQ computation

    private func eqDidChange() {
        recomputeEQ()
        pushParams()
        scheduleSave()
    }

    func recomputeEQ() {
        let bands = EQMath.bands(for: eq, sampleRate: sampleRate, design: design)
        effectiveBands = bands
        appliedPreamp = EQMath.preamp(for: eq, bands: bands, sampleRate: sampleRate, design: design)
        responseLeft = EQMath.response(of: bands, freqs: graphFrequencies, sampleRate: sampleRate, design: design, channel: .left)
        responseRight = bands.contains { $0.channel != .both }
            ? EQMath.response(of: bands, freqs: graphFrequencies, sampleRate: sampleRate, design: design, channel: .right)
            : responseLeft
        if eq.mode == .parametric {
            var curves: [UUID: [Double]] = [:]
            for band in eq.parametric { curves[band.id] = EQMath.bandResponse(band, freqs: graphFrequencies, sampleRate: sampleRate, design: design) }
            bandCurves = curves
        } else if !bandCurves.isEmpty {
            bandCurves = [:]
        }
    }

    func pushParams() {
        var p = EQMath.params(bands: effectiveBands, preamp: appliedPreamp, effects: effects, eqEnabled: true,
                              bypass: bypass, design: design)
        spatial.apply(to: &p)
        p.mute = outputHeld ? 1 : 0
        engine.setParams(&p)
    }

    // MARK: - Spatial audio

    private func effectsDidChange(_ old: EffectsSettings) {
        if effects.crossfeedEnabled && !old.crossfeedEnabled && spatial.isOn {
            // Crossfeed and spatial audio both model speakers; only one can be on.
            spatial.mode = .off
            lastMessage = "Spatial Audio turned off — crossfeed is on"
        }
        pushParams()
        scheduleSave()
    }

    private func spatialDidChange(_ old: SpatialSettings) {
        if spatial.isOn && spatial.lastActiveMode != spatial.mode { spatial.lastActiveMode = spatial.mode }
        if spatial.isOn && !old.isOn && effects.crossfeedEnabled {
            effects.crossfeedEnabled = false
            lastMessage = "Crossfeed turned off — Spatial Audio replaces it"
        }
        updateHeadTracking()
        pushParams()
        scheduleSave()
    }

    func updateHeadTracking() {
        headTracker.setWanted(spatial.mode == .headphones && spatial.headTracking && powerOn && !loading)
    }

    // MARK: - Parametric editing helpers

    func addBand(at frequency: Double = 1000, gain: Double = 0) {
        guard eq.parametric.count < Int(OEQ_MAX_BANDS) else { lastMessage = "Up to \(OEQ_MAX_BANDS) bands are supported."; return }
        let band = EQBand(type: .peak, frequency: frequency, gain: gain, q: 1.0)
        eq.parametric.append(band)
        eq.parametric.sort { $0.frequency < $1.frequency }
        selectedBandID = band.id
    }

    func removeBand(_ id: UUID) {
        eq.parametric.removeAll { $0.id == id }
        if selectedBandID == id { selectedBandID = nil }
    }

    func updateBand(_ id: UUID, _ change: (inout EQBand) -> Void) {
        guard let i = eq.parametric.firstIndex(where: { $0.id == id }) else { return }
        var b = eq.parametric[i]
        change(&b)
        b.frequency = min(max(b.frequency, 10), 24000)
        b.gain = min(max(b.gain, -30), 30)
        b.q = min(max(b.q, 0.1), 40)
        b.order = min(max(b.order, 1), 8)
        eq.parametric[i] = b
    }

    func resetCurrentEQ() {
        switch eq.mode {
        case .basic: eq.basic = BasicEQ()
        case .graphic10: eq.graphic10 = Array(repeating: 0, count: 10)
        case .graphic31: eq.graphic31 = Array(repeating: 0, count: 31)
        case .parametric: eq.parametric = EQSnapshot.defaultParametric
        }
        currentPresetID = nil
    }

    /// Copy the current curve into the parametric editor so it can be refined there.
    func convertToParametric() {
        let bands = effectiveBands.map { b -> EQBand in var c = b; c.id = UUID(); return c }
        eq.parametric = bands.isEmpty ? EQSnapshot.defaultParametric : bands
        eq.mode = .parametric
    }

    // MARK: - Presets

    var allPresets: [Preset] { BuiltInPresets.all + userPresets }

    var currentPreset: Preset? { allPresets.first { $0.id == currentPresetID } }

    var presetIsModified: Bool {
        guard let p = currentPreset else { return false }
        if p.isBuiltIn {
            switch eq.mode {
            case .graphic10: return eq.graphic10 != p.eq.graphic10
            case .graphic31: return zip(eq.graphic31, p.eq.graphic31).contains { abs($0 - $1) > 1e-9 }
            default: return true
            }
        }
        var a = eq, b = p.eq
        a.autoPreamp = b.autoPreamp
        return a != b
    }

    var presetTitle: String {
        guard let p = currentPreset else { return "Custom" }
        return presetIsModified ? "\(p.name) (edited)" : p.name
    }

    func apply(_ preset: Preset) {
        if preset.isBuiltIn {
            var e = eq
            if e.mode == .graphic31 { e.graphic31 = preset.eq.graphic31 }
            else { e.mode = .graphic10; e.graphic10 = preset.eq.graphic10 }
            eq = e
        } else {
            eq = preset.eq
        }
        currentPresetID = preset.id
    }

    func saveCurrentAsPreset(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        if let i = userPresets.firstIndex(where: { $0.name == trimmed }) {
            userPresets[i].eq = eq
            currentPresetID = userPresets[i].id
        } else {
            let p = Preset(name: trimmed, eq: eq)
            userPresets.append(p)
            currentPresetID = p.id
        }
    }

    func updateCurrentPreset() {
        guard let id = currentPresetID, let i = userPresets.firstIndex(where: { $0.id == id }) else { return }
        userPresets[i].eq = eq
    }

    func renamePreset(_ id: UUID, to name: String) {
        guard let i = userPresets.firstIndex(where: { $0.id == id }), !name.isEmpty else { return }
        userPresets[i].name = name
    }

    func deletePreset(_ id: UUID) {
        userPresets.removeAll { $0.id == id }
        if currentPresetID == id { currentPresetID = nil }
    }

    /// Load an Equalizer APO / AutoEQ document into the editor.
    func applyAPO(_ doc: EqualizerAPO.Document, name: String?, saveAsPreset: Bool) {
        var e = eq
        if !doc.bands.isEmpty {
            e.mode = .parametric
            e.parametric = Array(doc.bands.prefix(Int(OEQ_MAX_BANDS)))
        } else if !doc.graphicCurve.isEmpty {
            e.mode = .graphic31
            e.graphic31 = GraphicEQ.sample(curve: doc.graphicCurve, at: GraphicEQ.centers31)
        }
        if let pre = doc.preamp { e.preamp = pre }
        e.autoPreamp = true
        eq = e
        currentPresetID = nil
        if saveAsPreset, let name { saveCurrentAsPreset(named: name) }
    }

    func importFile(_ url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { lastMessage = "Could not read \(url.lastPathComponent)"; return }
        let decoder = JSONDecoder()
        if let presets = try? decoder.decode([Preset].self, from: data) {
            for p in presets { var q = p; q.id = UUID(); userPresets.append(q) }
            if let first = userPresets.last { apply(first) }
            lastMessage = "Imported \(presets.count) presets"
            return
        }
        if let preset = try? decoder.decode(Preset.self, from: data) {
            var q = preset; q.id = UUID()
            userPresets.append(q)
            apply(q)
            lastMessage = "Imported “\(q.name)”"
            return
        }
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { return }
        do {
            let doc = try EqualizerAPO.parse(text)
            var name = url.deletingPathExtension().lastPathComponent
            for suffix in [" ParametricEQ", " GraphicEQ", " FixedBandEQ"] where name.hasSuffix(suffix) { name = String(name.dropLast(suffix.count)) }
            applyAPO(doc, name: name, saveAsPreset: true)
            lastMessage = "Imported “\(name)”"
        } catch {
            lastMessage = error.localizedDescription
        }
    }

    func exportText() -> String {
        EqualizerAPO.export(bands: effectiveBands, preamp: appliedPreamp)
    }

    func exportPresetsJSON(_ presets: [Preset]) -> Data? {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? enc.encode(presets)
    }

    // MARK: - AutoEQ

    func loadAutoEQIndex(force: Bool = false) {
        guard !autoEQLoading else { return }
        autoEQLoading = true
        autoEQError = nil
        Task {
            do {
                let entries = try await AutoEQCatalog.loadIndex(forceRefresh: force)
                self.autoEQEntries = entries
            } catch {
                self.autoEQError = "Could not load the AutoEQ database: \(error.localizedDescription)"
            }
            self.autoEQLoading = false
        }
    }

    func applyAutoEQ(_ entry: AutoEQEntry) {
        autoEQLoading = true
        autoEQError = nil
        Task {
            do {
                let doc = try await AutoEQCatalog.loadProfile(entry)
                self.applyAPO(doc, name: "\(entry.name) (\(entry.source))", saveAsPreset: true)
                self.lastMessage = "Loaded AutoEQ correction for \(entry.name)"
            } catch {
                self.autoEQError = "Could not download the profile for \(entry.name)."
            }
            self.autoEQLoading = false
        }
    }

    // MARK: - App lifecycle

    func applyActivationPolicy() {
        NSApp?.setActivationPolicy(showInDock ? .regular : .accessory)
    }

    func shutdown() {
        saveNow()
        silencer.release()
        engine.stop()
    }

    // MARK: - Persistence

    private static var stateURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("OpenEQ", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("settings.json")
    }

    private func load() {
        loading = true
        defer { loading = false }
        guard let data = try? Data(contentsOf: Self.stateURL),
              let s = try? JSONDecoder().decode(PersistedState.self, from: data) else { return }
        eq = s.eq
        effects = s.effects
        spatial = s.spatial
        autoRecenter = s.autoRecenter
        powerOn = s.powerOn
        bypass = s.bypass
        design = s.design
        userPresets = s.userPresets
        currentPresetID = s.currentPresetID
        followSystemDevice = s.followSystemDevice
        selectedDeviceUID = s.selectedDeviceUID
        perDeviceProfiles = s.perDeviceProfiles
        deviceProfiles = s.deviceProfiles
        appVolumes = s.appVolumes.filter { !$0.value.isDefault }
        analyzerMode = s.analyzerMode
        graphRange = s.graphRange
        bufferFrames = s.bufferFrames
        showInDock = s.showInDock
        switchMode = s.switchMode
        guardDisconnect = s.guardDisconnect
        safeVolume = s.safeVolume
        trustedDevices = s.trustedDevices
        softwareVolumes = s.softwareVolumes
    }

    func scheduleSave() {
        guard !loading else { return }
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveNow() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    func saveNow() {
        var s = PersistedState()
        s.eq = eq; s.effects = effects; s.spatial = spatial; s.autoRecenter = autoRecenter; s.powerOn = powerOn; s.bypass = bypass; s.design = design
        s.userPresets = userPresets; s.currentPresetID = currentPresetID
        s.followSystemDevice = followSystemDevice; s.selectedDeviceUID = selectedDeviceUID
        s.perDeviceProfiles = perDeviceProfiles
        var profiles = deviceProfiles
        if perDeviceProfiles, let uid = activeDevice?.uid { profiles[uid] = eq }
        s.deviceProfiles = profiles
        s.appVolumes = appVolumes.filter { !$0.value.isDefault }
        s.analyzerMode = analyzerMode; s.graphRange = graphRange; s.bufferFrames = bufferFrames; s.showInDock = showInDock
        s.switchMode = switchMode; s.guardDisconnect = guardDisconnect; s.safeVolume = safeVolume; s.trustedDevices = trustedDevices
        var volumes = softwareVolumes
        if let uid = activeDevice?.uid { volumes[uid] = effects.softwareVolume }
        s.softwareVolumes = volumes
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(s) { try? data.write(to: Self.stateURL, options: .atomic) }
    }
}
