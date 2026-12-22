import AutomicKit
import Foundation
import Testing

struct SwitchPolicyTests {
    private let ranking = PriorityList(entries: [
        PriorityEntry(uid: "headset", name: "Work Headset"),
        PriorityEntry(uid: "usb-mic", name: "Home Mic"),
        PriorityEntry(uid: "builtin", name: "MacBook Microphone"),
    ])
    private let start = Date(timeIntervalSinceReferenceDate: 1000)

    @Test(arguments: [
        (["headset", "builtin"], "builtin", "headset"),
        (["usb-mic", "builtin"], "builtin", "usb-mic"),
        (["usb-mic", "builtin"], "usb-mic", nil),
        (["builtin"], "headset", "builtin"),
        ([], "builtin", nil),
        (["unranked"], "builtin", nil),
    ] as [(Set<String>, String?, String?)])
    func picksTheHighestConnected(connected: Set<String>, current: String?, expected: String?) {
        var policy = SwitchPolicy()
        policy.devicesChanged(connected: connected, at: start)
        #expect(policy.decide(list: ranking, connected: connected, current: current) == expected)
    }

    @Test func ownChangeIsNotAManualPick() {
        var policy = SwitchPolicy()
        policy.devicesChanged(connected: [], at: start)
        #expect(policy.decide(list: ranking, connected: ["headset", "builtin"], current: "builtin") == "headset")
        // Long after the device change, the notification for Automic's own switch arrives.
        #expect(policy.defaultChanged(to: "headset", at: start + 30) == false)
        #expect(!policy.isOverridden)
    }

    @Test func manualPickIsKeptUntilTheNextDeviceChange() {
        var policy = SwitchPolicy()
        let connected: Set<String> = ["headset", "builtin"]
        policy.devicesChanged(connected: connected, at: start)
        _ = policy.decide(list: ranking, connected: connected, current: "builtin")
        _ = policy.defaultChanged(to: "headset", at: start + 1)

        #expect(policy.defaultChanged(to: "builtin", at: start + 60) == false)
        #expect(policy.isOverridden)
        #expect(policy.decide(list: ranking, connected: connected, current: "builtin") == nil)

        policy.devicesChanged(connected: connected, at: start + 120)
        #expect(!policy.isOverridden)
        #expect(policy.decide(list: ranking, connected: connected, current: "builtin") == "headset")
    }

    @Test func rankingChangeEndsTheManualPick() {
        var policy = SwitchPolicy()
        _ = policy.defaultChanged(to: "builtin", at: start)
        #expect(policy.isOverridden)
        policy.rankingChanged()
        #expect(policy.decide(list: ranking, connected: ["headset", "builtin"], current: "builtin") == "headset")
    }

    @Test(arguments: [
        (1.5, true, false),
        (2.9, true, false),
        (3.0, false, true),
        (10, false, true),
    ])
    func systemFollowUpAfterADeviceChange(after seconds: Double, reapply: Bool, overridden: Bool) {
        var policy = SwitchPolicy(settleInterval: 3)
        policy.devicesChanged(connected: ["headset", "builtin"], at: start)
        // A device disconnects and macOS moves the default to one that was connected all along.
        policy.devicesChanged(connected: ["builtin"], at: start + 60)
        #expect(policy.defaultChanged(to: "builtin", at: start + 60 + seconds) == reapply)
        #expect(policy.isOverridden == overridden)
    }

    @Test(arguments: [
        (2.0, true),
        (6.0, true),
        (14.9, true),
        (15.0, false),
        (40.0, false),
    ])
    func systemMoveToNewlyConnectedHeadset(after seconds: Double, reapply: Bool) {
        var policy = SwitchPolicy(settleInterval: 3, arrivalInterval: 15)
        policy.devicesChanged(connected: ["usb-mic", "builtin"], at: start)
        // AirPods connect while the USB microphone ranks higher; macOS hands them the input
        // default once their microphone is ready, well after the device list changed.
        policy.devicesChanged(connected: ["usb-mic", "builtin", "airpods"], at: start + 60)
        #expect(policy.defaultChanged(to: "airpods", at: start + 60 + seconds) == reapply)
        #expect(policy.isOverridden == !reapply)
    }

    @Test func pickOfAnOlderDeviceRightAfterAnArrivalIsKept() {
        var policy = SwitchPolicy()
        policy.devicesChanged(connected: ["usb-mic", "builtin"], at: start)
        policy.devicesChanged(connected: ["usb-mic", "builtin", "airpods"], at: start + 60)
        #expect(policy.defaultChanged(to: "builtin", at: start + 66) == false)
        #expect(policy.isOverridden)
    }

    @Test func devicesPresentAtLaunchAreNotArrivals() {
        var policy = SwitchPolicy()
        policy.devicesChanged(connected: ["usb-mic", "airpods"], at: start)
        #expect(policy.defaultChanged(to: "airpods", at: start + 6) == false)
        #expect(policy.isOverridden)
    }

    @Test func reconnectCountsAsAnArrival() {
        var policy = SwitchPolicy()
        policy.devicesChanged(connected: ["usb-mic", "airpods"], at: start)
        policy.devicesChanged(connected: ["usb-mic"], at: start + 60)
        policy.devicesChanged(connected: ["usb-mic", "airpods"], at: start + 120)
        #expect(policy.defaultChanged(to: "airpods", at: start + 128) == true)
        #expect(!policy.isOverridden)
    }

    @Test func arrivalIsForgottenOnceTheDeviceLeaves() {
        var policy = SwitchPolicy()
        policy.devicesChanged(connected: ["usb-mic"], at: start)
        policy.devicesChanged(connected: ["usb-mic", "airpods"], at: start + 60)
        policy.devicesChanged(connected: ["usb-mic"], at: start + 62)
        // Gone again before macOS moved the default: a later change to it is not that follow-up.
        #expect(policy.defaultChanged(to: "airpods", at: start + 68) == false)
    }

    @Test func failedSwitchDoesNotSwallowTheNextChange() {
        var policy = SwitchPolicy()
        policy.devicesChanged(connected: [], at: start)
        #expect(policy.decide(list: ranking, connected: ["headset"], current: "builtin") == "headset")
        policy.switchFailed()
        // A later change to the same device is a pick by hand, not Automic's echo.
        #expect(policy.defaultChanged(to: "headset", at: start + 60) == false)
        #expect(policy.isOverridden)
    }
}
