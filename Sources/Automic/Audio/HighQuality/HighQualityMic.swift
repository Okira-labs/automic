import AppKit
import AutomicKit
import CoreAudio
import CoreGraphics
import Foundation
import Observation

/// Keeps the Bluetooth headset that is the default output in 48 kHz Stereo HFP while High-quality
/// microphone is on, so an app opening its microphone no longer drops playback to call audio.
///
/// Normally macOS plays to headphones over A2DP and switches them to the hands-free profile the
/// moment an app opens their microphone: 16 kHz mono, or 24 kHz on newer headsets. AirPods Pro 2
/// and later and AirPods 4 can also carry 48 kHz stereo in hands-free (Stereo HFP), but macOS
/// only uses it when the switch happens while nothing plays. Automic asks for it ahead of time,
/// while the output is idle, and lets go when it is turned off, the output changes, the Mac
/// sleeps, the Mac sits idle, or Automic quits.
@Observable
final class HighQualityMic {
    static let shared = HighQualityMic()

    /// The default output, when it is a Bluetooth headset.
    private(set) var headset: HeadsetStatus?
    private(set) var pause: HighQualityMicPause?
    private(set) var engagedUID: String?
    private var engageInFlight = false
    private var releasesInFlight = 0

    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let engine = StereoHFPEngine()
    @ObservationIgnored private var outputID: AudioObjectID = 0
    @ObservationIgnored private var engagedID: AudioObjectID = 0
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var recoveryUsed = false
    /// A headset the driver refused the switch for; not asked again until it reconnects or the
    /// setting is turned off and on.
    @ObservationIgnored private var refusedUID: String?
    @ObservationIgnored private var systemListeners: [ListenerToken] = []
    @ObservationIgnored private var deviceListeners: [ListenerToken] = []
    @ObservationIgnored private var observedID: AudioObjectID = 0
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var wakeTask: Task<Void, Never>?
    @ObservationIgnored private var idleTimer: Timer?
    @ObservationIgnored private var workspaceObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var isSample = false

    @ObservationIgnored private let listenerQueue = DispatchQueue(label: "io.github.mrcat71.automic.high-quality-mic-listeners")
    /// Releases after this long without keyboard or mouse input, unless something plays.
    private static let idleLimit: TimeInterval = 10 * 60
    /// The driver changes several properties per switch; one refresh covers them.
    private static let debounce = Duration.milliseconds(150)

    init(settings: AppSettings = .shared) {
        self.settings = settings
    }

    var state: HighQualityMicState {
        HighQualityMicPolicy.state(enabled: settings.highQualityMic, pause: pause, headset: headset, engagedUID: engagedUID, isBusy: engageInFlight || releasesInFlight > 0)
    }

    func start() {
        let system = AudioObjectID(kAudioObjectSystemObject)
        for selector in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices] {
            if let token = BluetoothHAL.listen(system, BluetoothHAL.address(selector), queue: listenerQueue, { [weak self] in self?.listenerFired() }) {
                systemListeners.append(token)
            }
        }
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setPause(.sleep) }
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                // Device IDs can change across sleep; give CoreAudio a moment before looking again.
                MainActor.assumeIsolated {
                    self?.wakeTask?.cancel()
                    self?.wakeTask = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(1.5))
                        guard !Task.isCancelled else { return }
                        self?.setPause(nil)
                    }
                }
            },
        ]
        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkIdle() }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        idleTimer = timer
        refresh()
    }

    func setEnabled(_ enabled: Bool) {
        settings.highQualityMic = enabled
        refusedUID = nil
        recoveryUsed = false
        if pause == .idle { pause = nil }
        Log.audio.notice("High-quality microphone turned \(enabled ? "on" : "off", privacy: .public)")
        refresh()
    }

    /// Blocks until the headset was asked back to A2DP, so quitting never leaves it in Stereo HFP.
    func shutdown() {
        guard !isSample else { return }
        bumpGeneration()
        engagedID = 0
        engagedUID = nil
        engine.shutdownSynchronously()
    }

    // MARK: Refresh

    private nonisolated func listenerFired() {
        Task { @MainActor [weak self] in self?.scheduleRefresh() }
    }

    private func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: Self.debounce)
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }

    private func refresh() {
        guard !isSample else { return }
        do {
            outputID = try AudioSystem.defaultDevice(.output)
        } catch {
            Log.audio.error("\(error.localizedDescription, privacy: .public)")
            outputID = 0
        }
        let status = BluetoothHAL.status(outputID)
        if status != headset { headset = status }
        observe(status == nil ? 0 : outputID)

        if engagedID != 0, !BluetoothHAL.isAlive(engagedID) {
            Log.audio.notice("The headset in Stereo HFP disconnected")
            bumpGeneration()
            engine.forget(engagedID)
            engagedID = 0
            engagedUID = nil
            engageInFlight = false
        }
        if let refusedUID, status?.uid != refusedUID {
            self.refusedUID = nil
        }
        evaluate()
    }

    private func evaluate() {
        let wanted = settings.highQualityMic && pause == nil && (headset.map { $0.uid != refusedUID } ?? false)
        let action = HighQualityMicPolicy.action(wanted: wanted, headset: headset, engagedUID: engagedUID, isBusy: engageInFlight || releasesInFlight > 0, recoveryUsed: recoveryUsed)
        switch action {
        case .none:
            break
        case .engage:
            engage()
        case .release:
            release(reason: releaseReason())
        case .recover:
            // Release now; once back in A2DP the next refresh switches again while idle.
            recoveryUsed = true
            Log.audio.notice("The switch landed in \(self.headset?.sampleRate ?? 0) Hz instead of 48 kHz; switching again while nothing plays")
            release(reason: "recovering 48 kHz")
        }
    }

    private func releaseReason() -> String {
        if !settings.highQualityMic { return "turned off" }
        if let pause { return pause == .sleep ? "the Mac is going to sleep" : "the Mac is idle" }
        if headset == nil || headset?.uid != engagedUID { return "the output changed" }
        return "Stereo HFP is not available"
    }

    // MARK: Switching

    private func engage() {
        guard let headset, outputID != 0 else { return }
        let id = outputID
        let generation = bumpGeneration()
        engagedID = id
        engagedUID = headset.uid
        engageInFlight = true
        Log.audio.notice("Switching \(headset.name, privacy: .public) to 48 kHz Stereo HFP")
        engine.engage(id, generation: generation) { [weak self] outcome in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.engageFinished(outcome, id: id, generation: generation) }
            }
        }
    }

    private func engageFinished(_ outcome: StereoHFPEngageOutcome, id: AudioObjectID, generation: UInt64) {
        guard generation == self.generation, engagedID == id else { return }
        engageInFlight = false
        switch outcome {
        case .engaged:
            // The sample rate settles a moment after the profile; look again.
            for delay in [0.35, 1.05] {
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(delay))
                    guard let self, self.generation == generation else { return }
                    self.refresh()
                }
            }
        case .outputBusy, .waitingForA2DP:
            engagedID = 0
            engagedUID = nil
        case .failed(let status):
            Log.audio.error("\(CoreAudioError(operation: "switch to Stereo HFP", status: status).localizedDescription, privacy: .public)")
            refusedUID = engagedUID
            engagedID = 0
            engagedUID = nil
        case .cancelled:
            return
        }
        refresh()
    }

    private func release(reason: String) {
        let id = engagedID
        bumpGeneration()
        engagedID = 0
        engagedUID = nil
        engageInFlight = false
        guard id != 0 else { return }
        releasesInFlight += 1
        Log.audio.notice("Releasing Stereo HFP: \(reason, privacy: .public)")
        engine.release(id, reason: reason) { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.releasesInFlight -= 1
                    self.refresh()
                }
            }
        }
    }

    @discardableResult
    private func bumpGeneration() -> UInt64 {
        generation &+= 1
        engine.noteRequest(generation)
        return generation
    }

    // MARK: Pauses

    private func setPause(_ pause: HighQualityMicPause?) {
        guard self.pause != pause else { return }
        self.pause = pause
        if let pause {
            Log.audio.notice("Pausing Stereo HFP: \(pause == .sleep ? "sleep" : "idle", privacy: .public)")
        }
        refresh()
    }

    private func checkIdle() {
        guard settings.highQualityMic, !isSample else { return }
        // ~0 is kCGAnyInputEventType: the most recent keyboard, mouse or trackpad event.
        let idle = CGEventType(rawValue: ~0).map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) } ?? 0
        if pause == .idle {
            if idle < 30 { setPause(nil) }
        } else if pause == nil, engagedUID != nil, idle >= Self.idleLimit, headset?.isOutputRunning != true {
            setPause(.idle)
        }
    }

    private func observe(_ id: AudioObjectID) {
        guard id != observedID else { return }
        deviceListeners.forEach { $0.invalidate() }
        deviceListeners.removeAll()
        observedID = id
        guard id != 0 else { return }
        for selector in [BluetoothHAL.currentProfile, BluetoothHAL.stereoHFPSupported, BluetoothHAL.stereoHFPAllowed, kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioDevicePropertyDeviceIsAlive] {
            if let token = BluetoothHAL.listen(id, BluetoothHAL.address(selector), queue: listenerQueue, { [weak self] in self?.listenerFired() }) {
                deviceListeners.append(token)
            }
        }
    }

    // MARK: Sample data

    /// AirPods in High Stereo, for the settings snapshot.
    func loadSample() {
        isSample = true
        settings.highQualityMic = true
        headset = HeadsetStatus(uid: "sample-airpods-out", name: "AirPods Pro", supportsStereoHFP: true, profile: .handsFree, sampleRate: 48_000, isOutputRunning: true)
        engagedUID = "sample-airpods-out"
    }
}
