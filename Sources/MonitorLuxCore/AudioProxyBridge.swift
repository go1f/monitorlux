import Foundation
import CoreAudio
import CoreGraphics
import MonitorLuxAudioBridgeC

/// 虚拟声卡的音量控制模式
public enum VirtualAudioVolumeMode: String, CaseIterable, Identifiable, Sendable {
    /// 硬件 DDC 联动（音频流原样零损耗转发，监听系统音量并写回显示器 VCP 0x62/0x8D；无 DDC 时自动降级软件增益）
    case hardwareDDC = "hardware-ddc"
    /// 软件实时增益（零延迟，所有外接屏通吃，不依赖 DDC 音频指令）
    case softwareGain = "software-gain"

    public var id: String { rawValue }

    public func localizedTitle(preferChinese: Bool) -> String {
        switch self {
        case .hardwareDDC:
            return preferChinese ? "硬件 DDC 联动（无损音质）" : "Hardware DDC Sync (Bit-Perfect)"
        case .softwareGain:
            return preferChinese ? "软件实时增益（全屏通用）" : "Software Gain (Universal)"
        }
    }
}

/// 原生模拟音量代理运行快照
public struct VirtualAudioStatus: Equatable, Sendable {
    public let driverInstalled: Bool
    public let driverLoaded: Bool
    public let needsDriverUpdate: Bool
    public let isBridging: Bool
    public let targetDisplayID: CGDirectDisplayID?
    public let targetDeviceName: String?
    public let effectiveMode: VirtualAudioVolumeMode
    public let volumePercent: Int
    public let isMuted: Bool

    public init(
        driverInstalled: Bool,
        driverLoaded: Bool,
        needsDriverUpdate: Bool = false,
        isBridging: Bool,
        targetDisplayID: CGDirectDisplayID?,
        targetDeviceName: String?,
        effectiveMode: VirtualAudioVolumeMode,
        volumePercent: Int,
        isMuted: Bool
    ) {
        self.driverInstalled = driverInstalled
        self.driverLoaded = driverLoaded
        self.needsDriverUpdate = needsDriverUpdate
        self.isBridging = isBridging
        self.targetDisplayID = targetDisplayID
        self.targetDeviceName = targetDeviceName
        self.effectiveMode = effectiveMode
        self.volumePercent = volumePercent
        self.isMuted = isMuted
    }

    public static let inactive = VirtualAudioStatus(
        driverInstalled: false,
        driverLoaded: false,
        needsDriverUpdate: false,
        isBridging: false,
        targetDisplayID: nil,
        targetDeviceName: nil,
        effectiveMode: .hardwareDDC,
        volumePercent: 50,
        isMuted: false
    )
}

/// CoreAudio 虚拟代理声卡桥接器：
/// 让 macOS 原生识别外接显示器为「可调音量设备」，无需「系统与 App 保护覆盖 / 控制整台 Mac」权限即可解锁：
/// - 键盘原生 F10 / F11 / F12
/// - macOS 27 原生顶部音量胶囊档位条
/// - macOS 控制中心与系统设置原生声音滑条
public final class AudioProxyBridge: @unchecked Sendable {
    public static let driverInstallPath = "/Library/Audio/Plug-Ins/HAL/MonitorLuxAudio.driver"
    public static let virtualDeviceUID  = "io.github.go1f.monitorlux.audio.device"
    public static let customNameSelector: AudioObjectPropertySelector = 0x4D4C584E // 'MLXN'
    public static let customPullSelector: AudioObjectPropertySelector = 0x4D4C5850 // 'MLXP'

    public var enabled: Bool = true
    public var preferredMode: VirtualAudioVolumeMode = .hardwareDDC

    /// 每次虚拟声卡状态、音量或静音变化时通知上层 UI / 状态同步
    public var onStatusChange: ((VirtualAudioStatus) -> Void)?
    /// 硬件 DDC 联动模式下，当系统音量或静音变更时回调写出 DDC
    public var onHardwareVolumeSync: ((CGDirectDisplayID, Int, Bool) -> Void)?

    private let lock = NSLock()
    private let workQueue = DispatchQueue(label: "io.github.go1f.monitorlux.audioproxy", qos: .userInitiated)
    private let cBridge: OpaquePointer?

    private var activeProxyID: AudioDeviceID = 0
    private var activePhysicalID: AudioDeviceID = 0
    private var activePhysicalUID: String = ""
    private var activePhysicalName: String = ""
    private var activeDisplayID: CGDirectDisplayID? = nil
    private var effectiveMode: VirtualAudioVolumeMode = .hardwareDDC
    private var currentVolumePercent: Int = 50
    private var currentMuted: Bool = false
    private var switchedSystemOutputToo: Bool = false

    private var volumeListenerBlock: AudioObjectPropertyListenerBlock?
    private var muteListenerBlock: AudioObjectPropertyListenerBlock?
    private var listenedProxyID: AudioDeviceID = 0

    public init() {
        self.cBridge = mlx_audio_bridge_create()
    }

    deinit {
        shutdown()
        mlx_audio_bridge_destroy(cBridge)
    }

    // MARK: - 静态检测与驱动路径

    public static func isDriverInstalled() -> Bool {
        FileManager.default.fileExists(atPath: driverInstallPath)
    }

    public static func proxyDeviceID() -> AudioDeviceID? {
        AudioOutputDetector.deviceID(forUID: virtualDeviceUID)
    }

    public static func isDriverLoaded() -> Bool {
        proxyDeviceID() != nil
    }

    private static func readBundleVersion(at driverURL: URL) -> Int? {
        let plistURL = driverURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return nil
        }
        if let s = plist["CFBundleVersion"] as? String {
            return Int(s.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if let n = plist["CFBundleVersion"] as? NSNumber {
            return n.intValue
        }
        return nil
    }

    public static func installedDriverBundleVersion() -> Int? {
        readBundleVersion(at: URL(fileURLWithPath: driverInstallPath, isDirectory: true))
    }

    public static func bundledDriverBundleVersion() -> Int? {
        guard let url = bundledDriverURL() else { return nil }
        return readBundleVersion(at: url)
    }

    /// 检查当前加载的驱动是否支持免麦克风权限的 'MLXP' 音频拉取协议（v2.1.1+）
    public static func hasDriverProtocolSupport() -> Bool {
        guard let proxyID = proxyDeviceID() else { return false }
        var addr = AudioObjectPropertyAddress(
            mSelector: customPullSelector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        return AudioObjectHasProperty(proxyID, &addr)
    }

    /// 检查驱动是否既支持 'MLXP' 协议，又与随包 CFBundleVersion 一致（未落后于 App 内置版本）
    public static func isDriverUpToDate() -> Bool {
        guard hasDriverProtocolSupport() else { return false }
        if let installed = installedDriverBundleVersion(),
           let bundled = bundledDriverBundleVersion() {
            return installed >= bundled
        }
        return true
    }

    public static func bundledDriverURL() -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent("AudioDriver/MonitorLuxAudio.driver", isDirectory: true))
        }
        candidates.append(URL(fileURLWithPath: "/Applications/MonitorLux.app/Contents/Resources/AudioDriver/MonitorLuxAudio.driver", isDirectory: true))
        let execDir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        candidates.append(execDir.appendingPathComponent("../Resources/AudioDriver/MonitorLuxAudio.driver", isDirectory: true).standardizedFileURL)
        candidates.append(execDir.appendingPathComponent("AudioDriver/MonitorLuxAudio.driver", isDirectory: true).standardizedFileURL)
        return candidates.first { fm.fileExists(atPath: $0.appendingPathComponent("Contents/MacOS/MonitorLuxAudio").path) }
    }

    /// 将软件缩放曲线从 macOS 标量 (0...1) 映射为平滑听感增益 (0...1)
    public static func perceptualGain(forScalar scalar: Float, muted: Bool) -> Float {
        if muted || scalar <= 0.001 { return 0.0 }
        let s = max(0.0, min(1.0, scalar))
        // 与人耳听感匹配的二次平滑增益，低音量段细腻柔和，100% 时严格等于 1.0
        return powf(s, 2.0)
    }

    public func currentStatus() -> VirtualAudioStatus {
        lock.lock()
        defer { lock.unlock() }
        let installed = Self.isDriverInstalled()
        let loaded = Self.hasDriverProtocolSupport()
        let needsUpdate = loaded && !Self.isDriverUpToDate()
        return VirtualAudioStatus(
            driverInstalled: installed,
            driverLoaded: loaded,
            needsDriverUpdate: needsUpdate,
            isBridging: cBridge.map { mlx_audio_bridge_is_running($0) } ?? false,
            targetDisplayID: activeDisplayID,
            targetDeviceName: activePhysicalName.isEmpty ? nil : activePhysicalName,
            effectiveMode: effectiveMode,
            volumePercent: currentVolumePercent,
            isMuted: currentMuted
        )
    }

    // MARK: - 协调与自动接管（零权限）

    public func reconcile(displays: [DisplayInfo], ddcPool: DDCChannelPool) {
        workQueue.async { [weak self] in
            self?.reconcileSync(displays: displays, ddcPool: ddcPool)
        }
    }

    private func reconcileSync(displays: [DisplayInfo], ddcPool: DDCChannelPool) {
        guard let proxyID = Self.proxyDeviceID(), Self.hasDriverProtocolSupport() else {
            // 若旧版驱动残留且系统正指向它，自动还原物理外接屏避免静音
            if let oldProxyID = Self.proxyDeviceID(),
               AudioOutputDetector.currentDefaultOutput()?.deviceID == oldProxyID {
                let externals = displays.filter { !$0.isBuiltIn }
                if let (phys, _) = findPhysicalExternalAudioDevice(among: externals) {
                    AudioOutputDetector.setDefaultOutputDevice(phys.deviceID, includeSystemOutput: true)
                }
            }
            stopBridgingLockedIfNeeded(restoreDefault: false)
            emitStatus()
            return
        }

        guard enabled else {
            stopBridgingLockedIfNeeded(restoreDefault: true)
            emitStatus()
            return
        }

        let defaultOut = AudioOutputDetector.currentDefaultOutput()
        let externals = displays.filter { !$0.isBuiltIn }

        // 情形 A：系统当前默认输出指向一台不支持原生音量的物理外接显示器 -> 启动代理并切默认输出到虚拟设备
        if let out = defaultOut,
           out.deviceID != proxyID,
           let matchedDispID = AudioOutputDetector.matchExternalDisplayID(for: out, among: externals) {
            startOrUpdateBridge(
                proxyID: proxyID,
                physicalDevice: out,
                displayID: matchedDispID,
                ddcPool: ddcPool,
                switchSystemDefault: true
            )
            emitStatus()
            return
        }

        // 情形 B：系统默认输出已经是 MonitorLux 虚拟设备 -> 确保桥接到对应外接显示器（若显示器已拔出则自动归还内置扬声器）
        if let out = defaultOut, out.deviceID == proxyID {
            let physicalCandidate = findPhysicalExternalAudioDevice(among: externals)
            if let (phys, dispID) = physicalCandidate {
                startOrUpdateBridge(
                    proxyID: proxyID,
                    physicalDevice: phys,
                    displayID: dispID,
                    ddcPool: ddcPool,
                    switchSystemDefault: false
                )
            } else {
                // 外接显示器已断开：停止桥接并将默认输出切回内置扬声器，绝不静音卡死
                stopBridgingLockedIfNeeded(restoreDefault: false)
                if let builtInID = AudioOutputDetector.builtInSpeakerDeviceID() {
                    AudioOutputDetector.setDefaultOutputDevice(builtInID, includeSystemOutput: true)
                }
            }
            emitStatus()
            return
        }

        // 情形 C：用户已主动切换到 AirPods / 耳机 / MacBook 内置扬声器 -> 立刻停桥，0% CPU 零打扰
        stopBridgingLockedIfNeeded(restoreDefault: false)
        emitStatus()
    }

    private func findPhysicalExternalAudioDevice(among externals: [DisplayInfo]) -> (AudioOutputDeviceInfo, CGDirectDisplayID)? {
        let allOut = AudioOutputDetector.allOutputDevices().filter { $0.uid != Self.virtualDeviceUID }

        // 优先匹配上次记住的物理外接显示器音频设备
        lock.lock()
        let rememberedUID = activePhysicalUID
        lock.unlock()
        if !rememberedUID.isEmpty,
           let remembered = allOut.first(where: { $0.uid == rememberedUID }),
           let dispID = AudioOutputDetector.matchExternalDisplayID(for: remembered, among: externals) {
            return (remembered, dispID)
        }

        // 否则查找当前任一匹配已连接外接显示器的 DP/HDMI/USB 音频设备
        for dev in allOut {
            if let dispID = AudioOutputDetector.matchExternalDisplayID(for: dev, among: externals) {
                return (dev, dispID)
            }
        }
        return nil
    }

    private func startOrUpdateBridge(
        proxyID: AudioDeviceID,
        physicalDevice: AudioOutputDeviceInfo,
        displayID: CGDirectDisplayID,
        ddcPool: DDCChannelPool,
        switchSystemDefault: Bool
    ) {
        // 决定采用硬件 DDC 联动还是软件实时增益
        let ch = ddcPool.channel(for: displayID)
        let ddcReady = (ch?.isAvailableFast == true)
        let targetMode: VirtualAudioVolumeMode = (preferredMode == .hardwareDDC && ddcReady) ? .hardwareDDC : .softwareGain

        lock.lock()
        let alreadyRunningSame = (cBridge.map { mlx_audio_bridge_is_running($0) } ?? false)
            && activeProxyID == proxyID
            && activePhysicalID == physicalDevice.deviceID
            && activeDisplayID == displayID
        let prevMode = effectiveMode
        effectiveMode = targetMode
        lock.unlock()

        if alreadyRunningSame {
            if prevMode != targetMode {
                applyCurrentBridgeGain()
            }
            if switchSystemDefault {
                switchDefaultToProxy(proxyID: proxyID, physicalID: physicalDevice.deviceID)
            }
            return
        }

        // 1. 动态将虚拟声卡名称设为显示器名字（在系统控制中心和声音设置里直观显示）
        let prettyName = "\(physicalDevice.name) (MonitorLux)"
        setCustomDeviceName(prettyName, on: proxyID)

        // 2. 对齐采样率（如 48000 Hz），最大程度降低重采样与延迟
        let physSR = AudioOutputDetector.nominalSampleRate(of: physicalDevice.deviceID) ?? 48000.0
        let supportedSR: Float64 = [44100.0, 48000.0, 96000.0].contains(physSR) ? physSR : 48000.0
        setNominalSampleRate(supportedSR, on: proxyID)

        // 3. 在切换默认输出之前，先同步初始音量/静音（DDC 模式读取硬件当前音量，避免突跳或爆音）
        var initialVol = readVirtualVolumePercent(on: proxyID) ?? 50
        var initialMute = readVirtualMuted(on: proxyID) ?? false
        if targetMode == .hardwareDDC, let ch {
            if let r = try? ch.readSync(code: MonitorVCP.volumePlain, via99: false, retries: 2) {
                initialVol = max(0, min(100, Int(r.current)))
            }
            if let m = try? ch.readSync(code: MonitorVCP.audioMutePlain, via99: false, retries: 2) {
                initialMute = (m.current == ch.profile.ddc.muteValue)
            }
            writeVirtualVolumeScalar(Float(initialVol) / 100.0, on: proxyID)
            writeVirtualMuted(initialMute, on: proxyID)
        }

        // 4. 启动零锁实时 AUHAL 桥接引擎
        guard let cBridge else { return }
        let startErr = mlx_audio_bridge_start(cBridge, proxyID, physicalDevice.deviceID, supportedSR)
        guard startErr == noErr else {
            return
        }

        lock.lock()
        activeProxyID = proxyID
        activePhysicalID = physicalDevice.deviceID
        activePhysicalUID = physicalDevice.uid
        activePhysicalName = physicalDevice.name
        activeDisplayID = displayID
        effectiveMode = targetMode
        currentVolumePercent = initialVol
        currentMuted = initialMute
        lock.unlock()

        applyCurrentBridgeGain()
        installVolumeListeners(on: proxyID)

        if switchSystemDefault {
            switchDefaultToProxy(proxyID: proxyID, physicalID: physicalDevice.deviceID)
        }
    }

    private func switchDefaultToProxy(proxyID: AudioDeviceID, physicalID: AudioDeviceID) {
        let sysOut = AudioOutputDetector.defaultSystemOutputDeviceID()
        let shouldSwitchSys = (sysOut == physicalID)
        lock.lock()
        switchedSystemOutputToo = shouldSwitchSys
        lock.unlock()
        AudioOutputDetector.setDefaultOutputDevice(proxyID, includeSystemOutput: shouldSwitchSys)
    }

    private func stopBridgingLockedIfNeeded(restoreDefault: Bool) {
        if let cBridge, mlx_audio_bridge_is_running(cBridge) {
            mlx_audio_bridge_stop(cBridge)
        }
        removeVolumeListeners()

        lock.lock()
        let proxyID = activeProxyID
        let physID = activePhysicalID
        let restoreSys = switchedSystemOutputToo
        activeDisplayID = nil
        activePhysicalID = 0
        activePhysicalName = ""
        switchedSystemOutputToo = false
        lock.unlock()

        if restoreDefault, proxyID != 0,
           AudioOutputDetector.currentDefaultOutput()?.deviceID == proxyID {
            if physID != 0 && AudioOutputDetector.allOutputDevices().contains(where: { $0.deviceID == physID }) {
                AudioOutputDetector.setDefaultOutputDevice(physID, includeSystemOutput: restoreSys)
            } else if let builtInID = AudioOutputDetector.builtInSpeakerDeviceID() {
                AudioOutputDetector.setDefaultOutputDevice(builtInID, includeSystemOutput: true)
            }
        }
    }

    /// 应用退出前调用：停止桥接并将默认音频平滑归还给真实外接显示器，绝不造成退出后静音
    public func shutdown() {
        workQueue.sync {
            stopBridgingLockedIfNeeded(restoreDefault: true)
        }
    }

    // MARK: - 双向音量同步（MonitorLux 界面 / macOS 控制中心 / 键盘 F10-F12 实时一致）

    public func setVirtualVolume(percent: Int) {
        let clamped = max(0, min(100, percent))
        guard let proxyID = Self.proxyDeviceID() else { return }
        if clamped > 0 {
            writeVirtualMuted(false, on: proxyID)
        }
        writeVirtualVolumeScalar(Float(clamped) / 100.0, on: proxyID)
    }

    public func setVirtualMuted(_ muted: Bool) {
        guard let proxyID = Self.proxyDeviceID() else { return }
        writeVirtualMuted(muted, on: proxyID)
    }

    public func toggleVirtualMute() {
        guard let proxyID = Self.proxyDeviceID() else { return }
        let cur = readVirtualMuted(on: proxyID) ?? false
        writeVirtualMuted(!cur, on: proxyID)
    }

    private func handleVirtualVolumeChanged(proxyID: AudioDeviceID) {
        let scalar = readVirtualVolumeScalar(on: proxyID) ?? 0.5
        let muted = readVirtualMuted(on: proxyID) ?? false
        let pct = max(0, min(100, Int((scalar * 100.0).rounded())))

        lock.lock()
        let mode = effectiveMode
        let dispID = activeDisplayID
        currentVolumePercent = pct
        currentMuted = muted
        lock.unlock()

        applyCurrentBridgeGain()

        if mode == .hardwareDDC, let dispID {
            onHardwareVolumeSync?(dispID, pct, muted)
        }
        emitStatus()
    }

    private func applyCurrentBridgeGain() {
        guard let cBridge else { return }
        lock.lock()
        let mode = effectiveMode
        let vol = currentVolumePercent
        let muted = currentMuted
        lock.unlock()

        if muted || vol <= 0 {
            // 无论硬件 DDC 还是软件模式，静音时立刻在实时流里 0ms 平滑归零
            mlx_audio_bridge_set_gain(cBridge, 0.0)
        } else if mode == .softwareGain {
            let gain = Self.perceptualGain(forScalar: Float(vol) / 100.0, muted: false)
            mlx_audio_bridge_set_gain(cBridge, gain)
        } else {
            // 硬件 DDC 联动模式：音频流严格 1.0 原样无损转发
            mlx_audio_bridge_set_gain(cBridge, 1.0)
        }
    }

    private func emitStatus() {
        let snap = currentStatus()
        onStatusChange?(snap)
    }

    // MARK: - CoreAudio 属性读写与监听

    private func installVolumeListeners(on proxyID: AudioDeviceID) {
        if listenedProxyID == proxyID && volumeListenerBlock != nil { return }
        removeVolumeListeners()

        var volAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )

        let vBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleVirtualVolumeChanged(proxyID: proxyID)
        }
        let mBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleVirtualVolumeChanged(proxyID: proxyID)
        }

        AudioObjectAddPropertyListenerBlock(proxyID, &volAddr, workQueue, vBlock)
        AudioObjectAddPropertyListenerBlock(proxyID, &muteAddr, workQueue, mBlock)
        volumeListenerBlock = vBlock
        muteListenerBlock = mBlock
        listenedProxyID = proxyID
    }

    private func removeVolumeListeners() {
        guard listenedProxyID != 0 else { return }
        if let vBlock = volumeListenerBlock {
            var volAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(listenedProxyID, &volAddr, workQueue, vBlock)
        }
        if let mBlock = muteListenerBlock {
            var muteAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(listenedProxyID, &muteAddr, workQueue, mBlock)
        }
        volumeListenerBlock = nil
        muteListenerBlock = nil
        listenedProxyID = 0
    }

    private func readVirtualVolumeScalar(on deviceID: AudioDeviceID) -> Float? {
        var scalar: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &scalar) == noErr else { return nil }
        return max(0, min(1, scalar))
    }

    private func readVirtualVolumePercent(on deviceID: AudioDeviceID) -> Int? {
        readVirtualVolumeScalar(on: deviceID).map { Int(($0 * 100.0).rounded()) }
    }

    private func writeVirtualVolumeScalar(_ scalar: Float, on deviceID: AudioDeviceID) {
        var val: Float32 = max(0, min(1, scalar))
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &val)
    }

    private func readVirtualMuted(on deviceID: AudioDeviceID) -> Bool? {
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &val) == noErr else { return nil }
        return val != 0
    }

    private func writeVirtualMuted(_ muted: Bool, on deviceID: AudioDeviceID) {
        var val: UInt32 = muted ? 1 : 0
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &val)
    }

    private func setNominalSampleRate(_ rate: Float64, on deviceID: AudioDeviceID) {
        var r = rate
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<Float64>.size), &r)
    }

    private func setCustomDeviceName(_ name: String, on deviceID: AudioDeviceID) {
        var unmanaged = Unmanaged.passUnretained(name as CFString)
        var addr = AudioObjectPropertyAddress(
            mSelector: Self.customNameSelector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = withUnsafePointer(to: &unmanaged) { ptr in
            AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<Unmanaged<CFString>>.size), ptr)
        }
    }
}
