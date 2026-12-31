import Foundation
import AppKit
import Combine
import CoreGraphics
import MonitorLuxCore

/// 每台外接显示器的 UI 实时状态
public struct ExternalDisplayState: Identifiable, Equatable {
    public let info: DisplayInfo
    public var id: CGDirectDisplayID { info.id }
    public var sliderBrightness: Double
    public var pipelineMode: BrightnessPipelineMode
    public var nits: Double?
    public var activePresetID: String
    public var volume: Double
    public var muted: Bool
    public var isSwitchingMode: Bool = false

    // 高级设置按需参数
    public var hardwareContrast: Int = 50
    public var mstarGamma: MstarGamma = .g22
    public var mstarHDRMode: MstarHDRMode = .auto
    public var inputSource: MonitorInputSource = .auto
    public var firmwareVersion: String = ""
}

@MainActor
public final class MonitorLuxState: ObservableObject {
    public let engine = MonitorLuxEngine()
    public let audioProxy = AudioProxyBridge()
    public let hud = LuxHUDController()
    public let hotkeys = HotkeyManager()

    @Published public var externalDisplays: [ExternalDisplayState] = []
    @Published public var builtInDisplay: DisplayInfo? = nil
    @Published public var builtInSlider: Double = 0.50

    @Published public var launchAtLogin: Bool = true
    @Published public var enableVirtualAudioProxy: Bool = true {
        didSet {
            audioProxy.enabled = enableVirtualAudioProxy
            UserDefaults.standard.set(enableVirtualAudioProxy, forKey: "enableVirtualAudioProxy")
            reconcileVirtualAudio()
        }
    }
    @Published public var virtualAudioMode: VirtualAudioVolumeMode = .hardwareDDC {
        didSet {
            audioProxy.preferredMode = virtualAudioMode
            UserDefaults.standard.set(virtualAudioMode.rawValue, forKey: "virtualAudioVolumeMode")
            reconcileVirtualAudio()
        }
    }
    @Published public var virtualAudioStatus: VirtualAudioStatus = .inactive
    @Published public var isInstallingAudioDriver: Bool = false
    @Published public var audioDriverFeedback: String? = nil
    @Published public var syncDisplays: Bool = true {
        didSet {
            UserDefaults.standard.set(syncDisplays, forKey: "syncDisplays")
            updateBuiltInBrightnessFollower()
        }
    }
    @Published public var preventBuiltInBlackout: Bool = true {
        didSet {
            engine.preventBuiltInBlackout = preventBuiltInBlackout
            UserDefaults.standard.set(preventBuiltInBlackout, forKey: "preventBuiltInBlackout")
        }
    }
    @Published public var usePerceptualSDRCurve: Bool = true {
        didSet {
            engine.usePerceptualSDRCurve = usePerceptualSDRCurve
            UserDefaults.standard.set(usePerceptualSDRCurve, forKey: "usePerceptualSDRCurve")
        }
    }
    @Published public var interceptBrightnessKeys: Bool = true {
        didSet {
            hotkeys.interceptBrightnessKeys = interceptBrightnessKeys
            UserDefaults.standard.set(interceptBrightnessKeys, forKey: "interceptBrightnessKeys")
        }
    }
    @Published public var interceptVolumeKeys: Bool = true {
        didSet {
            hotkeys.interceptVolumeKeys = interceptVolumeKeys
            UserDefaults.standard.set(interceptVolumeKeys, forKey: "interceptExternalVolumeKeysV2")
        }
    }

    @Published public var hasConflictingController: Bool = false
    @Published public var hasResidualGamma: Bool = false
    @Published public var accessibilityGranted: Bool = false
    @Published public var activeExternalAudioDisplayID: CGDirectDisplayID? = nil
    @Published public var activeExternalAudioName: String? = nil
    @Published public var selectedSettingsTab: Int = 0
    @Published public var selectedAdvancedDisplayID: CGDirectDisplayID = 0

    private let bgQueue = DispatchQueue(label: "io.github.go1f.monitorlux.state.bg", qos: .userInitiated)
    private var nitsRefreshWork: DispatchWorkItem?
    private var builtInFollowerTimer: Timer?
    private var permissionWatchTimer: Timer?
    private var audioOutputListener: Any?
    private var audioDevicesListener: Any?
    private var lastObservedBuiltInRaw: Float = -1
    private var suppressFollowerUntil: Date = .distantPast
    private var lastDDCSyncDate: Date = .distantPast
    private var lastLocalVolumeWriteDate: Date = .distantPast
    private var isSyncingDDC = false

    private final class AudioRoutingCache: @unchecked Sendable {
        private let lock = NSLock()
        private var displays: [DisplayInfo] = []
        private var externalAudioDisplayID: CGDirectDisplayID? = nil

        func updateDisplays(_ newDisplays: [DisplayInfo]) {
            lock.lock()
            displays = newDisplays
            lock.unlock()
        }

        func currentDisplays() -> [DisplayInfo] {
            lock.lock()
            defer { lock.unlock() }
            return displays
        }

        func setExternalAudioDisplayID(_ id: CGDirectDisplayID?) {
            lock.lock()
            externalAudioDisplayID = id
            lock.unlock()
        }

        func currentExternalAudioDisplayID() -> CGDirectDisplayID? {
            lock.lock()
            defer { lock.unlock() }
            return externalAudioDisplayID
        }

        func hasExternalAudio() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return externalAudioDisplayID != nil
        }
    }

    private let audioCache = AudioRoutingCache()

    public init(forPreview: Bool = false) {
        if forPreview { return }
        let ud = UserDefaults.standard
        if ud.object(forKey: "syncDisplays") != nil { syncDisplays = ud.bool(forKey: "syncDisplays") }
        if ud.object(forKey: "preventBuiltInBlackout") != nil { preventBuiltInBlackout = ud.bool(forKey: "preventBuiltInBlackout") }
        if ud.object(forKey: "usePerceptualSDRCurve") != nil { usePerceptualSDRCurve = ud.bool(forKey: "usePerceptualSDRCurve") }
        if ud.object(forKey: "interceptBrightnessKeys") != nil { interceptBrightnessKeys = ud.bool(forKey: "interceptBrightnessKeys") }
        if ud.object(forKey: "interceptExternalVolumeKeysV2") != nil { interceptVolumeKeys = ud.bool(forKey: "interceptExternalVolumeKeysV2") }
        if ud.object(forKey: "enableVirtualAudioProxy") != nil { enableVirtualAudioProxy = ud.bool(forKey: "enableVirtualAudioProxy") }
        if let rawMode = ud.string(forKey: "virtualAudioVolumeMode"),
           let parsedMode = VirtualAudioVolumeMode(rawValue: rawMode) {
            virtualAudioMode = parsedMode
        }

        engine.preventBuiltInBlackout = preventBuiltInBlackout
        engine.usePerceptualSDRCurve = usePerceptualSDRCurve
        audioProxy.enabled = enableVirtualAudioProxy
        audioProxy.preferredMode = virtualAudioMode
        hotkeys.interceptBrightnessKeys = interceptBrightnessKeys
        hotkeys.interceptVolumeKeys = interceptVolumeKeys

        audioProxy.onStatusChange = { [weak self] status in
            DispatchQueue.main.async {
                self?.applyVirtualAudioStatus(status)
            }
        }
        audioProxy.onHardwareVolumeSync = { [weak self] displayID, percent, muted in
            guard let self else { return }
            self.engine.setVolume(for: displayID, percent: percent)
            if let ch = self.engine.ddcPool.channel(for: displayID) {
                let muteVal = muted ? ch.profile.ddc.muteValue : ch.profile.ddc.unmuteValue
                ch.writeAsync(code: MonitorVCP.audioMutePlain, value: muteVal, via99: false, verify: false)
            }
            DispatchQueue.main.async {
                self.lastLocalVolumeWriteDate = Date()
                if let idx = self.externalDisplays.firstIndex(where: { $0.id == displayID }) {
                    self.externalDisplays[idx].volume = Double(percent)
                    self.externalDisplays[idx].muted = muted
                }
            }
        }

        // 零 IPC 极速判断：仅在未启用虚拟声卡代理且物理外接屏为默认输出时，才由按键接管兜底
        let cache = audioCache
        hotkeys.shouldInterceptVolume = {
            cache.hasExternalAudio()
        }

        hotkeys.onAction = { [weak self] action in
            self?.handleMediaKey(action)
        }
        accessibilityGranted = hotkeys.start(promptPermission: false)
        launchAtLogin = LaunchAtLoginManager.ensureDefaultEnabledIfFirstLaunch()
        virtualAudioStatus = audioProxy.currentStatus()
        audioOutputListener = AudioOutputDetector.startDefaultOutputObserver { [weak self] in
            self?.handleAudioEnvironmentChanged()
        }
        audioDevicesListener = AudioOutputDetector.startDevicesObserver { [weak self] in
            self?.handleAudioEnvironmentChanged()
        }
        updateBuiltInBrightnessFollower()
        startPermissionWatcherIfNeeded()
    }

    /// 监听辅助功能授权变化：用户在系统设置勾选后自动热启动 CGEventTap，无需重启或重开菜单
    private func startPermissionWatcherIfNeeded() {
        permissionWatchTimer?.invalidate()
        permissionWatchTimer = nil
        guard !hotkeys.isListening, (interceptBrightnessKeys || interceptVolumeKeys) else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 6.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.hotkeys.isListening {
                    self.accessibilityGranted = true
                    self.permissionWatchTimer?.invalidate()
                    self.permissionWatchTimer = nil
                    self.updateBuiltInBrightnessFollower()
                    return
                }
                if HotkeyManager.isAccessibilityTrusted(prompt: false) {
                    let started = self.hotkeys.start(promptPermission: false)
                    self.accessibilityGranted = started
                    if started {
                        self.permissionWatchTimer?.invalidate()
                        self.permissionWatchTimer = nil
                        self.updateBuiltInBrightnessFollower()
                    }
                }
            }
        }
        timer.tolerance = 2.0
        permissionWatchTimer = timer
    }

    nonisolated private func handleAudioEnvironmentChanged() {
        let displays = audioCache.currentDisplays()
        audioProxy.reconcile(displays: displays, ddcPool: engine.ddcPool)
        refreshAudioRoutingCache()
    }

    private func reconcileVirtualAudio() {
        let displays = audioCache.currentDisplays()
        audioProxy.reconcile(displays: displays, ddcPool: engine.ddcPool)
    }

    private func applyVirtualAudioStatus(_ status: VirtualAudioStatus) {
        virtualAudioStatus = status
        if status.isBridging, let dispID = status.targetDisplayID {
            // 虚拟声卡桥接激活时，直接把 UI 声音卡片绑定到目标显示器，同时停止拦截系统音量键（让原生 HUD 亮起来）
            audioCache.setExternalAudioDisplayID(nil)
            activeExternalAudioDisplayID = dispID
            activeExternalAudioName = status.targetDeviceName
            if let idx = externalDisplays.firstIndex(where: { $0.id == dispID }) {
                externalDisplays[idx].volume = Double(status.volumePercent)
                externalDisplays[idx].muted = status.isMuted
            }
        } else {
            bgQueue.async { [weak self] in
                self?.refreshAudioRoutingCache()
            }
        }
    }

    nonisolated private func refreshAudioRoutingCache() {
        let displays = audioCache.currentDisplays()
        let proxySnap = audioProxy.currentStatus()
        if proxySnap.isBridging, let dispID = proxySnap.targetDisplayID {
            // 虚拟声卡正在桥接 -> 键盘 F10/F11/F12 交给 macOS 原生处理（零权限 + 原生顶部音量胶囊）
            audioCache.setExternalAudioDisplayID(nil)
            DispatchQueue.main.async { [weak self] in
                self?.virtualAudioStatus = proxySnap
                self?.activeExternalAudioDisplayID = dispID
                self?.activeExternalAudioName = proxySnap.targetDeviceName
            }
            return
        }

        let extAudioID = AudioOutputDetector.activeExternalAudioDisplayID(among: displays)
        let audioName: String?
        if extAudioID != nil, let audioOut = AudioOutputDetector.currentDefaultOutput() {
            audioName = audioOut.name
        } else {
            audioName = nil
        }

        audioCache.setExternalAudioDisplayID(extAudioID)
        DispatchQueue.main.async { [weak self] in
            self?.virtualAudioStatus = proxySnap
            self?.activeExternalAudioDisplayID = extAudioID
            self?.activeExternalAudioName = audioName
        }
    }

    /// 是否应提示一键安装或更新轻量原生音频驱动（已安装旧版支持 'MLXP' 时温和提示更新，不中断当前音频）
    public var shouldSuggestAudioDriverInstall: Bool {
        if virtualAudioStatus.needsDriverUpdate { return true }
        return !virtualAudioStatus.driverLoaded && activeAudioExternalDisplay != nil
    }

    public func installAudioDriver() {
        guard !isInstallingAudioDriver else { return }
        isInstallingAudioDriver = true
        audioDriverFeedback = nil
        bgQueue.async { [weak self] in
            guard let self else { return }
            do {
                try AudioDriverInstaller.installWithAdminPrompt()
                // 等待 coreaudiod 重启并加载 HAL 插件
                Thread.sleep(forTimeInterval: 1.8)
                DispatchQueue.main.async {
                    self.isInstallingAudioDriver = false
                    self.audioDriverFeedback = L10n.t(
                        "Native audio driver installed. macOS volume HUD & keys are now unlocked!",
                        "原生音频驱动已就绪，系统顶部音量胶囊与 F10–F12 已解锁！"
                    )
                    self.refreshDisplays(syncDDCIfStale: true)
                }
            } catch AudioDriverInstallError.userCancelled {
                DispatchQueue.main.async {
                    self.isInstallingAudioDriver = false
                }
            } catch {
                DispatchQueue.main.async {
                    self.isInstallingAudioDriver = false
                    self.audioDriverFeedback = error.localizedDescription
                }
            }
        }
    }

    public func uninstallAudioDriver() {
        guard !isInstallingAudioDriver else { return }
        isInstallingAudioDriver = true
        audioDriverFeedback = nil
        bgQueue.async { [weak self] in
            guard let self else { return }
            self.audioProxy.shutdown()
            do {
                try AudioDriverInstaller.uninstallWithAdminPrompt()
                Thread.sleep(forTimeInterval: 1.6)
                DispatchQueue.main.async {
                    self.isInstallingAudioDriver = false
                    self.audioDriverFeedback = L10n.t(
                        "Native audio driver uninstalled.",
                        "原生音频驱动已卸载。"
                    )
                    self.refreshDisplays(syncDDCIfStale: false)
                }
            } catch AudioDriverInstallError.userCancelled {
                DispatchQueue.main.async {
                    self.isInstallingAudioDriver = false
                    self.reconcileVirtualAudio()
                }
            } catch {
                DispatchQueue.main.async {
                    self.isInstallingAudioDriver = false
                    self.audioDriverFeedback = error.localizedDescription
                }
            }
        }
    }

    /// 当前正作为系统音频输出的外接显示器（macOS 原生控制中心在此状态下无可用音量滑块）
    public var activeAudioExternalDisplay: ExternalDisplayState? {
        guard let targetID = activeExternalAudioDisplayID else { return nil }
        return externalDisplays.first(where: { $0.id == targetID })
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        _ = LaunchAtLoginManager.setEnabled(enabled)
        launchAtLogin = LaunchAtLoginManager.isEnabled
    }

    // MARK: - 静默刷新状态

    public func refreshDisplays(syncDDCIfStale: Bool = true) {
        MonitorProfileRegistry.shared.reload()
        hasConflictingController = DisplayBridge.runningConflictingDisplayController() != nil
        let trusted = HotkeyManager.isAccessibilityTrusted(prompt: false)
        if trusted && !hotkeys.isListening {
            _ = hotkeys.start(promptPermission: false)
        } else if !trusted && hotkeys.isListening {
            hotkeys.stop()
        }
        accessibilityGranted = trusted && hotkeys.isListening
        if !accessibilityGranted {
            startPermissionWatcherIfNeeded()
        }

        let all = engine.bridge.listDisplays(includeNits: false)
        audioCache.updateDisplays(all)

        engine.ddcPool.refreshChannels(for: all)
        audioProxy.reconcile(displays: all, ddcPool: engine.ddcPool)
        bgQueue.async { [weak self] in
            self?.refreshAudioRoutingCache()
        }

        let builtIn = all.first(where: { $0.isBuiltIn })
        builtInDisplay = builtIn
        if let raw = builtIn?.currentNativeBrightness {
            lastObservedBuiltInRaw = raw
            builtInSlider = BrightnessCurve.builtInToSlider(raw, preventBlackout: preventBuiltInBlackout)
        }

        let oldByID = Dictionary(uniqueKeysWithValues: externalDisplays.map { ($0.id, $0) })
        let externals = all.filter { !$0.isBuiltIn }
        externalDisplays = externals.map { info in
            let old = oldByID[info.id]
            let pipe = engine.activePipeline(for: info)
            let slider: Double
            if pipe == .nativeHDRReference, let ds = info.currentNativeBrightness {
                slider = BrightnessCurve.nativeHDRToSlider(ds)
            } else {
                slider = old?.sliderBrightness ?? 0.55
            }
            return ExternalDisplayState(
                info: info,
                sliderBrightness: slider,
                pipelineMode: pipe,
                nits: old?.nits ?? info.currentNits,
                activePresetID: ColorModePreset.matchActivePresetID(for: info),
                volume: old?.volume ?? 50,
                muted: old?.muted ?? false,
                isSwitchingMode: old?.isSwitchingMode ?? false,
                hardwareContrast: old?.hardwareContrast ?? 50,
                mstarGamma: old?.mstarGamma ?? .g22,
                mstarHDRMode: old?.mstarHDRMode ?? .auto,
                inputSource: old?.inputSource ?? .auto,
                firmwareVersion: old?.firmwareVersion ?? ""
            )
        }
        // 仅当 HDR 屏出现 Gamma 压暗，或 SDR 屏在非暗室延伸区 (>= 35%) 出现压暗时，才判定为外部软件残留
        hasResidualGamma = externalDisplays.contains { disp in
            guard disp.info.hasResidualGammaDimming else { return false }
            if disp.info.isHDREnabled { return true }
            return disp.sliderBrightness >= BrightnessCurve.sdrHardwareSplit
        }
        if selectedAdvancedDisplayID == 0 || !externals.contains(where: { $0.id == selectedAdvancedDisplayID }) {
            selectedAdvancedDisplayID = externals.first?.id ?? 0
        }

        scheduleAsyncNitsUpdate()

        if syncDDCIfStale && !isSyncingDDC && Date().timeIntervalSince(lastDDCSyncDate) > 25 {
            silentSyncDDCInBackground(for: externals)
        }
    }

    private func silentSyncDDCInBackground(for externals: [DisplayInfo]) {
        guard !externals.isEmpty else { return }
        isSyncingDDC = true
        bgQueue.async { [weak self] in
            guard let self else { return }
            var results: [(CGDirectDisplayID, Int?, Int?, Bool?, Int?, MstarGamma?, MstarHDRMode?, String?)] = []
            for disp in externals {
                guard let ch = self.engine.ddcPool.channel(for: disp.id), ch.isAvailableFast else { continue }
                _ = ch.settleSync()
                let hwBri = (try? ch.readSync(code: MonitorVCP.brightness, via99: false, retries: 2)).map { Int($0.current) }
                let vol = (try? ch.readSync(code: MonitorVCP.volumePlain, via99: false, retries: 3)).map { Int($0.current) }
                let muteRaw = (try? ch.readSync(code: MonitorVCP.audioMutePlain, via99: false, retries: 3))?.current
                let isMuted: Bool? = muteRaw.map { $0 == ch.profile.ddc.muteValue }
                let contrast = (try? ch.readSync(code: MonitorVCP.contrast, via99: false, retries: 2)).map { Int($0.current) }

                var gamma: MstarGamma?
                var hdrMode: MstarHDRMode?
                var fw: String?
                if ch.profile.usesMstar99Protocol {
                    if let r = try? ch.readSync(code: MonitorVCP.mstarGamma, via99: true, retries: 2) { gamma = MstarGamma(rawValue: r.current) }
                    if let r = try? ch.readSync(code: MonitorVCP.mstarHDRMode, via99: true, retries: 2) { hdrMode = MstarHDRMode(rawValue: r.current) }
                    if let r = try? ch.readSync(code: MonitorVCP.mstarFirmware, via99: false, retries: 2) {
                        fw = "\((r.current >> 12) & 0xF).\((r.current >> 8) & 0xF).\(r.current & 0xFF)"
                    }
                }
                results.append((disp.id, hwBri, vol, isMuted, contrast, gamma, hdrMode, fw))
            }

            DispatchQueue.main.async {
                self.isSyncingDDC = false
                self.lastDDCSyncDate = Date()
                for item in results {
                    guard let idx = self.externalDisplays.firstIndex(where: { $0.id == item.0 }) else { continue }
                    if self.externalDisplays[idx].pipelineMode == .hardwareDDC, let hw = item.1 {
                        let lutScale = self.engine.bridge.readGammaMax(displayID: item.0)
                        self.externalDisplays[idx].sliderBrightness = BrightnessCurve.sdrCombinedToSlider(
                            hardwareDDC: hw,
                            lutScale: lutScale,
                            perceptual: self.usePerceptualSDRCurve,
                            deepDimming: true
                        )
                    }
                    let allowVolumeSync = Date().timeIntervalSince(self.lastLocalVolumeWriteDate) > 3.0
                        && !(self.virtualAudioStatus.isBridging && self.virtualAudioStatus.targetDisplayID == item.0)
                    if allowVolumeSync {
                        if let v = item.2 { self.externalDisplays[idx].volume = Double(v) }
                        if let m = item.3 { self.externalDisplays[idx].muted = m }
                    }
                    if let c = item.4 { self.externalDisplays[idx].hardwareContrast = c }
                    if let g = item.5 { self.externalDisplays[idx].mstarGamma = g }
                    if let h = item.6 { self.externalDisplays[idx].mstarHDRMode = h }
                    if let f = item.7 { self.externalDisplays[idx].firmwareVersion = f }
                }
            }
        }
    }

    private func scheduleAsyncNitsUpdate() {
        nitsRefreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let map = self.engine.bridge.readIOMFBNitsByProduct()
            DispatchQueue.main.async {
                for idx in self.externalDisplays.indices {
                    let info = self.externalDisplays[idx].info
                    self.externalDisplays[idx].nits = map["\(info.vendorID):\(info.productID)"] ?? map["external_first"]
                }
            }
        }
        nitsRefreshWork = work
        bgQueue.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    // MARK: - 亮度控制

    public func setExternalBrightness(displayID: CGDirectDisplayID, slider: Double, propagateSync: Bool = true, showHUD: Bool = false) {
        let clamped = max(0.0, min(1.0, slider))
        guard let idx = externalDisplays.firstIndex(where: { $0.id == displayID }) else { return }
        externalDisplays[idx].sliderBrightness = clamped
        let disp = externalDisplays[idx].info

        let needClearGamma = hasResidualGamma
        let res = engine.setBrightness(for: disp, slider: clamped, clearGammaIfNeeded: needClearGamma)
        externalDisplays[idx].pipelineMode = res.mode
        if needClearGamma { hasResidualGamma = false }

        if res.mode == .nativeHDRReference {
            scheduleAsyncNitsUpdate()
        }

        if propagateSync && syncDisplays {
            for otherIdx in externalDisplays.indices where externalDisplays[otherIdx].id != displayID {
                externalDisplays[otherIdx].sliderBrightness = clamped
                _ = engine.setBrightness(for: externalDisplays[otherIdx].info, slider: clamped)
            }
            if let builtIn = builtInDisplay {
                applyBuiltInSlider(clamped, on: builtIn)
            }
        }

        if showHUD {
            let label: String
            if res.mode == .nativeHDRReference, let nits = externalDisplays[idx].nits {
                label = String(format: "%.0f nit", nits)
            } else {
                label = "\(Int((clamped * 100).rounded()))%"
            }
            hud.showMeter(
                icon: clamped <= 0.01 ? "sun.min.fill" : "sun.max.fill",
                valueText: label,
                progress: clamped,
                targetDisplayID: disp.id
            )
        }
    }

    public func setBuiltInBrightness(slider: Double, propagateSync: Bool = true, showHUD: Bool = false) {
        let clamped = max(0.0, min(1.0, slider))
        guard let builtIn = builtInDisplay else { return }
        applyBuiltInSlider(clamped, on: builtIn)

        if propagateSync && syncDisplays {
            for idx in externalDisplays.indices {
                externalDisplays[idx].sliderBrightness = clamped
                _ = engine.setBrightness(for: externalDisplays[idx].info, slider: clamped, clearGammaIfNeeded: hasResidualGamma)
            }
            hasResidualGamma = false
            scheduleAsyncNitsUpdate()
        }

        if showHUD {
            hud.showMeter(
                icon: clamped <= 0.01 ? "sun.min.fill" : "sun.max.fill",
                valueText: "\(Int((clamped * 100).rounded()))%",
                progress: clamped,
                targetDisplayID: builtIn.id
            )
        }
    }

    private func applyBuiltInSlider(_ slider: Double, on builtIn: DisplayInfo) {
        builtInSlider = slider
        let raw = BrightnessCurve.sliderToBuiltIn(slider, preventBlackout: preventBuiltInBlackout)
        suppressFollowerUntil = Date().addingTimeInterval(0.45)
        lastObservedBuiltInRaw = raw
        engine.bridge.setNativeBrightness(displayID: builtIn.id, value: raw)
    }

    private func updateBuiltInBrightnessFollower() {
        builtInFollowerTimer?.invalidate()
        builtInFollowerTimer = nil
        // 仅在未授予辅助功能权限且开启多屏同步时轮询跟随；避免 preventBuiltInBlackout 空跑高频 XPC
        guard !hotkeys.isListening && syncDisplays else { return }

        let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pollBuiltInBrightnessFallback()
            }
        }
        timer.tolerance = 0.05
        builtInFollowerTimer = timer
    }

    private func pollBuiltInBrightnessFallback() {
        // 已授予辅助功能权限时由 CGEventTap 直接零闪烁硬截断，不走轮询
        guard !hotkeys.isListening else { return }
        guard Date() >= suppressFollowerUntil, let builtIn = builtInDisplay else { return }
        guard let raw = engine.bridge.getNativeBrightness(displayID: builtIn.id) else { return }

        // 未授权时绝不在系统降到 0 黑屏后强行拉回（避免反复「黑一下又亮屏」闪烁），仅平滑单向跟随同步外接屏
        if lastObservedBuiltInRaw >= 0 && abs(raw - lastObservedBuiltInRaw) > 0.004 {
            lastObservedBuiltInRaw = raw
            let slider = BrightnessCurve.builtInToSlider(raw, preventBlackout: preventBuiltInBlackout)
            builtInSlider = slider
            if syncDisplays {
                for idx in externalDisplays.indices {
                    externalDisplays[idx].sliderBrightness = slider
                    _ = engine.setBrightness(for: externalDisplays[idx].info, slider: slider, clearGammaIfNeeded: hasResidualGamma)
                }
                hasResidualGamma = false
                scheduleAsyncNitsUpdate()
            }
        } else if lastObservedBuiltInRaw < 0 {
            lastObservedBuiltInRaw = raw
        }
    }

    // MARK: - 智能外接屏音量接管

    private func speakerIcon(for volume: Int, muted: Bool) -> String {
        if muted || volume <= 0 { return "speaker.slash.fill" }
        if volume < 34 { return "speaker.wave.1.fill" }
        if volume < 67 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    public func setExternalVolume(displayID: CGDirectDisplayID, percent: Int, showHUD: Bool = false) {
        guard let idx = externalDisplays.firstIndex(where: { $0.id == displayID }) else { return }
        let clamped = max(0, min(100, percent))
        lastLocalVolumeWriteDate = Date()
        externalDisplays[idx].volume = Double(clamped)
        if clamped > 0 && externalDisplays[idx].muted {
            externalDisplays[idx].muted = false
        }

        if virtualAudioStatus.isBridging && virtualAudioStatus.targetDisplayID == displayID {
            // 统一写入虚拟声卡原生音量 -> macOS 控制中心、系统设置与 DDC/软件增益自动全链路同步
            audioProxy.setVirtualVolume(percent: clamped)
            return
        }

        if clamped > 0, let ch = engine.ddcPool.channel(for: displayID) {
            ch.writeAsync(code: MonitorVCP.audioMutePlain, value: ch.profile.ddc.unmuteValue, via99: false, verify: false)
        }
        engine.setVolume(for: displayID, percent: clamped)
        if showHUD {
            hud.showMeter(
                icon: speakerIcon(for: clamped, muted: false),
                valueText: "\(clamped)%",
                progress: Double(clamped) / 100.0,
                dimmed: clamped == 0,
                targetDisplayID: displayID
            )
        }
    }

    public func stepExternalVolume(delta: Int) {
        let displays = audioCache.currentDisplays()

        guard let targetID = audioCache.currentExternalAudioDisplayID()
            ?? AudioOutputDetector.activeExternalAudioDisplayID(among: displays)
            ?? externalDisplays.first?.id,
              let idx = externalDisplays.firstIndex(where: { $0.id == targetID }) else {
            return
        }
        let nextVol = max(0, min(100, Int(externalDisplays[idx].volume.rounded()) + delta))
        setExternalVolume(displayID: targetID, percent: nextVol, showHUD: true)
    }

    public func toggleExternalMute(for displayID: CGDirectDisplayID? = nil, showHUD: Bool = true) {
        let displays = audioCache.currentDisplays()

        guard let targetID = displayID
            ?? activeExternalAudioDisplayID
            ?? audioCache.currentExternalAudioDisplayID()
            ?? AudioOutputDetector.activeExternalAudioDisplayID(among: displays)
            ?? externalDisplays.first?.id,
              let idx = externalDisplays.firstIndex(where: { $0.id == targetID }) else {
            return
        }
        lastLocalVolumeWriteDate = Date()
        let nextMuted = !externalDisplays[idx].muted
        externalDisplays[idx].muted = nextMuted

        if virtualAudioStatus.isBridging && virtualAudioStatus.targetDisplayID == targetID {
            audioProxy.setVirtualMuted(nextMuted)
            return
        }

        if let ch = engine.ddcPool.channel(for: targetID) {
            let val = nextMuted ? ch.profile.ddc.muteValue : ch.profile.ddc.unmuteValue
            ch.writeAsync(code: MonitorVCP.audioMutePlain, value: val, via99: false, verify: false)
        }
        if showHUD {
            let curVol = Int(externalDisplays[idx].volume.rounded())
            hud.showMeter(
                icon: speakerIcon(for: curVol, muted: nextMuted),
                valueText: nextMuted ? L10n.t("Muted", "静音") : "\(curVol)%",
                progress: nextMuted ? 0 : Double(curVol) / 100.0,
                dimmed: nextMuted,
                targetDisplayID: targetID
            )
        }
    }

    // MARK: - 模式切换

    public func applyPreset(_ preset: ColorModePreset, for displayID: CGDirectDisplayID) {
        guard let idx = externalDisplays.firstIndex(where: { $0.id == displayID }) else { return }
        guard !externalDisplays[idx].isSwitchingMode else { return }
        let disp = externalDisplays[idx].info
        let label = preset.localizedShortTitle(preferChinese: L10n.preferChinese)

        externalDisplays[idx].activePresetID = preset.id
        externalDisplays[idx].isSwitchingMode = true
        let willHandshake = (disp.isHDREnabled != preset.macHDREnabled)
        hud.showTransition(
            text: willHandshake
                ? L10n.t("Switching to \(label)…", "正在切换至 \(label)…")
                : L10n.t("Applying \(label)…", "正在应用 \(label)…"),
            completed: false,
            targetDisplayID: displayID
        )

        bgQueue.async { [weak self] in
            guard let self else { return }
            self.engine.applyPreset(preset, on: disp)
            DispatchQueue.main.async {
                if let i = self.externalDisplays.firstIndex(where: { $0.id == displayID }) {
                    self.externalDisplays[i].isSwitchingMode = false
                }
                self.lastDDCSyncDate = .distantPast
                self.refreshDisplays(syncDDCIfStale: false)
                self.hud.showTransition(
                    text: L10n.t("Switched to \(label)", "已切换至 \(label)"),
                    completed: true,
                    targetDisplayID: displayID
                )
            }
        }
    }

    // MARK: - 高级调节

    public func setColorProfile(_ choice: ColorProfileChoice, for displayID: CGDirectDisplayID) {
        engine.bridge.setColorProfile(displayID: displayID, choice: choice)
        engine.bridge.restoreCleanGamma()
        refreshDisplays(syncDDCIfStale: false)
    }

    public func setInputSource(_ input: MonitorInputSource, for displayID: CGDirectDisplayID) {
        guard let idx = externalDisplays.firstIndex(where: { $0.id == displayID }) else { return }
        externalDisplays[idx].inputSource = input
        engine.setInputSource(input, for: displayID, sync: false)
    }

    public func setMstarGamma(_ gamma: MstarGamma, for displayID: CGDirectDisplayID) {
        guard let idx = externalDisplays.firstIndex(where: { $0.id == displayID }) else { return }
        externalDisplays[idx].mstarGamma = gamma
        engine.ddcPool.channel(for: displayID)?.writeAsync(code: MonitorVCP.mstarGamma, value: gamma.rawValue, via99: true, verify: true)
    }

    public func setMstarHDRMode(_ mode: MstarHDRMode, for displayID: CGDirectDisplayID) {
        guard let idx = externalDisplays.firstIndex(where: { $0.id == displayID }) else { return }
        externalDisplays[idx].mstarHDRMode = mode
        engine.ddcPool.channel(for: displayID)?.writeAsync(code: MonitorVCP.mstarHDRMode, value: mode.rawValue, via99: true, verify: true)
    }

    public func setContrast(_ contrast: Int, for displayID: CGDirectDisplayID) {
        guard let idx = externalDisplays.firstIndex(where: { $0.id == displayID }) else { return }
        let c = max(0, min(100, contrast))
        externalDisplays[idx].hardwareContrast = c
        engine.setContrast(for: displayID, percent: c)
    }

    public func quitConflictingControllerAndRestore() {
        DisplayBridge.runningConflictingDisplayController()?.terminate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self else { return }
            self.engine.bridge.restoreCleanGamma()
            self.hasConflictingController = DisplayBridge.runningConflictingDisplayController() != nil
            self.hasResidualGamma = false
            self.refreshDisplays(syncDDCIfStale: true)
        }
    }

    public func restoreCleanGamma() {
        engine.bridge.restoreCleanGamma()
        hasResidualGamma = false
    }

    public func requestAccessibilityPermission() {
        accessibilityGranted = hotkeys.start(promptPermission: true)
        if !accessibilityGranted, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func handleMediaKey(_ action: MediaKeyAction) {
        let step = 1.0 / 16.0
        switch action {
        case .brightnessUp(let fine):
            let delta = fine ? step / 4 : step
            if let primary = externalDisplays.first {
                let target = min(1.0, primary.sliderBrightness + delta)
                setExternalBrightness(displayID: primary.id, slider: target, propagateSync: true, showHUD: true)
            } else {
                setBuiltInBrightness(slider: min(1.0, builtInSlider + delta), propagateSync: false, showHUD: true)
            }
        case .brightnessDown(let fine):
            let delta = fine ? step / 4 : step
            if let primary = externalDisplays.first {
                // 硬阻断：已经到底 (0.0，对应内置屏 ~2.8 nits 微亮余度) 时只展示 HUD，不再重复刷新亮度，绝不闪黑
                if primary.sliderBrightness <= 0.0001 {
                    let label = (primary.pipelineMode == .nativeHDRReference && primary.nits != nil)
                        ? String(format: "%.0f nit", primary.nits!)
                        : "0%"
                    hud.showMeter(icon: "sun.min.fill", valueText: label, progress: 0.0, targetDisplayID: primary.id)
                } else {
                    setExternalBrightness(displayID: primary.id, slider: max(0.0, primary.sliderBrightness - delta), propagateSync: true, showHUD: true)
                }
            } else {
                if builtInSlider <= 0.0001 {
                    hud.showMeter(icon: "sun.min.fill", valueText: "0%", progress: 0.0, targetDisplayID: builtInDisplay?.id)
                } else {
                    setBuiltInBrightness(slider: max(0.0, builtInSlider - delta), propagateSync: false, showHUD: true)
                }
            }
        case .volumeUp(let fine):
            stepExternalVolume(delta: fine ? 2 : 6)
        case .volumeDown(let fine):
            stepExternalVolume(delta: fine ? -2 : -6)
        case .muteToggle:
            toggleExternalMute()
        }
    }
}
