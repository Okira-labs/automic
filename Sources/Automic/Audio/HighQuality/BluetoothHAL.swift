// Adapted from Airband (https://github.com/kaedendev/airband), Copyright (c) 2026 Kaeden Murphy,
// MIT License: see ThirdPartyNotices.md.

import AudioToolbox
import AutomicKit
import CoreAudio
import Foundation

/// Undocumented properties of Apple's Bluetooth audio driver (BTAudioHALPlugin), read and written
/// through the ordinary CoreAudio property calls. Apple can change or remove them in any macOS
/// update; every caller treats a missing property as "not supported".
nonisolated enum BluetoothHAL {
    /// `'shsp'`: the headset supports Stereo HFP (UInt32 0 or 1).
    static let stereoHFPSupported: AudioObjectPropertySelector = 0x7368_7370
    /// `'shal'`: Stereo HFP is allowed now; 0 while a Bluetooth keyboard, mouse or controller is
    /// connected.
    static let stereoHFPAllowed: AudioObjectPropertySelector = 0x7368_616C
    /// `'btfo'`: the requested format, a CFDictionary { formatKey: NSNumber(UInt32) }. 1 asks for
    /// Stereo HFP, 0 returns to A2DP.
    static let format: AudioObjectPropertySelector = 0x6274_666F
    /// `'avcp'`: the current profile as a four-character code.
    static let currentProfile: AudioObjectPropertySelector = 0x6176_6370

    static let formatKey = "kBluetoothAudioDevicePropertyFormat"
    static let formatA2DP: UInt32 = 0
    static let formatStereoHFP: UInt32 = 1

    static let profileA2DP: UInt32 = 0x7461_636C // 'tacl'
    static let profileHandsFree: UInt32 = 0x7473_636F // 'tsco'

    // MARK: Reading

    static func isBluetooth(_ id: AudioObjectID) -> Bool {
        let transport = uint32(id, kAudioDevicePropertyTransportType)
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    static func isAlive(_ id: AudioObjectID) -> Bool {
        id != 0 && uint32(id, kAudioDevicePropertyDeviceIsAlive) == 1
    }

    static func isRunningSomewhere(_ id: AudioObjectID) -> Bool {
        id != 0 && uint32(id, kAudioDevicePropertyDeviceIsRunningSomewhere) == 1
    }

    static func profile(_ id: AudioObjectID) -> UInt32? {
        uint32(id, currentProfile)
    }

    static func isInHandsFree(_ id: AudioObjectID) -> Bool {
        profile(id) == profileHandsFree
    }

    static func isInA2DP(_ id: AudioObjectID) -> Bool {
        profile(id) == profileA2DP
    }

    static func sampleRate(_ id: AudioObjectID) -> Double {
        var address = address(kAudioDevicePropertyNominalSampleRate)
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &rate) == noErr ? rate : 0
    }

    static func isFormatSettable(_ id: AudioObjectID) -> Bool {
        var address = address(format)
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(id, &address, &settable) == noErr && settable.boolValue
    }

    static func uid(_ id: AudioObjectID) -> String? {
        string(id, kAudioDevicePropertyDeviceUID)
    }

    static func name(_ id: AudioObjectID) -> String? {
        string(id, kAudioObjectPropertyName)
    }

    /// The headset's status for `HighQualityMicPolicy`, or nil when `id` is not a Bluetooth device.
    static func status(_ id: AudioObjectID) -> HeadsetStatus? {
        guard id != 0, isBluetooth(id), let uid = uid(id) else { return nil }
        let profile: BluetoothProfile = switch self.profile(id) {
        case profileA2DP: .a2dp
        case profileHandsFree: .handsFree
        default: .other
        }
        return HeadsetStatus(
            uid: uid,
            name: name(id) ?? "Bluetooth headphones",
            supportsStereoHFP: uint32(id, stereoHFPSupported) == 1 && isFormatSettable(id),
            // Older drivers do not publish 'shal'; nothing blocks Stereo HFP there.
            isStereoHFPAllowed: uint32(id, stereoHFPAllowed).map { $0 == 1 } ?? true,
            profile: profile,
            sampleRate: sampleRate(id),
            isOutputRunning: isRunningSomewhere(id)
        )
    }

    /// The headset's microphone device: one CoreAudio reports as related, the `:input` twin of
    /// an `<address>:output` UID (how AirPods appear), or the device itself when it has input
    /// streams. 0 when there is none.
    static func inputDevice(for output: AudioObjectID) -> AudioObjectID {
        let related: [AudioObjectID] = array(output, kAudioDevicePropertyRelatedDevices)
        if let input = related.first(where: { $0 != output && isBluetooth($0) && hasInput($0) }) {
            return input
        }
        if let uid = uid(output), uid.hasSuffix(":output") {
            let inputUID = String(uid.dropLast(":output".count)) + ":input"
            let devices: [AudioObjectID] = array(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
            if let input = devices.first(where: { self.uid($0) == inputUID && hasInput($0) }) {
                return input
            }
        }
        return hasInput(output) ? output : 0
    }

    private static func hasInput(_ id: AudioObjectID) -> Bool {
        var address = address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }

    // MARK: Writing

    /// Sets `'btfo'`. The driver applies it asynchronously; watch `'avcp'` for the result.
    @discardableResult
    static func setFormat(_ id: AudioObjectID, _ value: UInt32) -> OSStatus {
        guard id != 0 else { return kAudioHardwareBadDeviceError }
        var address = address(format)
        let dictionary = [formatKey: NSNumber(value: value)] as NSDictionary as CFDictionary
        var reference = Unmanaged.passUnretained(dictionary)
        let status = withExtendedLifetime(dictionary) {
            AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<Unmanaged<CFDictionary>>.size), &reference)
        }
        if status == noErr {
            Log.audio.notice("Set Bluetooth format \(value) on device \(id)")
        } else {
            Log.audio.error("\(CoreAudioError(operation: "set Bluetooth format \(value) on device \(id)", status: status).localizedDescription, privacy: .public)")
        }
        return status
    }

    // MARK: Volume

    /// Main, left and right output volume elements.
    static let mainElement = kAudioObjectPropertyElementMain
    static let leftElement: AudioObjectPropertyElement = 1
    static let rightElement: AudioObjectPropertyElement = 2

    static func virtualMainVolume(_ id: AudioObjectID) -> Float? {
        var address = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioObjectPropertyScopeOutput)
        guard AudioObjectHasProperty(id, &address) else { return nil }
        var volume: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &volume) == noErr ? volume : nil
    }

    static func setVirtualMainVolume(_ id: AudioObjectID, _ volume: Float) -> OSStatus {
        var address = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioObjectPropertyScopeOutput)
        var value = Float32(min(max(volume, 0), 1))
        return AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
    }

    static func channelVolume(_ id: AudioObjectID, _ element: AudioObjectPropertyElement) -> Float? {
        var address = address(kAudioDevicePropertyVolumeScalar, scope: kAudioObjectPropertyScopeOutput, element: element)
        guard AudioObjectHasProperty(id, &address) else { return nil }
        var volume: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &volume) == noErr ? volume : nil
    }

    static func isChannelVolumeSettable(_ id: AudioObjectID, _ element: AudioObjectPropertyElement) -> Bool {
        var address = address(kAudioDevicePropertyVolumeScalar, scope: kAudioObjectPropertyScopeOutput, element: element)
        guard AudioObjectHasProperty(id, &address) else { return false }
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(id, &address, &settable) == noErr && settable.boolValue
    }

    static func setChannelVolume(_ id: AudioObjectID, _ element: AudioObjectPropertyElement, _ volume: Float) -> OSStatus {
        var address = address(kAudioDevicePropertyVolumeScalar, scope: kAudioObjectPropertyScopeOutput, element: element)
        var value = Float32(min(max(volume, 0), 1))
        return AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
    }

    // MARK: Listening

    /// Calls `handler` on `queue` when the property changes, until the token is invalidated.
    static func listen(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, queue: DispatchQueue, _ handler: @escaping @Sendable () -> Void) -> ListenerToken? {
        var address = address
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        let status = AudioObjectAddPropertyListenerBlock(id, &address, queue, block)
        guard status == noErr else {
            Log.audio.debug("\(CoreAudioError(operation: "listen to property \(address.mSelector) of device \(id)", status: status).localizedDescription, privacy: .public)")
            return nil
        }
        return ListenerToken(object: id, address: address, queue: queue, block: block)
    }

    static func address(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    // MARK: Helpers

    private static func uint32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        guard id != 0 else { return nil }
        var address = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0) }
        guard status == noErr, let string = value?.takeRetainedValue() else { return nil }
        return string as String
    }

    private static func array(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
        var address = address(selector)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        let status = ids.withUnsafeMutableBytes { AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0.baseAddress!) }
        return status == noErr ? Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size)) : []
    }
}

/// A property listener on any queue; removed on `invalidate()` or when released.
nonisolated final class ListenerToken: @unchecked Sendable {
    private let object: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let queue: DispatchQueue
    private let block: AudioObjectPropertyListenerBlock
    private let lock = NSLock()
    private var isInvalidated = false

    init(object: AudioObjectID, address: AudioObjectPropertyAddress, queue: DispatchQueue, block: @escaping AudioObjectPropertyListenerBlock) {
        self.object = object
        self.address = address
        self.queue = queue
        self.block = block
    }

    func invalidate() {
        let wasInvalidated = lock.withLock {
            defer { isInvalidated = true }
            return isInvalidated
        }
        guard !wasInvalidated else { return }
        // A device that is gone dropped its listeners already; failing to remove is expected then.
        _ = AudioObjectRemovePropertyListenerBlock(object, &address, queue, block)
    }

    deinit {
        invalidate()
    }
}
