import Foundation
import CoreAudio
import CoreGraphics

/// CoreAudio 默认音频输出设备快照
public struct AudioOutputDeviceInfo: Equatable, Sendable {
    public let deviceID: AudioDeviceID
    public let name: String
    public let transportType: UInt32
    public let nativeVolumeSettable: Bool

    /// 是否属于无法由 macOS 原生调音量的外接显示器音频通道（DP / HDMI / DisplayPort）
    public var isExternalDisplayWithoutNativeVolume: Bool {
        guard !nativeVolumeSettable else { return false }
        return transportType == kAudioDeviceTransportTypeDisplayPort
            || transportType == kAudioDeviceTransportTypeHDMI
            || transportType == kAudioDeviceTransportTypeThunderbolt
            || transportType == kAudioDeviceTransportTypeUSB
    }
}

/// 智能音频输出检测器：仅当系统音频输出到外接显示器（且原生无法调音量）时接管键盘音量键，
/// 切回 MacBook 扬声器 / AirPods / 耳机时自动放行给系统原生控制。
public enum AudioOutputDetector {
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

        // 传输协议类型 (dprt / hdmi / bltn / blue ...)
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
            name: name,
            transportType: transport,
            nativeVolumeSettable: nativeSettable
        )
    }

    /// 如果当前音频输出到不可原生调音量的外接显示器，返回匹配到的外接 DisplayID；否则返回 nil（放行给系统原生）
    public static func activeExternalAudioDisplayID(among displays: [DisplayInfo]) -> CGDirectDisplayID? {
        guard let output = currentDefaultOutput(), !output.nativeVolumeSettable else {
            return nil
        }
        let externals = displays.filter { !$0.isBuiltIn }
        guard !externals.isEmpty else { return nil }

        // 排除本机扬声器、蓝牙耳机、AirPlay 等非显示器音频传输通道
        let excludedTransports: Set<UInt32> = [
            kAudioDeviceTransportTypeBuiltIn,
            kAudioDeviceTransportTypeBluetooth,
            kAudioDeviceTransportTypeBluetoothLE,
            kAudioDeviceTransportTypeAirPlay
        ]
        if excludedTransports.contains(output.transportType) {
            return nil
        }

        // 1. 优先精确匹配音频设备名与显示器 EDID 名称（如 "P275MV MAX" / "U27U2D"），兼容拓展坞上报非标准传输类型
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

        // 2. 单外接屏直接命中
        if externals.count == 1 {
            return externals[0].id
        }
        return externals.first?.id
    }

    /// 监听系统默认音频输出设备变更（事件驱动，避免在 CGEventTap 回调内执行同步 CoreAudio IPC）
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
}
