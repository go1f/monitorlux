import Foundation
import AppKit
import Combine
import CoreGraphics
import LumaCore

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
    public var titanGamma: TitanGamma = .g22
    public var titanHDRMode: TitanHDRMode = .auto
    public var inputSource: MonitorInputSource = .auto
    public var firmwareVersion: String = ""
}

@MainActor
public final class LumaState: ObservableObject {
    public let engine = LumaEngine()
    public let hud = LumaHUDController()
    public let hotkeys = HotkeyManager()

    @Published public var externalDisplays: [ExternalDisplayState] = []
    @Published public var builtInDisplay: DisplayInfo? = nil
    @Published public var builtInSlider: Double = 0.50

    // 默认偏好：开机自动启动、双屏默认同步亮度、外屏音量键默认接管、最低亮度留余度防黑屏
    @Published public var launchAtLogin: Bool = true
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

    @Published public var hasLegacyMonitorControl: Bool = false
    @Published public var hasResidualGamma: Bool = false
    @Published public var accessibilityGranted: Bool = false
    @Published public var activeExternalAudioName: String? = nil
    @Published public var selectedSettingsTab: Int = 0
    @Published public var selectedAdvancedDisplayID: CGDirectDisplayID = 0

    private let bgQueue = DispatchQueue(label: "com.lumabar.state.bg", qos: .userInitiated)
    private var nitsRefreshWork: DispatchWorkItem?
    private var builtInFollowerTimer: Timer?
    private var lastObservedBuiltInRaw: Float = -1
    private var suppressFollowerUntil: Date = .distantPast
    private var lastDDCSyncDate: Date = .distantPast
    private var isSyncingDDC = false

    // 线程安全缓存当前在线显示器，供 CGEventTap 回调微秒级查询音频设备匹配
    private let audioCacheLock = NSLock()
    private var cachedDisplaysForAudio: [DisplayInfo] = []

    public init() {
        let ud = UserDefaults.standard
        if ud.object(forKey: "syncDisplays") != nil { syncDisplays = ud.bool(forKey: "syncDisplays") }
        if ud.object(forKey: "preventBuiltInBlackout") != nil { preventBuiltInBlackout = ud.bool(forKey: "preventBuiltInBlackout") }
        if ud.object(forKey: "usePerceptualSDRCurve") != nil { usePerceptualSDRCurve = ud.bool(forKey: "usePerceptualSDRCurve") }
        if ud.object(forKey: "interceptBrightnessKeys") != nil { interceptBrightnessKeys = ud.bool(forKey: "interceptBrightnessKeys") }
        if ud.object(forKey: "interceptExternalVolumeKeysV2") != nil { interceptVolumeKeys = ud.bool(forKey: "interceptExternalVolumeKeysV2") }

        engine.preventBuiltInBlackout = preventBuiltInBlackout
        engine.usePerceptualSDRCurve = usePerceptualSDRCurve
        hotkeys.interceptBrightnessKeys = interceptBrightnessKeys
        hotkeys.interceptVolumeKeys = interceptVolumeKeys

        hotkeys.shouldInterceptVolume = { [weak self] in
            guard let self else { return false }
            self.audioCacheLock.lock()
            let displays = self.cachedDisplaysForAudio
            self.audioCacheLock.unlock()
            return AudioOutputDetector.activeExternalAudioDisplayID(among: displays) != nil
        }

        hotkeys.onAction = { [weak self] action in
            self?.handleMediaKey(action)
        }
        accessibilityGranted = hotkeys.start(promptPermission: false)
        launchAtLogin = LaunchAtLoginManager.ensureDefaultEnabledIfFirstLaunch()
        updateBuiltInBrightnessFollower()
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        _ = LaunchAtLoginManager.setEnabled(enabled)
        launchAtLogin = LaunchAtLoginManager.isEnabled
    }

    // MARK: - 静默刷新状态

    public func refreshDisplays(syncDDCIfStale: Bool = true) {
        hasLegacyMonitorControl = DisplayBridge.runningLegacyMonitorControl() != nil
        accessibilityGranted = HotkeyManager.isAccessibilityTrusted(prompt: false)
        if accessibilityGranted && !hotkeys.isListening {
            _ = hotkeys.start(promptPermission: false)
        }

        let all = engine.bridge.listDisplays(includeNits: false)
        audioCacheLock.lock()
        cachedDisplaysForAudio = all
        audioCacheLock.unlock()

        engine.ddcPool.refreshChannels(for: all)

        if let audioOut = AudioOutputDetector.currentDefaultOutput(), audioOut.isExternalDisplayWithoutNativeVolume {
            activeExternalAudioName = audioOut.name
        } else {
            activeExternalAudioName = nil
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
                titanGamma: old?.titanGamma ?? .g22,
                titanHDRMode: old?.titanHDRMode ?? .auto,
                inputSource: old?.inputSource ?? .auto,
                firmwareVersion: old?.firmwareVersion ?? ""
            )
        }
        hasResidualGamma = externals.contains(where: { $0.hasResidualGammaDimming })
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
            var results: [(CGDirectDisplayID, Int?, Int?, Bool?, Int?, TitanGamma?, TitanHDRMode?, String?)] = []
            for disp in externals {
                guard let ch = self.engine.ddcPool.channel(for: disp.id), ch.isAvailableFast else { continue }
                _ = ch.settleSync()
                let hwBri = (try? ch.readSync(code: MonitorVCP.brightness, via99: false, retries: 2)).map { Int($0.current) }
                let vol = (try? ch.readSync(code: MonitorVCP.volumePlain, via99: false, retries: 2)).map { Int($0.current) }
                let muteRaw = (try? ch.readSync(code: MonitorVCP.audioMutePlain, via99: false, retries: 2))?.current
                let isMuted: Bool? = muteRaw.map { ch.profile.usesTitan99Protocol ? ($0 == 0) : ($0 == 2) }
                let contrast = (try? ch.readSync(code: MonitorVCP.contrast, via99: false, retries: 2)).map { Int($0.current) }

                var gamma: TitanGamma?
                var hdrMode: TitanHDRMode?
                var fw: String?
                if ch.profile.usesTitan99Protocol {
                    if let r = try? ch.readSync(code: MonitorVCP.titanGamma, via99: true, retries: 2) { gamma = TitanGamma(rawValue: r.current) }
                    if let r = try? ch.readSync(code: MonitorVCP.titanHDRMode, via99: true, retries: 2) { hdrMode = TitanHDRMode(rawValue: r.current) }
                    if let r = try? ch.readSync(code: MonitorVCP.titanFirmware, via99: false, retries: 2) {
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
                        self.externalDisplays[idx].sliderBrightness = BrightnessCurve.hardwareDDCToSlider(
                            hw,
                            perceptual: self.usePerceptualSDRCurve,
                            preventBlackout: self.preventBuiltInBlackout
                        )
                    }
                    if let v = item.2 { self.externalDisplays[idx].volume = Double(v) }
                    if let m = item.3 { self.externalDisplays[idx].muted = m }
                    if let c = item.4 { self.externalDisplays[idx].hardwareContrast = c }
                    if let g = item.5 { self.externalDisplays[idx].titanGamma = g }
                    if let h = item.6 { self.externalDisplays[idx].titanHDRMode = h }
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

    // MARK: - 亮度控制（硬底线防黑屏 + 双屏默认同步）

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

    /// 无权限兜底跟随器（已授予辅助功能权限时由 CGEventTap 直接零闪烁硬截断，不触发黑屏）
    private func updateBuiltInBrightnessFollower() {
        builtInFollowerTimer?.invalidate()
        builtInFollowerTimer = nil
        guard syncDisplays || preventBuiltInBlackout else { return }

        builtInFollowerTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollBuiltInBrightnessFallback()
            }
        }
    }

    private func pollBuiltInBrightnessFallback() {
        // 已由 CGEventTap 接管亮度键时无需靠轮询抢救
        guard !hotkeys.isListening else { return }
        guard Date() >= suppressFollowerUntil, let builtIn = builtInDisplay else { return }
        guard let raw = engine.bridge.getNativeBrightness(displayID: builtIn.id) else { return }

        // 提前在 0.125（第 2 格、远未黑屏前）就托底停在 0.10，最大限度避免未授权时闪黑
        let minSafe = Float(BrightnessCurve.builtInSafeMin)
        if preventBuiltInBlackout && raw < minSafe {
            suppressFollowerUntil = Date().addingTimeInterval(0.35)
            lastObservedBuiltInRaw = minSafe
            builtInSlider = 0.0
            engine.bridge.setNativeBrightness(displayID: builtIn.id, value: minSafe)
            if syncDisplays {
                for idx in externalDisplays.indices {
                    externalDisplays[idx].sliderBrightness = 0.0
                    _ = engine.setBrightness(for: externalDisplays[idx].info, slider: 0.0)
                }
                scheduleAsyncNitsUpdate()
            }
            return
        }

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

    // MARK: - 外接屏音量接管（带 1:1 macOS 27 原生顶部胶囊进度 HUD）

    private func speakerIcon(for volume: Int, muted: Bool) -> String {
        if muted || volume <= 0 { return "speaker.slash.fill" }
        if volume < 34 { return "speaker.wave.1.fill" }
        if volume < 67 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    public func stepExternalVolume(delta: Int) {
        audioCacheLock.lock()
        let displays = cachedDisplaysForAudio
        audioCacheLock.unlock()

        guard let targetID = AudioOutputDetector.activeExternalAudioDisplayID(among: displays) ?? externalDisplays.first?.id,
              let idx = externalDisplays.firstIndex(where: { $0.id == targetID }) else {
            return
        }
        let nextVol = max(0, min(100, Int(externalDisplays[idx].volume.rounded()) + delta))
        externalDisplays[idx].volume = Double(nextVol)
        if nextVol > 0 && externalDisplays[idx].muted {
            externalDisplays[idx].muted = false
            if let ch = engine.ddcPool.channel(for: targetID) {
                let unmuteVal: UInt16 = ch.profile.usesTitan99Protocol ? 1 : 1
                ch.writeAsync(code: MonitorVCP.audioMutePlain, value: unmuteVal, via99: false, verify: false)
            }
        }
        engine.setVolume(for: targetID, percent: nextVol)
        hud.showMeter(
            icon: speakerIcon(for: nextVol, muted: false),
            valueText: "\(nextVol)%",
            progress: Double(nextVol) / 100.0,
            dimmed: nextVol == 0,
            targetDisplayID: targetID
        )
    }

    public func toggleExternalMute() {
        audioCacheLock.lock()
        let displays = cachedDisplaysForAudio
        audioCacheLock.unlock()

        guard let targetID = AudioOutputDetector.activeExternalAudioDisplayID(among: displays) ?? externalDisplays.first?.id,
              let idx = externalDisplays.firstIndex(where: { $0.id == targetID }) else {
            return
        }
        let nextMuted = !externalDisplays[idx].muted
        externalDisplays[idx].muted = nextMuted
        if let ch = engine.ddcPool.channel(for: targetID) {
            let val: UInt16 = ch.profile.usesTitan99Protocol ? (nextMuted ? 0 : 1) : (nextMuted ? 2 : 1)
            ch.writeAsync(code: MonitorVCP.audioMutePlain, value: val, via99: false, verify: false)
        }
        let curVol = Int(externalDisplays[idx].volume.rounded())
        hud.showMeter(
            icon: speakerIcon(for: curVol, muted: nextMuted),
            valueText: nextMuted ? "静音" : "\(curVol)%",
            progress: nextMuted ? 0 : Double(curVol) / 100.0,
            dimmed: nextMuted,
            targetDisplayID: targetID
        )
    }

    // MARK: - 模式切换

    public func applyPreset(_ preset: ColorModePreset, for displayID: CGDirectDisplayID) {
        guard let idx = externalDisplays.firstIndex(where: { $0.id == displayID }) else { return }
        guard !externalDisplays[idx].isSwitchingMode else { return }
        let disp = externalDisplays[idx].info

        externalDisplays[idx].activePresetID = preset.id
        externalDisplays[idx].isSwitchingMode = true
        let willHandshake = (disp.isHDREnabled != preset.macHDREnabled)
        hud.showTransition(
            text: willHandshake ? "正在切换至 \(preset.shortTitle)…" : "正在应用 \(preset.shortTitle)…",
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
                    text: "已切换至 \(preset.shortTitle)",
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
        guard let ch = engine.ddcPool.channel(for: displayID) else { return }
        if ch.profile.usesTitan99Protocol {
            ch.writeAsync(code: MonitorVCP.titanInput99, value: input.titan99Value, via99: true, verify: false)
        } else if let mccs = input.mccsValue {
            ch.writeAsync(code: MonitorVCP.inputSourcePlain, value: mccs, via99: false, verify: false)
        }
    }

    public func setTitanGamma(_ gamma: TitanGamma, for displayID: CGDirectDisplayID) {
        guard let idx = externalDisplays.firstIndex(where: { $0.id == displayID }) else { return }
        externalDisplays[idx].titanGamma = gamma
        engine.ddcPool.channel(for: displayID)?.writeAsync(code: MonitorVCP.titanGamma, value: gamma.rawValue, via99: true, verify: true)
    }

    public func setTitanHDRMode(_ mode: TitanHDRMode, for displayID: CGDirectDisplayID) {
        guard let idx = externalDisplays.firstIndex(where: { $0.id == displayID }) else { return }
        externalDisplays[idx].titanHDRMode = mode
        engine.ddcPool.channel(for: displayID)?.writeAsync(code: MonitorVCP.titanHDRMode, value: mode.rawValue, via99: true, verify: true)
    }

    public func setContrast(_ contrast: Int, for displayID: CGDirectDisplayID) {
        guard let idx = externalDisplays.firstIndex(where: { $0.id == displayID }) else { return }
        let c = max(0, min(100, contrast))
        externalDisplays[idx].hardwareContrast = c
        if let ch = engine.ddcPool.channel(for: displayID) {
            ch.writeAsync(code: MonitorVCP.contrast, value: UInt16(c), via99: ch.profile.usesTitan99Protocol, verify: false)
        }
    }

    public func quitLegacyMonitorControlAndRestore() {
        DisplayBridge.runningLegacyMonitorControl()?.terminate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self else { return }
            self.engine.bridge.restoreCleanGamma()
            self.hasLegacyMonitorControl = DisplayBridge.runningLegacyMonitorControl() != nil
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

    // MARK: - 媒体键处理（硬阻断防黑屏 + 智能外屏音量）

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
                // 硬阻断：到底 (0.0，对应内置屏 10% 余度) 后不再继续下调，绝不闪黑
                let target = max(0.0, primary.sliderBrightness - delta)
                setExternalBrightness(displayID: primary.id, slider: target, propagateSync: true, showHUD: true)
            } else {
                let target = max(0.0, builtInSlider - delta)
                setBuiltInBrightness(slider: target, propagateSync: false, showHUD: true)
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
