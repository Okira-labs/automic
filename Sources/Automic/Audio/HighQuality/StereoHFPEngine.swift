// Adapted from Airband (https://github.com/kaedendev/airband), Copyright (c) 2026 Kaeden Murphy,
// MIT License: see ThirdPartyNotices.md.

import CoreAudio
import Foundation

/// How an attempt to switch to Stereo HFP ended.
nonisolated enum StereoHFPEngageOutcome: Equatable, Sendable {
    /// The driver took the request. `reachedHandsFree` is false when it did not report
    /// hands-free within the timeout.
    case engaged(reachedHandsFree: Bool)
    /// Something started playing; switching now would land in 24 kHz. Nothing was sent.
    case outputBusy
    /// Another app holds the headset in hands-free; the driver ignores the request until it
    /// returns to A2DP.
    case waitingForA2DP
    case failed(OSStatus)
    /// A newer request superseded this one.
    case cancelled
}

/// Runs every switch on one serial queue, so a release (fade out, wait for input IO to stop,
/// back to A2DP, wait for A2DP) always finishes before the next switch to Stereo HFP. The waits
/// stay clear of races in Apple's Bluetooth audio driver.
nonisolated final class StereoHFPEngine: @unchecked Sendable {
    private struct Timing {
        /// The driver ignores the switch back to A2DP while the microphone still has IO running.
        var inputIdlePollInterval: TimeInterval = 0.020
        var inputIdleTimeout: TimeInterval = 0.300
        var postInputIdleSettle: TimeInterval = 0.060
        var a2dpPollInterval: TimeInterval = 0.020
        var a2dpTimeout: TimeInterval = 1.0
        /// The driver reconfigures asynchronously after the request.
        var handsFreePollInterval: TimeInterval = 0.025
        var handsFreeTimeout: TimeInterval = 1.5
        var postHandsFreeSettle: TimeInterval = 0.060
    }

    private let timing = Timing()
    private let queue = DispatchQueue(label: "io.github.mrcat71.automic.stereo-hfp", qos: .userInitiated)
    private let volume = StereoHFPVolumeController()
    private let generationLock = NSLock()
    private var latestGeneration: UInt64 = 0
    /// Confined to `queue`: the device switched to Stereo HFP and not released yet.
    private var engagedID: AudioObjectID = 0

    /// Records the newest request; an engage of an older generation stops early. Releases always
    /// run to the end.
    func noteRequest(_ generation: UInt64) {
        generationLock.withLock { latestGeneration = generation }
    }

    func engage(_ id: AudioObjectID, generation: UInt64, completion: @escaping @Sendable (StereoHFPEngageOutcome) -> Void) {
        queue.async { [self] in completion(performEngage(id, generation: generation)) }
    }

    func release(_ id: AudioObjectID, reason: String, completion: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            performRelease(id, reason: reason, waitForA2DP: true)
            completion()
        }
    }

    /// The device is gone: drop the bookkeeping without touching it.
    func forget(_ id: AudioObjectID) {
        queue.async { [self] in
            if engagedID == id { engagedID = 0 }
            volume.reset()
        }
    }

    /// Blocks until queued work is done and the headset was asked back to A2DP. For quitting.
    func shutdownSynchronously() {
        queue.sync {
            guard engagedID != 0 else { return }
            performRelease(engagedID, reason: "Automic is quitting", waitForA2DP: false)
        }
    }

    // MARK: Queue-confined

    private func isCurrent(_ generation: UInt64) -> Bool {
        generationLock.withLock { latestGeneration == generation }
    }

    private func performEngage(_ id: AudioObjectID, generation: UInt64) -> StereoHFPEngageOutcome {
        guard isCurrent(generation) else { return .cancelled }
        guard BluetoothHAL.isAlive(id) else { return .failed(kAudioHardwareBadDeviceError) }
        let inHandsFree = BluetoothHAL.isInHandsFree(id)
        if engagedID == id, inHandsFree { return .engaged(reachedHandsFree: true) }
        // The driver ignores a format change while already in hands-free.
        if inHandsFree { return .waitingForA2DP }
        // The driver only picks 48 kHz High Stereo when the output has no IO running at the
        // switch; otherwise it settles in 24 kHz Low Stereo.
        if BluetoothHAL.isRunningSomewhere(id) { return .outputBusy }

        volume.prepareForEntry(id)
        guard isCurrent(generation) else {
            volume.reset()
            return .cancelled
        }
        let status = BluetoothHAL.setFormat(id, BluetoothHAL.formatStereoHFP)
        guard status == noErr else {
            volume.reset()
            return .failed(status)
        }
        engagedID = id

        let reached = poll(every: timing.handsFreePollInterval, for: timing.handsFreeTimeout) {
            !self.isCurrent(generation) || BluetoothHAL.isInHandsFree(id)
        }
        guard isCurrent(generation) else { return .cancelled }
        guard reached else {
            Log.audio.notice("Device \(id) did not report hands-free within \(Int(self.timing.handsFreeTimeout * 1000)) ms of the switch")
            return .engaged(reachedHandsFree: false)
        }
        volume.applySavedVolumeForIdleEntry(id)
        Thread.sleep(forTimeInterval: timing.postHandsFreeSettle)
        return .engaged(reachedHandsFree: true)
    }

    private func performRelease(_ id: AudioObjectID, reason: String, waitForA2DP: Bool) {
        let wasEngaged = engagedID == id
        if wasEngaged { engagedID = 0 }
        let alive = BluetoothHAL.isAlive(id)
        guard wasEngaged, alive else { return }
        let plan = volume.fadeOutForRelease(id)

        let input = BluetoothHAL.inputDevice(for: id)
        if input != 0 {
            let idle = poll(every: timing.inputIdlePollInterval, for: timing.inputIdleTimeout) { !BluetoothHAL.isRunningSomewhere(input) }
            if !idle {
                Log.audio.notice("Another app is still using the microphone of device \(id); the switch back to A2DP waits until it stops")
            }
            Thread.sleep(forTimeInterval: timing.postInputIdleSettle)
        }

        Log.audio.notice("Switching device \(id) back to A2DP (\(reason, privacy: .public))")
        BluetoothHAL.setFormat(id, BluetoothHAL.formatA2DP)
        if waitForA2DP {
            let back = poll(every: timing.a2dpPollInterval, for: timing.a2dpTimeout) {
                !BluetoothHAL.isAlive(id) || BluetoothHAL.isInA2DP(id)
            }
            if !back {
                Log.audio.notice("Device \(id) was not back in A2DP \(Int(self.timing.a2dpTimeout * 1000)) ms after the switch")
            }
        }
        volume.completeRelease(id, plan: plan)
    }

    private func poll(every interval: TimeInterval, for timeout: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if condition() { return true }
            if Date() >= deadline { return false }
            Thread.sleep(forTimeInterval: interval)
        }
    }
}
