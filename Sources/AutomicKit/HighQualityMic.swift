import Foundation

/// The Bluetooth audio profile Apple's Bluetooth audio driver reports for a headset.
public enum BluetoothProfile: Equatable, Sendable {
    /// A2DP: stereo playback, no microphone.
    case a2dp
    /// Hands-free (SCO): playback and microphone together. Mono 16 kHz, 24 kHz Low Stereo, or
    /// 48 kHz High Stereo on headsets that support Stereo HFP.
    case handsFree
    case other
}

/// What Automic reads from the Bluetooth headset that is the default output.
public struct HeadsetStatus: Equatable, Sendable {
    public var uid: String
    public var name: String
    /// The headset can carry stereo output alongside its microphone, and the driver accepts the
    /// request to switch to it.
    public var supportsStereoHFP: Bool
    /// False while a connected Bluetooth keyboard, mouse or game controller makes macOS refuse
    /// Stereo HFP.
    public var isStereoHFPAllowed: Bool
    public var profile: BluetoothProfile
    public var sampleRate: Double
    /// Some app is playing to it right now.
    public var isOutputRunning: Bool

    public init(uid: String, name: String, supportsStereoHFP: Bool, isStereoHFPAllowed: Bool = true, profile: BluetoothProfile, sampleRate: Double, isOutputRunning: Bool) {
        self.uid = uid
        self.name = name
        self.supportsStereoHFP = supportsStereoHFP
        self.isStereoHFPAllowed = isStereoHFPAllowed
        self.profile = profile
        self.sampleRate = sampleRate
        self.isOutputRunning = isOutputRunning
    }

    public var canUseStereoHFP: Bool { supportsStereoHFP && isStereoHFPAllowed }
    /// Hands-free at 44.1 kHz or more: stereo music quality with the microphone available.
    public var isHighStereo: Bool { profile == .handsFree && sampleRate >= 44_100 }
    /// Hands-free below that: the 24 kHz Low Stereo the driver picks when playback was running
    /// at the switch, or 16 kHz mono.
    public var isLowQuality: Bool { profile == .handsFree && sampleRate > 0 && sampleRate < 44_100 }
}

/// Why High Stereo is released for now although it is turned on.
public enum HighQualityMicPause: Equatable, Sendable {
    case sleep
    /// Nobody touched the Mac for a while and nothing is playing: Stereo HFP costs battery and
    /// takes the stem press for call mute.
    case idle
}

/// What the panel and Settings show.
public enum HighQualityMicState: Equatable, Sendable {
    /// The default output is not a Bluetooth headset.
    case noHeadset
    /// The headset cannot carry stereo with its microphone.
    case unsupported
    /// A Bluetooth keyboard, mouse or controller is connected.
    case blockedByBluetoothInput
    case off
    case paused(HighQualityMicPause)
    /// Switching while something plays lands in 24 kHz, so Automic waits for a pause.
    case waitingForPlaybackPause
    /// Another app has the headset in hands-free already; the driver ignores the request until it
    /// lets go of the microphone.
    case waitingForMicrophone
    case switching
    case active(sampleRate: Double)
    case lowQuality(sampleRate: Double)
}

/// Decides when to switch the headset that is the default output to 48 kHz Stereo HFP, and back.
public enum HighQualityMicPolicy {
    public enum Action: Equatable, Sendable {
        case none
        case engage
        case release
        /// Release, then engage again: the switch landed in Low Stereo because playback started
        /// at the same moment.
        case recover
    }

    /// - Parameters:
    ///   - wanted: turned on and not paused.
    ///   - headset: the default output when it is a Bluetooth headset.
    ///   - engagedUID: the headset Automic switched to Stereo HFP and has not released.
    ///   - isBusy: a switch or release is still running.
    ///   - recoveryUsed: `recover` already ran since High Stereo was turned on.
    public static func action(wanted: Bool, headset: HeadsetStatus?, engagedUID: String?, isBusy: Bool, recoveryUsed: Bool) -> Action {
        guard !isBusy else { return .none }
        if let engagedUID {
            guard wanted, let headset, headset.uid == engagedUID, headset.canUseStereoHFP else { return .release }
            if headset.isLowQuality, !headset.isOutputRunning, !recoveryUsed { return .recover }
            return .none
        }
        guard wanted, let headset, headset.canUseStereoHFP else { return .none }
        // The driver ignores the request while already in hands-free, and picks 24 kHz instead
        // of 48 kHz while output is running.
        guard headset.profile != .handsFree, !headset.isOutputRunning else { return .none }
        return .engage
    }

    public static func state(enabled: Bool, pause: HighQualityMicPause?, headset: HeadsetStatus?, engagedUID: String?, isBusy: Bool) -> HighQualityMicState {
        guard let headset else { return .noHeadset }
        guard headset.supportsStereoHFP else { return .unsupported }
        guard headset.isStereoHFPAllowed else { return .blockedByBluetoothInput }
        guard enabled else { return isBusy ? .switching : .off }
        if let pause { return .paused(pause) }
        if isBusy { return .switching }
        if engagedUID == headset.uid {
            if headset.isHighStereo { return .active(sampleRate: headset.sampleRate) }
            if headset.isLowQuality { return .lowQuality(sampleRate: headset.sampleRate) }
            return .switching
        }
        if headset.profile == .handsFree { return .waitingForMicrophone }
        if headset.isOutputRunning { return .waitingForPlaybackPause }
        return .switching
    }
}
