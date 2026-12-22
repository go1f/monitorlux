import Foundation
import CoreAudio
import CoreGraphics

/// CoreAudio 音频输出设备快照
public struct AudioOutputDeviceInfo: Equatable, Sendable {
    public let deviceID: AudioDeviceID
    public let uid: String
    public let name: String
    public let transportType: UInt32
    public let nativeVolumeSettable: Bool

    /// 是否为 MonitorLux 内置虚拟代理声卡
    public var isMonitorLuxVirtualDevice: Bool {
        uid == AudioProxyBridge.virtualDeviceUID
    }

    /// 是否属于无法由 macOS 原生调音量的外接显示器音频通道（DP / HDMI / Thunderbolt / USB）
    public var isExternalDisplayWithoutNativeVolume: Bool {
        guard !nativeVolumeSettable, !isMonitorLuxVirtualDevice else { return false }
        return transportType == kAudioDeviceTransportTypeDisplayPort
            || transportType == kAudioDeviceTransportTypeHDMI
            || transportType == kAudioDeviceTransportTypeThunderbolt
            || transportType == kAudioDeviceTransportTypeUSB
    }
}

/// 智能音频输出检测与设备路由工具
public enum AudioOutputDetector {
    public static func inspectDevice(_ devID: AudioDeviceID) -> AudioOutputDeviceInfo? {
        guard devID != 0 else { return nil }

        // 设备名称
        var nameRef: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectGetPropertyData(devID, &nameAddr, 0, nil, &nameSize, &nameRef)
        let name = (nameRef?.takeRetainedValue() as String?) ?? ""

        // 设备 UID
        var uidRef: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectGetPropertyData(devID, &uidAddr, 0, nil, &uidSize, &uidRef)
        let uid = (uidRef?.takeRetainedValue() as String?) ?? ""

        // 传输协议类型 (dprt / hdmi / bltn / blue / virt ...)
        var transport: UInt32 = 0
        var tSize = UInt32(MemoryLayout<UInt32>.size)
        var tAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectGetPropertyData(devID, &tAddr, 0, nil, &tSize, &transport)

        // 是否支持系统原生调节音量
        var nativeSettable = false
        for elem: UInt32 in [0, 1, 2] {
            var vAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: elem
            )
            if AudioObjectHasProperty(devID, &vAddr) {
                var settable: DarwinBoolean = false
                if AudioObjectIsPropertySettable(devID, &vAddr, &settable) == noErr && settable.boolValue {
                    nativeSettable = true
                    break
                }
            }
        }

        return AudioOutputDeviceInfo(
            deviceID: devID,
            uid: uid,
            name: name,
            transportType: transport,
            nativeVolumeSettable: nativeSettable
        )
    }

    public static func currentDefaultOutput() -> AudioOutputDeviceInfo? {
        var devID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr, 0, nil, &size, &devID
        ) == noErr, devID != 0 else {
            return nil
        }
        return inspectDevice(devID)
    }

    public static func defaultSystemOutputDeviceID() -> AudioDeviceID? {
        var devID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr, 0, nil, &size, &devID
        ) == noErr, devID != 0 else {
            return nil
        }
        return devID
    }

    public static func allOutputDevices() -> [AudioOutputDeviceInfo] {
        var size: UInt32 = 0
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids.compactMap { id -> AudioOutputDeviceInfo? in
            // 仅保留具备输出流（Output Streams > 0）的设备
            var outSize: UInt32 = 0
            var outAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            guard AudioObjectGetPropertyDataSize(id, &outAddr, 0, nil, &outSize) == noErr, outSize > 0 else {
                return nil
            }
            return inspectDevice(id)
        }
    }

    public static func deviceID(forUID targetUID: String) -> AudioDeviceID? {
        allOutputDevices().first(where: { $0.uid == targetUID })?.deviceID
    }

    public static func builtInSpeakerDeviceID() -> AudioDeviceID? {
        let outputs = allOutputDevices()
        if let exact = outputs.first(where: { $0.uid == "BuiltInSpeakerDevice" }) {
            return exact.deviceID
        }
        return outputs.first(where: { $0.transportType == kAudioDeviceTransportTypeBuiltIn })?.deviceID
    }

    public static func nominalSampleRate(of deviceID: AudioDeviceID) -> Float64? {
        var sr: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &sr) == noErr, sr > 0 else {
            return nil
        }
        return sr
    }

    @discardableResult
    public static func setDefaultOutputDevice(_ deviceID: AudioDeviceID, includeSystemOutput: Bool = false) -> Bool {
        var id = deviceID
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let ok = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &id
        ) == noErr

        if includeSystemOutput {
            var sysAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectSetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &sysAddr, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &id
            )
        }
        return ok
    }

    /// 判断指定音频输出设备是否属于某台不可原生调音量的外接显示器，并返回匹配的 CGDirectDisplayID
    public static func matchExternalDisplayID(
        for output: AudioOutputDeviceInfo,
        among externals: [DisplayInfo]
    ) -> CGDirectDisplayID? {
        guard !externals.isEmpty, !output.nativeVolumeSettable, !output.isMonitorLuxVirtualDevice else {
            return nil
        }

        let excludedTransports: Set<UInt32> = [
            kAudioDeviceTransportTypeBuiltIn,
            kAudioDeviceTransportTypeBluetooth,
            kAudioDeviceTransportTypeBluetoothLE,
            kAudioDeviceTransportTypeAirPlay,
            kAudioDeviceTransportTypeVirtual
        ]
        if excludedTransports.contains(output.transportType) {
            return nil
        }

        if !output.name.isEmpty,
           let exact = externals.first(where: {
               $0.name.localizedCaseInsensitiveContains(output.name)
                   || output.name.localizedCaseInsensitiveContains($0.name)
                   || $0.friendlyName().localizedCaseInsensitiveContains(output.name)
           }) {
            return exact.id
        }

        guard output.isExternalDisplayWithoutNativeVolume else {
            return nil
        }

        return externals.first?.id
    }

    /// 如果当前音频输出到不可原生调音量的物理外接显示器（未走虚拟声卡代理），返回匹配的 DisplayID；否则返回 nil
    public static func activeExternalAudioDisplayID(among displays: [DisplayInfo]) -> CGDirectDisplayID? {
        guard let output = currentDefaultOutput() else { return nil }
        let externals = displays.filter { !$0.isBuiltIn }
        return matchExternalDisplayID(for: output, among: externals)
    }

    /// 监听系统默认音频输出设备变更
    public static func startDefaultOutputObserver(
        queue: DispatchQueue = DispatchQueue.global(qos: .utility),
        onChange: @escaping @Sendable () -> Void
    ) -> AudioObjectPropertyListenerBlock {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            onChange()
        }
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            queue,
            block
        )
        return block
    }

    /// 监听系统音频设备列表增删（显示器热插拔 / 虚拟声卡驱动加载卸载）
    public static func startDevicesObserver(
        queue: DispatchQueue = DispatchQueue.global(qos: .utility),
        onChange: @escaping @Sendable () -> Void
    ) -> AudioObjectPropertyListenerBlock {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            onChange()
        }
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            queue,
            block
        )
        return block
    }
}
