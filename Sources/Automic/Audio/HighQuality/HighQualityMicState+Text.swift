import AutomicKit
import Foundation

extension HighQualityMicState {
    var isActive: Bool {
        if case .active = self { return true }
        return false
    }

    /// A short status line for the panel and Settings.
    var summary: String {
        switch self {
        case .noHeadset: "No Bluetooth headphones in use"
        case .unsupported: "These headphones cannot keep stereo with the mic on"
        case .blockedByBluetoothInput: "Blocked by a Bluetooth keyboard or mouse"
        case .off: "Off: call audio while the mic is on"
        case .paused(.sleep): "Paused while the Mac sleeps"
        case .paused(.idle): "Paused while the Mac is idle"
        case .waitingForPlaybackPause: "Switches at the next pause in playback"
        case .waitingForMicrophone: "Switches once the mic is free"
        case .switching: "Switching…"
        case .active(let rate): "\(Self.kilohertz(rate)) stereo, mic ready"
        case .lowQuality(let rate): "\(Self.kilohertz(rate)): playback ran at the switch"
        }
    }

    private static func kilohertz(_ rate: Double) -> String {
        (rate / 1000).formatted(.number.precision(.fractionLength(0...1))) + " kHz"
    }
}
