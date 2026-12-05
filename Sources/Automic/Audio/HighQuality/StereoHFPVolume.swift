// Adapted from Airband (https://github.com/kaedendev/airband), Copyright (c) 2026 Kaeden Murphy,
// MIT License: see ThirdPartyNotices.md.

import AudioToolbox
import CoreAudio
import Foundation

/// Output volume writes that keep left and right equal, and only land while the headset is in
/// the expected profile, so a write meant for hands-free never hits A2DP or the other way round.
nonisolated enum StereoVolume {
    @discardableResult
    static func set(_ id: AudioObjectID, _ volume: Float, expectedProfile: UInt32?) -> Bool {
        guard id != 0 else { return false }
        let level = min(max(volume, 0), 1)
        func profileMatches() -> Bool {
            guard let expectedProfile else { return true }
            return BluetoothHAL.profile(id) == expectedProfile
        }

        if BluetoothHAL.isChannelVolumeSettable(id, BluetoothHAL.mainElement) {
            guard profileMatches() else { return false }
            return BluetoothHAL.setChannelVolume(id, BluetoothHAL.mainElement, level) == noErr
        }

        // Both channels explicitly, so a lopsided level is not scaled along; undo the left one
        // if the right one fails.
        if BluetoothHAL.isChannelVolumeSettable(id, BluetoothHAL.leftElement), BluetoothHAL.isChannelVolumeSettable(id, BluetoothHAL.rightElement) {
            guard let priorLeft = BluetoothHAL.channelVolume(id, BluetoothHAL.leftElement),
                  BluetoothHAL.channelVolume(id, BluetoothHAL.rightElement) != nil,
                  profileMatches(),
                  BluetoothHAL.setChannelVolume(id, BluetoothHAL.leftElement, level) == noErr
            else { return false }
            if profileMatches(), BluetoothHAL.setChannelVolume(id, BluetoothHAL.rightElement, level) == noErr {
                return true
            }
            if profileMatches() {
                let status = BluetoothHAL.setChannelVolume(id, BluetoothHAL.leftElement, priorLeft)
                if status != noErr {
                    Log.audio.error("Could not restore the left channel volume after the right one failed: OSStatus \(status)")
                }
            }
            return false
        }

        guard profileMatches() else { return false }
        return BluetoothHAL.setVirtualMainVolume(id, level) == noErr
    }

    /// Centers left and right again when a profile change left them apart.
    static func rebalanceIfDrifted(_ id: AudioObjectID, expectedProfile: UInt32?, preferred: Float?) {
        guard BluetoothHAL.isAlive(id) else { return }
        if let expectedProfile, BluetoothHAL.profile(id) != expectedProfile { return }
        guard let left = BluetoothHAL.channelVolume(id, BluetoothHAL.leftElement),
              let right = BluetoothHAL.channelVolume(id, BluetoothHAL.rightElement),
              abs(left - right) > 0.005
        else { return }
        let target = min(max(preferred ?? max(left, right), 0), 1)
        Log.audio.notice("Re-centering left \(left) and right \(right) at \(target)")
        set(id, target, expectedProfile: expectedProfile)
    }

    static func isBalanceCentered(_ id: AudioObjectID) -> Bool {
        guard let left = BluetoothHAL.channelVolume(id, BluetoothHAL.leftElement),
              let right = BluetoothHAL.channelVolume(id, BluetoothHAL.rightElement)
        else { return true }
        return abs(left - right) <= 0.015
    }

    static func read(_ id: AudioObjectID) -> Float? {
        if let main = BluetoothHAL.virtualMainVolume(id) { return main }
        if let left = BluetoothHAL.channelVolume(id, BluetoothHAL.leftElement), let right = BluetoothHAL.channelVolume(id, BluetoothHAL.rightElement) {
            return (left + right) / 2
        }
        return nil
    }

    /// Every readable level, so a push to one channel is caught too.
    static func levels(_ id: AudioObjectID) -> [Float] {
        [BluetoothHAL.virtualMainVolume(id), BluetoothHAL.channelVolume(id, BluetoothHAL.leftElement), BluetoothHAL.channelVolume(id, BluetoothHAL.rightElement)].compactMap(\.self)
    }
}

/// What `fadeOutForRelease` learned before the switch back to A2DP.
nonisolated struct StereoHFPReleasePlan: Sendable {
    let generation: UInt64
    let manualVolume: Float?
    let isAlive: Bool
}

/// Keeps the volume where the user had it across A2DP and Stereo HFP switches.
///
/// When the headset enters hands-free, bluetoothd brings it up at its own cached hands-free
/// volume, which can be far louder than the A2DP level the user listens at. This controller:
/// - remembers the A2DP volume before the switch;
/// - when nothing plays (the normal case), writes that volume back as soon as the headset is in
///   hands-free and keeps writing it through bluetoothd's settle window;
/// - when something plays, holds the volume at 0 while bluetoothd pushes its level, then fades
///   in to the remembered one;
/// - fades out before switching back to A2DP, so the switch does not pop, and carries a volume
///   the user set during hands-free over to A2DP;
/// - re-centers left and right after each switch.
nonisolated final class StereoHFPVolumeController: @unchecked Sendable {
    private struct Config {
        var fadeOutDuration: TimeInterval = 0.06
        var fadeOutSteps = 4
        var fadeOutMaxDuration: TimeInterval = 0.12
        var postFadeOutSettle: TimeInterval = 0.015
        var entryFadeInDuration: TimeInterval = 0.14
        var entryFadeInSteps = 8
        var entrySettleDelay: TimeInterval = 0.85
        var volumeSyncInterval: TimeInterval = 0.15
        var volumeSyncTimeout: TimeInterval = 2.0
        var rebalanceCheckDelays: [TimeInterval] = [0.15, 0.45, 0.90]
        /// After an idle entry, write the saved volume again at these delays from the switch.
        var idleEntryReassertDelays: [TimeInterval] = [0.25, 0.60, 0.95]
        /// Any change this soon after hands-free first shows is bluetoothd, never the user.
        var idleEntrySpikeWindow: TimeInterval = 0.40
        /// Levels at or below this are bluetoothd's stale cache after a fade, never the user's.
        var staleVolumeCeiling: Float = 0.06
        /// Never remember or restore a level this low: it is left over from a fade.
        var minimumRestorableVolume: Float = 0.02
    }

    private struct IdleEntryRestore {
        let target: Float
        let startedAt = Date()
        /// When hands-free first showed and `target` was written.
        var appliedAt: Date?
        /// Levels bluetoothd pushed during bring-up; seeing one again is bluetoothd, not the user.
        var staleLevels: [Float] = []
        var userTookOver = false
    }

    private let config = Config()
    private let queue = DispatchQueue(label: "io.github.mrcat71.automic.stereo-hfp-volume", qos: .userInitiated)
    private let listenerQueue = DispatchQueue(label: "io.github.mrcat71.automic.stereo-hfp-volume-listeners", qos: .userInitiated)

    // Confined to `queue`.
    private var generation: UInt64 = 0
    private var savedA2DPVolume: Float?
    private var settledHandsFreeLevel: Float?
    private var syncVolumeToA2DP = false
    private var isFadedOut = false
    private var awaitingEntryFadeIn = false
    private var balanceWasCentered = true
    private var idleRestore: IdleEntryRestore?
    private var listeners: [ListenerToken] = []
    private var pendingWork: [DispatchWorkItem] = []

    /// Blocking; call right before asking for Stereo HFP.
    func prepareForEntry(_ id: AudioObjectID) {
        queue.sync {
            generation &+= 1
            let generation = generation
            cancelPendingWork()
            settledHandsFreeLevel = nil
            syncVolumeToA2DP = false

            let wasMidTransition = isFadedOut || awaitingEntryFadeIn
            if !wasMidTransition {
                balanceWasCentered = StereoVolume.isBalanceCentered(id)
            }
            // The A2DP level is the user's volume; read another profile's only when there is nothing better.
            if BluetoothHAL.isInA2DP(id) || (savedA2DPVolume == nil && !wasMidTransition) {
                snapshotVolume(id)
            }
            isFadedOut = false
            awaitingEntryFadeIn = false

            guard let target = savedA2DPVolume, target >= config.minimumRestorableVolume else {
                schedule(after: config.entrySettleDelay) { [self] in
                    guard self.generation == generation, BluetoothHAL.isInHandsFree(id) else { return }
                    settledHandsFreeLevel = StereoVolume.read(id)
                }
                scheduleRebalanceChecks(id, expectedProfile: BluetoothHAL.profileHandsFree, preferred: savedA2DPVolume, generation: generation)
                return
            }

            guard BluetoothHAL.isRunningSomewhere(id) else {
                beginIdleEntryRestore(id, target: target, generation: generation)
                return
            }

            // Playing: hold the volume at 0 while bluetoothd pushes its cached level, then fade in.
            awaitingEntryFadeIn = true
            installListeners(id) { [self] in clampEntryVolume(id, generation: generation) }
            schedule(after: config.entrySettleDelay) { [self] in fadeIn(id, generation: generation) }
        }
    }

    /// Call once the headset reports hands-free after the switch.
    func applySavedVolumeForIdleEntry(_ id: AudioObjectID) {
        queue.async { [self] in handleIdleRestoreEvent(id, generation: generation) }
    }

    /// Blocking: remembers a volume the user set during hands-free and fades out if playing. Send
    /// A2DP after it returns, then call `completeRelease`.
    func fadeOutForRelease(_ id: AudioObjectID) -> StereoHFPReleasePlan {
        queue.sync { fadeOut(id) }
    }

    func completeRelease(_ id: AudioObjectID, plan: StereoHFPReleasePlan) {
        queue.async { [self] in
            guard generation == plan.generation else { return }
            if let manual = plan.manualVolume, syncVolumeToA2DP, plan.isAlive {
                syncToA2DP(id, volume: manual, generation: plan.generation, startedAt: Date())
            } else {
                settledHandsFreeLevel = nil
                isFadedOut = false
                if plan.isAlive {
                    scheduleRebalanceChecks(id, expectedProfile: BluetoothHAL.profileA2DP, preferred: plan.manualVolume ?? savedA2DPVolume, generation: plan.generation)
                }
            }
        }
    }

    func reset() {
        queue.async { [self] in
            generation &+= 1
            awaitingEntryFadeIn = false
            idleRestore = nil
            cancelPendingWork()
            savedA2DPVolume = nil
            settledHandsFreeLevel = nil
            syncVolumeToA2DP = false
            isFadedOut = false
            balanceWasCentered = true
        }
    }

    // MARK: Queue-confined

    private func fadeOut(_ id: AudioObjectID) -> StereoHFPReleasePlan {
        generation &+= 1
        let generation = generation
        // During bring-up the volume is bluetoothd's or ours, unless the user already changed it.
        let wasClamped = awaitingEntryFadeIn || (idleRestore.map { !$0.userTookOver } ?? false)
        awaitingEntryFadeIn = false
        idleRestore = nil
        cancelPendingWork()

        let isAlive = BluetoothHAL.isAlive(id)
        let inHandsFree = isAlive && BluetoothHAL.isInHandsFree(id)
        let isPlaying = isAlive && BluetoothHAL.isRunningSomewhere(id)
        let current = isAlive ? StereoVolume.read(id) : nil

        if !isFadedOut, !wasClamped {
            balanceWasCentered = StereoVolume.isBalanceCentered(id)
        }

        var manualVolume: Float?
        if let current, inHandsFree, !isFadedOut, !wasClamped,
           let reference = settledHandsFreeLevel ?? savedA2DPVolume, abs(current - reference) > 0.025 {
            manualVolume = current
            syncVolumeToA2DP = true
            if current >= config.minimumRestorableVolume {
                savedA2DPVolume = current
            }
        }

        if inHandsFree, isPlaying, !wasClamped, let start = current, start > 0.005 {
            isFadedOut = true
            let steps = max(config.fadeOutSteps, 1)
            let deadline = Date().addingTimeInterval(config.fadeOutMaxDuration)
            for step in 1...steps {
                if Date() >= deadline {
                    StereoVolume.set(id, 0, expectedProfile: BluetoothHAL.profileHandsFree)
                    break
                }
                let eased = 0.5 * (1 - cosf(Float(step) / Float(steps) * .pi))
                StereoVolume.set(id, max(0, start * (1 - eased)), expectedProfile: BluetoothHAL.profileHandsFree)
                if step < steps { Thread.sleep(forTimeInterval: config.fadeOutDuration / Double(steps)) }
            }
            Thread.sleep(forTimeInterval: config.postFadeOutSettle)
        }
        return StereoHFPReleasePlan(generation: generation, manualVolume: manualVolume, isAlive: isAlive)
    }

    private func snapshotVolume(_ id: AudioObjectID) {
        guard let volume = StereoVolume.read(id), volume >= config.minimumRestorableVolume else { return }
        savedA2DPVolume = volume
    }

    private func beginIdleEntryRestore(_ id: AudioObjectID, target: Float, generation: UInt64) {
        idleRestore = IdleEntryRestore(target: target)
        installListeners(id) { [self] in handleIdleRestoreEvent(id, generation: generation) }
        let delays = config.idleEntryReassertDelays.sorted()
        for delay in delays {
            schedule(after: delay) { [self] in
                handleIdleRestoreEvent(id, generation: generation)
                if delay == delays.last { finishIdleEntryRestore(id, generation: generation) }
            }
        }
    }

    /// Runs on every profile or volume change, the hands-free hook and each re-assert tick.
    private func handleIdleRestoreEvent(_ id: AudioObjectID, generation: UInt64) {
        guard self.generation == generation, var restore = idleRestore, !restore.userTookOver,
              BluetoothHAL.isAlive(id), BluetoothHAL.isInHandsFree(id)
        else { return }
        let tolerance: Float = 0.01
        let offTarget = StereoVolume.levels(id).filter { abs($0 - restore.target) > tolerance }

        guard let appliedAt = restore.appliedAt else {
            // First look at hands-free: whatever is there is bluetoothd's cached level.
            restore.appliedAt = Date()
            restore.staleLevels = offTarget
            idleRestore = restore
            if !offTarget.isEmpty {
                Log.audio.notice("Restoring volume \(restore.target) over bluetoothd's cached hands-free level")
                StereoVolume.set(id, restore.target, expectedProfile: BluetoothHAL.profileHandsFree)
            }
            return
        }
        guard !offTarget.isEmpty else { return }

        let inSpikeWindow = Date().timeIntervalSince(appliedAt) <= config.idleEntrySpikeWindow
        let isBluetoothdPush = offTarget.allSatisfy { level in
            level <= config.staleVolumeCeiling || restore.staleLevels.contains { abs($0 - level) <= tolerance }
        }
        if inSpikeWindow || isBluetoothdPush {
            if inSpikeWindow {
                restore.staleLevels.append(contentsOf: offTarget)
                idleRestore = restore
            }
            StereoVolume.set(id, restore.target, expectedProfile: BluetoothHAL.profileHandsFree)
        } else {
            restore.userTookOver = true
            idleRestore = restore
            Log.audio.notice("Volume changed by hand during the switch; no longer restoring \(restore.target)")
        }
    }

    private func finishIdleEntryRestore(_ id: AudioObjectID, generation: UInt64) {
        guard self.generation == generation, let restore = idleRestore else { return }
        // Hands-free showed late: keep watching until bluetoothd's spike window after it passed.
        let sinceApplied = restore.appliedAt.map { Date().timeIntervalSince($0) } ?? 0
        if !restore.userTookOver,
           restore.appliedAt == nil || sinceApplied < config.idleEntrySpikeWindow,
           Date().timeIntervalSince(restore.startedAt) < config.volumeSyncTimeout {
            schedule(after: config.volumeSyncInterval) { [self] in
                handleIdleRestoreEvent(id, generation: generation)
                finishIdleEntryRestore(id, generation: generation)
            }
            return
        }
        idleRestore = nil
        removeListeners()
        guard BluetoothHAL.isInHandsFree(id) else { return }
        settledHandsFreeLevel = StereoVolume.read(id)
        if !restore.userTookOver {
            scheduleRebalanceChecks(id, expectedProfile: BluetoothHAL.profileHandsFree, preferred: restore.target, generation: generation)
        }
    }

    private func clampEntryVolume(_ id: AudioObjectID, generation: UInt64) {
        guard self.generation == generation, awaitingEntryFadeIn, BluetoothHAL.isAlive(id), BluetoothHAL.isInHandsFree(id) else { return }
        if StereoVolume.levels(id).contains(where: { $0 > 0.002 }) {
            StereoVolume.set(id, 0, expectedProfile: BluetoothHAL.profileHandsFree)
        }
    }

    private func fadeIn(_ id: AudioObjectID, generation: UInt64) {
        guard self.generation == generation else { return }
        awaitingEntryFadeIn = false
        removeListeners()
        guard BluetoothHAL.isAlive(id), BluetoothHAL.isInHandsFree(id), let target = savedA2DPVolume, target > 0.001 else { return }
        Log.audio.notice("Fading the volume in to \(target) after the switch")
        let steps = max(config.entryFadeInSteps, 1)
        StereoVolume.set(id, 0, expectedProfile: BluetoothHAL.profileHandsFree)
        for step in 1...steps {
            guard self.generation == generation else { return }
            let level = target * sinf(Float(step) / Float(steps) * .pi / 2)
            guard StereoVolume.set(id, level, expectedProfile: BluetoothHAL.profileHandsFree) else { break }
            if step < steps { Thread.sleep(forTimeInterval: config.entryFadeInDuration / Double(steps)) }
        }
        StereoVolume.set(id, target, expectedProfile: BluetoothHAL.profileHandsFree)
        settledHandsFreeLevel = StereoVolume.read(id) ?? target
        scheduleRebalanceChecks(id, expectedProfile: BluetoothHAL.profileHandsFree, preferred: target, generation: generation)
    }

    private func syncToA2DP(_ id: AudioObjectID, volume: Float, generation: UInt64, startedAt: Date) {
        guard self.generation == generation, BluetoothHAL.isAlive(id) else { return }
        if BluetoothHAL.isInA2DP(id) {
            if StereoVolume.set(id, volume, expectedProfile: BluetoothHAL.profileA2DP) {
                Log.audio.notice("Carried the hands-free volume \(volume) over to A2DP")
            }
            syncVolumeToA2DP = false
            settledHandsFreeLevel = nil
            isFadedOut = false
            scheduleRebalanceChecks(id, expectedProfile: BluetoothHAL.profileA2DP, preferred: volume, generation: generation)
            return
        }
        guard Date().timeIntervalSince(startedAt) < config.volumeSyncTimeout else {
            syncVolumeToA2DP = false
            return
        }
        schedule(after: config.volumeSyncInterval) { [self] in
            syncToA2DP(id, volume: volume, generation: generation, startedAt: startedAt)
        }
    }

    private func scheduleRebalanceChecks(_ id: AudioObjectID, expectedProfile: UInt32, preferred: Float?, generation: UInt64) {
        guard balanceWasCentered else { return }
        for delay in config.rebalanceCheckDelays {
            schedule(after: delay) { [self] in
                guard self.generation == generation else { return }
                StereoVolume.rebalanceIfDrifted(id, expectedProfile: expectedProfile, preferred: preferred)
            }
        }
    }

    private func installListeners(_ id: AudioObjectID, onChange: @escaping @Sendable () -> Void) {
        let addresses = [
            BluetoothHAL.address(BluetoothHAL.currentProfile),
            BluetoothHAL.address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioObjectPropertyScopeOutput),
            BluetoothHAL.address(kAudioDevicePropertyVolumeScalar, scope: kAudioObjectPropertyScopeOutput, element: kAudioObjectPropertyElementWildcard),
        ]
        for address in addresses {
            if let token = BluetoothHAL.listen(id, address, queue: listenerQueue, { [weak self] in self?.queue.async(execute: onChange) }) {
                listeners.append(token)
            }
        }
    }

    private func removeListeners() {
        listeners.forEach { $0.invalidate() }
        listeners.removeAll()
    }

    private func schedule(after delay: TimeInterval, _ body: @escaping @Sendable () -> Void) {
        let item = DispatchWorkItem(block: body)
        pendingWork.append(item)
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func cancelPendingWork() {
        pendingWork.forEach { $0.cancel() }
        pendingWork.removeAll()
        removeListeners()
    }
}
