import CoreAudio
import Foundation

/// Mute of the system's default input device, through CoreAudio.
///
/// The device's own mute switch when it has one; otherwise its input volume
/// goes to 0 and the previous level is kept to come back to. "Muted" reads
/// either: a volume of 0 set elsewhere (System Settings, a script) counts,
/// and unmuting lifts both. Listeners follow the default input as it changes
/// (AirPods in, an external mic plugged) and any change made outside the
/// app, so `onChange` always reports what the device really does.
@MainActor
final class MicrophoneMute {
    static let shared = MicrophoneMute()

    var onChange: (@MainActor (Bool) -> Void)?
    private(set) var isMuted = false

    private var device = AudioObjectID(kAudioObjectUnknown)
    private var deviceListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var systemListener: AudioObjectPropertyListenerBlock?
    private static let restoreVolumeKey = "micMuteRestoreVolume"
    private static let fallbackVolume: Float32 = 0.75

    private init() {}

    func start() {
        guard systemListener == nil else { return }
        var address = Self.address(kAudioHardwarePropertyDefaultInputDevice, scope: kAudioObjectPropertyScopeGlobal)
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            MainActor.assumeIsolated { MicrophoneMute.shared.bindDefaultDevice() }
        }
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block)
        systemListener = block
        bindDefaultDevice()
    }

    func stop() {
        if let block = systemListener {
            var address = Self.address(kAudioHardwarePropertyDefaultInputDevice, scope: kAudioObjectPropertyScopeGlobal)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block)
        }
        systemListener = nil
        unbindDevice()
    }

    func toggle() {
        setMuted(!isMuted)
    }

    func setMuted(_ muted: Bool) {
        guard device != kAudioObjectUnknown else { return }
        let muteAddress = Self.address(kAudioDevicePropertyMute)

        if muted {
            if Self.isSettable(device, muteAddress) {
                Self.setUInt32(device, muteAddress, 1)
            } else if let volume = Self.volume(device) {
                if volume > 0 { UserDefaults.standard.set(volume, forKey: Self.restoreVolumeKey) }
                Self.setVolume(device, 0)
            }
        } else {
            if Self.isSettable(device, muteAddress) {
                Self.setUInt32(device, muteAddress, 0)
            }
            if let volume = Self.volume(device), volume == 0 {
                let saved = UserDefaults.standard.float(forKey: Self.restoreVolumeKey)
                Self.setVolume(device, saved > 0 ? saved : Self.fallbackVolume)
            }
        }
        refresh()
    }

    // MARK: - Device binding

    private func bindDefaultDevice() {
        unbindDevice()
        device = Self.defaultInputDevice()
        guard device != kAudioObjectUnknown else {
            refresh()
            return
        }
        for selector in [kAudioDevicePropertyMute, kAudioDevicePropertyVolumeScalar] {
            for element in Self.volumeElements {
                var address = Self.address(selector, element: element)
                guard AudioObjectHasProperty(device, &address) else { continue }
                let block: AudioObjectPropertyListenerBlock = { _, _ in
                    MainActor.assumeIsolated { MicrophoneMute.shared.refresh() }
                }
                if AudioObjectAddPropertyListenerBlock(device, &address, .main, block) == noErr {
                    deviceListeners.append((address, block))
                }
            }
        }
        refresh()
    }

    private func unbindDevice() {
        for (address, block) in deviceListeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(device, &address, .main, block)
        }
        deviceListeners = []
        device = AudioObjectID(kAudioObjectUnknown)
    }

    private func refresh() {
        let muted: Bool
        if device == kAudioObjectUnknown {
            muted = false
        } else {
            let switchOn = Self.getUInt32(device, Self.address(kAudioDevicePropertyMute)) == 1
            let silent = Self.volume(device) == 0
            muted = switchOn || silent
        }
        isMuted = muted
        onChange?(muted)
    }

    // MARK: - CoreAudio helpers

    /// The main element first, then the first two channels: the built-in
    /// mic exposes its level on the main element, some USB mics only per
    /// channel.
    private static let volumeElements: [AudioObjectPropertyElement] = [kAudioObjectPropertyElementMain, 1, 2]

    private static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeInput,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    private static func defaultInputDevice() -> AudioObjectID {
        var address = address(kAudioHardwarePropertyDefaultInputDevice, scope: kAudioObjectPropertyScopeGlobal)
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        return status == noErr ? id : AudioObjectID(kAudioObjectUnknown)
    }

    private static func isSettable(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var address = address
        guard AudioObjectHasProperty(id, &address) else { return false }
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(id, &address, &settable) == noErr && settable.boolValue
    }

    private static func getUInt32(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) -> UInt32? {
        var address = address
        guard AudioObjectHasProperty(id, &address) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func setUInt32(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, _ value: UInt32) {
        var address = address
        var value = value
        let status = AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
        if status != noErr { NSLog("Vedetta mic: set property failed: %d", status) }
    }

    /// The input level of the first element that has one.
    private static func volume(_ id: AudioObjectID) -> Float32? {
        for element in volumeElements {
            var address = address(kAudioDevicePropertyVolumeScalar, element: element)
            guard AudioObjectHasProperty(id, &address) else { continue }
            var value: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr { return value }
        }
        return nil
    }

    /// Every settable level element, so a stereo mic does not keep one side open.
    private static func setVolume(_ id: AudioObjectID, _ value: Float32) {
        for element in volumeElements {
            let address = address(kAudioDevicePropertyVolumeScalar, element: element)
            guard isSettable(id, address) else { continue }
            var mutableAddress = address
            var value = value
            let status = AudioObjectSetPropertyData(id, &mutableAddress, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
            if status != noErr { NSLog("Vedetta mic: set volume failed: %d", status) }
        }
    }
}
