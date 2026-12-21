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
    public var supportsVolume: Bool
    public var isSwitchingMode: Bool = false

    // 高级设置窗口按需读取的硬件参数
    public var hardwareContrast: Int = 50
    public var titanGamma: TitanGamma = .g22
    public var titanHDRMode: TitanHDRMode = .auto
    public var titanLocalDimming: TitanLocalDimming = .off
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

    // 用户偏好（持久化）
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
    @Published public var interceptVolumeKeys: Bool = false {
        didSet {
            hotkeys.interceptVolumeKeys = interceptVolumeKeys
            UserDefaults.standard.set(interceptVolumeKeys, forKey: "interceptVolumeKeys")
        }
    }

    @Published public var hasLegacyMonitorControl: Bool = false
    @Published public var hasResidualGamma: Bool = false
    @Published public var accessibilityGranted: Bool = false
    @Published public var selectedSettingsTab: Int = 0
    @Published public var selectedAdvancedDisplayID: CGDirectDisplayID = 0

    private let bgQueue = DispatchQueue(label: "com.lumabar.state.bg", qos: .userInitiated)
    private var nitsRefreshWork: DispatchWorkItem?
    private var builtInFollowerTimer: Timer?
    private var lastObservedBuiltInRaw: Float = -1
    private var suppressFollowerUntil: Date = .distantPast
    private var lastDDCSyncDate: Date = .distantPast
    private var isSyncingDDC = false

    public init() {
        let ud = UserDefaults.standard
        if ud.object(forKey: "syncDisplays") != nil { syncDisplays = ud.bool(forKey: "syncDisplays") }
        if ud.object(forKey: "preventBuiltInBlackout") != nil { preventBuiltInBlackout = ud.bool(forKey: "preventBuiltInBlackout") }
        if ud.object(forKey: "usePerceptualSDRCurve") != nil { usePerceptualSDRCurve = ud.bool(forKey: "usePerceptualSDRCurve") }
        if ud.object(forKey: "interceptBrightnessKeys") != nil { interceptBrightnessKeys = ud.bool(forKey: "interceptBrightnessKeys") }
        interceptVolumeKeys = ud.bool(forKey: "interceptVolumeKeys")

        engine.preventBuiltInBlackout = preventBuiltInBlackout
        engine.usePerceptualSDRCurve = usePerceptualSDRCurve
        hotkeys.interceptBrightnessKeys = interceptBrightnessKeys
        hotkeys.interceptVolumeKeys = interceptVolumeKeys
        hotkeys.onAction = { [weak self] action in
            self?.handleHotkey(action)
        }
        accessibilityGranted = hotkeys.start(promptPermission: false)
        updateBuiltInBrightnessFollower()
    }

    // MARK: - 静默刷新（绝不卡主线程、绝不展示烦人转圈条）

    public func refreshDisplays(syncDDCIfStale: Bool = true) {
        hasLegacyMonitorControl = DisplayBridge.runningLegacyMonitorControl() != nil
        accessibilityGranted = HotkeyManager.isAccessibilityTrusted(prompt: false)
        if accessibilityGranted && !hotkeys.isListening {
            _ = hotkeys.start(promptPermission: false)
        }

        let all = engine.bridge.listDisplays(includeNits: false)
        engine.ddcPool.refreshChannels(for: all)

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
                supportsVolume: old?.supportsVolume ?? (engine.ddcPool.channel(for: info.id)?.isAvailableFast ?? false),
                isSwitchingMode: old?.isSwitchingMode ?? false,
                hardwareContrast: old?.hardwareContrast ?? 50,
                titanGamma: old?.titanGamma ?? .g22,
                titanHDRMode: old?.titanHDRMode ?? .auto,
                titanLocalDimming: old?.titanLocalDimming ?? (info.isHDREnabled ? .high : .off),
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
            var results: [(CGDirectDisplayID, Int?, Int?, Bool?, Bool, Int?, TitanGamma?, TitanHDRMode?, TitanLocalDimming?, String?)] = []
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
                var ld: TitanLocalDimming?
                var fw: String?
                if ch.profile.usesTitan99Protocol {
                    if let r = try? ch.readSync(code: MonitorVCP.titanGamma, via99: true, retries: 2) { gamma = TitanGamma(rawValue: r.current) }
                    if let r = try? ch.readSync(code: MonitorVCP.titanHDRMode, via99: true, retries: 2) { hdrMode = TitanHDRMode(rawValue: r.current) }
                    if let r = try? ch.readSync(code: MonitorVCP.titanLocalDimming, via99: true, retries: 2) { ld = TitanLocalDimming(rawValue: r.current) }
                    if let r = try? ch.readSync(code: MonitorVCP.titanFirmware, via99: false, retries: 2) {
                        fw = "\((r.current >> 12) & 0xF).\((r.current >> 8) & 0xF).\(r.current & 0xFF)"
                    }
                }
                results.append((disp.id, hwBri, vol, isMuted, vol != nil, contrast, gamma, hdrMode, ld, fw))
            }

            DispatchQueue.main.async {
                self.isSyncingDDC = false
                self.lastDDCSyncDate = Date()
                for item in results {
                    guard let idx = self.externalDisplays.firstIndex(where: { $0.id == item.0 }) else { continue }
                    if self.externalDisplays[idx].pipelineMode == .hardwareDDC, let hw = item.1 {
                        self.externalDisplays[idx].sliderBrightness = BrightnessCurve.hardwareDDCToSlider(hw, perceptual: self.usePerceptualSDRCurve)
                    }
                    if let v = item.2 { self.externalDisplays[idx].volume = Double(v) }
                    if let m = item.3 { self.externalDisplays[idx].muted = m }
                    self.externalDisplays[idx].supportsVolume = item.4
                    if let c = item.5 { self.externalDisplays[idx].hardwareContrast = c }
                    if let g = item.6 { self.externalDisplays[idx].titanGamma = g }
                    if let h = item.7 { self.externalDisplays[idx].titanHDRMode = h }
                    if let l = item.8 { self.externalDisplays[idx].titanLocalDimming = l }
                    if let f = item.9 { self.externalDisplays[idx].firmwareVersion = f }
                }
            }
        }
    }

    /// 节流异步读取 Apple Silicon IOMFB 尼特白点（绝不拖慢滑块拖动）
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

    // MARK: - 亮度控制（零卡顿 + 防黑屏 + 双向同步）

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

        // 若开启同步：同步其他外接屏和内置 MacBook 屏（带防黑屏下限）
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
            let subtitle: String
            if res.mode == .nativeHDRReference {
                let nits = externalDisplays[idx].nits
                subtitle = nits.map { String(format: "HDR · %.0f nits", $0) } ?? "HDR · \(Int((clamped * 100).rounded()))%"
            } else {
                subtitle = "\(Int((clamped * 100).rounded()))%"
            }
            hud.showMeter(
                icon: "sun.max.fill",
                title: disp.friendlyName,
                subtitle: subtitle,
                progress: clamped,
                targetDisplayID: disp.id
            )
        }
    }

    public func setBuiltInBrightness(slider: Double, propagateSync: Bool = true) {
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
    }

    private func applyBuiltInSlider(_ slider: Double, on builtIn: DisplayInfo) {
        builtInSlider = slider
        let raw = BrightnessCurve.sliderToBuiltIn(slider, preventBlackout: preventBuiltInBlackout)
        suppressFollowerUntil = Date().addingTimeInterval(0.45)
        lastObservedBuiltInRaw = raw
        engine.bridge.setNativeBrightness(displayID: builtIn.id, value: raw)
    }

    /// 无辅助功能权限时也能通过监听 MacBook 内置屏亮度变化，自动跟随系统 F1/F2 亮度键同步外接屏并防黑屏！
    private func updateBuiltInBrightnessFollower() {
        builtInFollowerTimer?.invalidate()
        builtInFollowerTimer = nil
        guard syncDisplays || preventBuiltInBlackout else { return }

        builtInFollowerTimer = Timer.scheduledTimer(withTimeInterval: 0.16, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollBuiltInBrightnessForSync()
            }
        }
    }

    private func pollBuiltInBrightnessForSync() {
        guard Date() >= suppressFollowerUntil, let builtIn = builtInDisplay else { return }
        guard let raw = engine.bridge.getNativeBrightness(displayID: builtIn.id) else { return }

        // 防黑屏护栏：用户按 F1 一直降到 0 黑屏时，自动托底回最低可见档位（0.0625）
        if preventBuiltInBlackout && raw < Float(BrightnessCurve.builtInSafeMin) - 0.005 {
            let floorVal = Float(BrightnessCurve.builtInSafeMin)
            suppressFollowerUntil = Date().addingTimeInterval(0.4)
            lastObservedBuiltInRaw = floorVal
            builtInSlider = 0.0
            engine.bridge.setNativeBrightness(displayID: builtIn.id, value: floorVal)
            if syncDisplays {
                for idx in externalDisplays.indices {
                    externalDisplays[idx].sliderBrightness = 0.0
                    _ = engine.setBrightness(for: externalDisplays[idx].info, slider: 0.0)
                }
                scheduleAsyncNitsUpdate()
            }
            return
        }

        // 检测用户是否通过笔记本键盘 F1/F2 修改了内置屏亮度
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

    // MARK: - 音量与静音

    public func setVolume(displayID: CGDirectDisplayID, percent: Double, showHUD: Bool = false) {
        let p = max(0, min(100, Int(percent.rounded())))
        guard let idx = externalDisplays.firstIndex(where: { $0.id == displayID }) else { return }
        externalDisplays[idx].volume = Double(p)
        if p > 0 && externalDisplays[idx].muted {
            externalDisplays[idx].muted = false
        }
        engine.setVolume(for: displayID, percent: p)
        if showHUD {
            hud.showMeter(
                icon: p == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill",
                title: externalDisplays[idx].info.friendlyName,
                subtitle: "音量 \(p)%",
                progress: Double(p) / 100.0,
                targetDisplayID: displayID
            )
        }
    }

    public func toggleMute(displayID: CGDirectDisplayID, showHUD: Bool = false) {
        guard let idx = externalDisplays.firstIndex(where: { $0.id == displayID }) else { return }
        let nextMuted = !externalDisplays[idx].muted
        externalDisplays[idx].muted = nextMuted
        if let ch = engine.ddcPool.channel(for: displayID) {
            let val: UInt16 = ch.profile.usesTitan99Protocol ? (nextMuted ? 0 : 1) : (nextMuted ? 2 : 1)
            ch.writeAsync(code: MonitorVCP.audioMutePlain, value: val, via99: false, verify: false)
        }
        if showHUD {
            hud.showMeter(
                icon: nextMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                title: externalDisplays[idx].info.friendlyName,
                subtitle: nextMuted ? "已静音" : "音量 \(Int(externalDisplays[idx].volume))%",
                progress: nextMuted ? 0 : externalDisplays[idx].volume / 100.0,
                targetDisplayID: displayID
            )
        }
    }

    // MARK: - 零不安感模式与 HDR 切换

    public func applyPreset(_ preset: ColorModePreset, for displayID: CGDirectDisplayID) {
        guard let idx = externalDisplays.firstIndex(where: { $0.id == displayID }) else { return }
        guard !externalDisplays[idx].isSwitchingMode else { return }
        let disp = externalDisplays[idx].info

        // 0ms 乐观更新 UI 选中态 + 弹出安定过渡提示
        externalDisplays[idx].activePresetID = preset.id
        externalDisplays[idx].isSwitchingMode = true
        let willHandshake = (disp.isHDREnabled != preset.macHDREnabled)
        hud.showTransition(
            title: "正在切换至「\(preset.shortTitle)」",
            subtitle: willHandshake ? "屏幕将短暂黑屏约 1 秒以重新握手信号…" : "正在平滑应用色彩配置…",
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
                    title: "已切换至「\(preset.shortTitle)」",
                    subtitle: preset.macHDREnabled ? "已启用原生参考白点调暗" : "已解锁物理背光平滑调暗",
                    completed: true,
                    targetDisplayID: displayID
                )
            }
        }
    }

    public func setHDR(_ enabled: Bool, for displayID: CGDirectDisplayID) {
        guard let idx = externalDisplays.firstIndex(where: { $0.id == displayID }) else { return }
        let disp = externalDisplays[idx].info
        let presets = ColorModePreset.presets(for: disp.vendorProfile)
        if enabled, let hdrPreset = presets.first(where: { $0.macHDREnabled }) {
            applyPreset(hdrPreset, for: displayID)
        } else if !enabled, let sdrPreset = presets.first(where: { !$0.macHDREnabled }) {
            applyPreset(sdrPreset, for: displayID)
        }
    }

    // MARK: - 高级窗口专用调节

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

    // MARK: - 冲突与权限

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

    // MARK: - 键盘快捷键处理

    private func handleHotkey(_ action: LumaHotkeyAction) {
        let step = 1.0 / 16.0
        guard let primary = externalDisplays.first else {
            // 无外接屏时安全调节内置屏（绝不黑屏）
            switch action {
            case .brightnessUp(let fine): setBuiltInBrightness(slider: builtInSlider + (fine ? step / 4 : step), propagateSync: false)
            case .brightnessDown(let fine): setBuiltInBrightness(slider: builtInSlider - (fine ? step / 4 : step), propagateSync: false)
            default: break
            }
            return
        }

        switch action {
        case .brightnessUp(let fine):
            setExternalBrightness(displayID: primary.id, slider: primary.sliderBrightness + (fine ? step / 4 : step), propagateSync: true, showHUD: true)
        case .brightnessDown(let fine):
            setExternalBrightness(displayID: primary.id, slider: primary.sliderBrightness - (fine ? step / 4 : step), propagateSync: true, showHUD: true)
        case .volumeUp(let fine):
            setVolume(displayID: primary.id, percent: primary.volume + (fine ? 2 : 6), showHUD: true)
        case .volumeDown(let fine):
            setVolume(displayID: primary.id, percent: primary.volume - (fine ? 2 : 6), showHUD: true)
        case .muteToggle:
            toggleMute(displayID: primary.id, showHUD: true)
        case .toggleHDR:
            if primary.info.supportsHDR {
                setHDR(!primary.info.isHDREnabled, for: primary.id)
            }
        }
    }
}
