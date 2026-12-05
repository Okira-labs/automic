import AutomicKit
import Testing

private func airPods(
    supports: Bool = true,
    allowed: Bool = true,
    profile: BluetoothProfile = .a2dp,
    rate: Double = 48_000,
    playing: Bool = false,
    uid: String = "airpods"
) -> HeadsetStatus {
    HeadsetStatus(uid: uid, name: "AirPods Pro", supportsStereoHFP: supports, isStereoHFPAllowed: allowed, profile: profile, sampleRate: rate, isOutputRunning: playing)
}

struct HighQualityMicPolicyTests {
    struct ActionCase: CustomTestStringConvertible, Sendable {
        let name: String
        var wanted = true
        let headset: HeadsetStatus?
        var engaged: String?
        var busy = false
        var recoveryUsed = false
        let expected: HighQualityMicPolicy.Action
        var testDescription: String { name }
    }

    @Test(arguments: [
        ActionCase(name: "idle supported headset switches", headset: airPods(), expected: .engage),
        ActionCase(name: "waits while playback runs", headset: airPods(playing: true), expected: .none),
        ActionCase(name: "waits while another app holds hands-free", headset: airPods(profile: .handsFree, rate: 24_000), expected: .none),
        ActionCase(name: "unsupported headset is left alone", headset: airPods(supports: false), expected: .none),
        ActionCase(name: "blocked by a Bluetooth keyboard", headset: airPods(allowed: false), expected: .none),
        ActionCase(name: "turned off does nothing when not engaged", wanted: false, headset: airPods(), expected: .none),
        ActionCase(name: "no Bluetooth output", headset: nil, expected: .none),
        ActionCase(name: "nothing while a switch runs", headset: airPods(), busy: true, expected: .none),
        ActionCase(name: "engaged in High Stereo stays", headset: airPods(profile: .handsFree, playing: true), engaged: "airpods", expected: .none),
        ActionCase(name: "turned off releases", wanted: false, headset: airPods(profile: .handsFree), engaged: "airpods", expected: .release),
        ActionCase(name: "output changed releases", headset: airPods(uid: "other"), engaged: "airpods", expected: .release),
        ActionCase(name: "output no longer Bluetooth releases", headset: nil, engaged: "airpods", expected: .release),
        ActionCase(name: "keyboard connected releases", headset: airPods(allowed: false, profile: .handsFree), engaged: "airpods", expected: .release),
        ActionCase(name: "Low Stereo recovers while idle", headset: airPods(profile: .handsFree, rate: 24_000), engaged: "airpods", expected: .recover),
        ActionCase(name: "Low Stereo waits for a pause", headset: airPods(profile: .handsFree, rate: 24_000, playing: true), engaged: "airpods", expected: .none),
        ActionCase(name: "Low Stereo recovers only once", headset: airPods(profile: .handsFree, rate: 24_000), engaged: "airpods", recoveryUsed: true, expected: .none),
    ])
    func action(_ testCase: ActionCase) {
        let action = HighQualityMicPolicy.action(wanted: testCase.wanted, headset: testCase.headset, engagedUID: testCase.engaged, isBusy: testCase.busy, recoveryUsed: testCase.recoveryUsed)
        #expect(action == testCase.expected)
    }

    struct StateCase: CustomTestStringConvertible, Sendable {
        let name: String
        var enabled = true
        var pause: HighQualityMicPause?
        let headset: HeadsetStatus?
        var engaged: String?
        var busy = false
        let expected: HighQualityMicState
        var testDescription: String { name }
    }

    @Test(arguments: [
        StateCase(name: "no headset", headset: nil, expected: .noHeadset),
        StateCase(name: "unsupported", headset: airPods(supports: false), expected: .unsupported),
        StateCase(name: "blocked", headset: airPods(allowed: false), expected: .blockedByBluetoothInput),
        StateCase(name: "off", enabled: false, headset: airPods(), expected: .off),
        StateCase(name: "paused for sleep", pause: .sleep, headset: airPods(), expected: .paused(.sleep)),
        StateCase(name: "waiting for a playback pause", headset: airPods(playing: true), expected: .waitingForPlaybackPause),
        StateCase(name: "waiting for another app's microphone", headset: airPods(profile: .handsFree, rate: 16_000), expected: .waitingForMicrophone),
        StateCase(name: "switching", headset: airPods(), engaged: "airpods", busy: true, expected: .switching),
        StateCase(name: "active", headset: airPods(profile: .handsFree), engaged: "airpods", expected: .active(sampleRate: 48_000)),
        StateCase(name: "low quality", headset: airPods(profile: .handsFree, rate: 24_000), engaged: "airpods", expected: .lowQuality(sampleRate: 24_000)),
        StateCase(name: "engaged, profile not changed yet", headset: airPods(), engaged: "airpods", expected: .switching),
    ])
    func state(_ testCase: StateCase) {
        let state = HighQualityMicPolicy.state(enabled: testCase.enabled, pause: testCase.pause, headset: testCase.headset, engagedUID: testCase.engaged, isBusy: testCase.busy)
        #expect(state == testCase.expected)
    }
}
