import Foundation
import CoreGraphics

/// 亮度控制通道模式
public enum BrightnessPipelineMode: String, Sendable {
    /// HDR 开启：走 Apple Silicon 原生 DisplayServices (IOMFBBrightnessLevel) 参考白点调节
    case nativeHDRReference
    /// SDR 开启：走外接屏硬件 DDC/CI VCP 0x10 物理背光调节
    case hardwareDDC
    /// MacBook 内置屏（带防黑屏最低亮度保护）
    case builtInSafeNative
}

/// 亮度曲线与防黑屏保护计算
public enum BrightnessCurve {
    /// HDR 原生白点安全区间（经实机测得：0.02 ≈ 4.5 nits 暗室极柔和且不黑屏，1.0 = 全亮）
    public static let hdrMinDS: Double = 0.02
    public static let hdrMaxDS: Double = 1.00

    /// SDR 两段式无缝超暗延伸切换点：
    /// - slider >= 0.35: 纯物理硬件背光 VCP 0x10 (0% ~ 100%)，Gamma LUT 保持纯净 1.0
    /// - slider <  0.35: 硬件背光保持 0%，无缝衔接单屏 1D 硬件 LUT 暗室延伸（1.0 -> 0.20），专治 AOC Nano IPS Black 最低背光依然刺眼
    public static let sdrHardwareSplit: Double = 0.35
    public static let sdrMinLUTScale: Double = 0.20

    /// MacBook 内置屏防黑屏余度下限（经实机测得：0.08 ≈ 2.84 nits 暗室柔和微亮，远离 0.00 熄屏黑屏线）
    public static let builtInSafeMin: Double = 0.08

    public static func sliderToNativeHDR(_ slider: Double) -> Float {
        let s = max(0.0, min(1.0, slider))
        let mapped = hdrMinDS + (hdrMaxDS - hdrMinDS) * pow(s, 0.88)
        return Float(max(0.0, min(1.0, mapped)))
    }

    public static func nativeHDRToSlider(_ dsValue: Float) -> Double {
        let v = max(hdrMinDS, min(hdrMaxDS, Double(dsValue)))
        let norm = (v - hdrMinDS) / (hdrMaxDS - hdrMinDS)
        return max(0.0, min(1.0, pow(norm, 1.0 / 0.88)))
    }

    /// 将 SDR 滑块 (0.0...1.0) 拆分为 (物理背光 0..100, 单屏暗室 LUT 缩放 0.20..1.0)
    public static func sliderToSDRCombined(
        _ slider: Double,
        perceptual: Bool = true,
        deepDimming: Bool = true
    ) -> (hardwareDDC: Int, lutScale: Float) {
        let s = max(0.0, min(1.0, slider))
        guard deepDimming else {
            let curved = perceptual ? pow(s, 1.35) : s
            return (Int((curved * 100.0).rounded()), 1.0)
        }
        if s >= sdrHardwareSplit {
            let norm = (s - sdrHardwareSplit) / (1.0 - sdrHardwareSplit)
            let curved = perceptual ? pow(norm, 1.35) : norm
            return (Int((curved * 100.0).rounded()), 1.0)
        } else {
            let norm = s / sdrHardwareSplit
            let scale = sdrMinLUTScale + (1.0 - sdrMinLUTScale) * pow(norm, 1.15)
            return (0, Float(max(sdrMinLUTScale, min(1.0, scale))))
        }
    }

    /// 将 (物理背光 0..100, 单屏 LUT 缩放) 反向还原为 SDR 滑块 (0.0...1.0)
    public static func sdrCombinedToSlider(
        hardwareDDC: Int,
        lutScale: Float = 1.0,
        perceptual: Bool = true,
        deepDimming: Bool = true
    ) -> Double {
        let hw = max(0, min(100, hardwareDDC))
        let lut = max(sdrMinLUTScale, min(1.0, Double(lutScale)))
        guard deepDimming else {
            let norm = Double(hw) / 100.0
            return perceptual ? pow(norm, 1.0 / 1.35) : norm
        }
        if hw > 0 || lut >= 0.99 {
            let norm = Double(hw) / 100.0
            let inv = perceptual ? pow(norm, 1.0 / 1.35) : norm
            return max(sdrHardwareSplit, min(1.0, sdrHardwareSplit + (1.0 - sdrHardwareSplit) * inv))
        } else {
            let norm = (lut - sdrMinLUTScale) / (1.0 - sdrMinLUTScale)
            let inv = pow(max(0.0, norm), 1.0 / 1.15)
            return max(0.0, min(sdrHardwareSplit, inv * sdrHardwareSplit))
        }
    }

    public static func sliderToHardwareDDC(_ slider: Double, perceptual: Bool = true, deepDimming: Bool = true) -> Int {
        sliderToSDRCombined(slider, perceptual: perceptual, deepDimming: deepDimming).hardwareDDC
    }

    public static func hardwareDDCToSlider(_ ddc: Int, perceptual: Bool = true, deepDimming: Bool = true) -> Double {
        sdrCombinedToSlider(hardwareDDC: ddc, lutScale: 1.0, perceptual: perceptual, deepDimming: deepDimming)
    }

    /// 笔记本屏幕防黑屏映射：滑块到底 0.0 仍停在 builtInSafeMin (0.08 ≈ 2.84 nits) 柔和可见余度，绝不黑屏
    public static func sliderToBuiltIn(_ slider: Double, preventBlackout: Bool) -> Float {
        let s = max(0.0, min(1.0, slider))
        guard preventBlackout else { return Float(s) }
        return Float(builtInSafeMin + (1.0 - builtInSafeMin) * s)
    }

    public static func builtInToSlider(_ raw: Float, preventBlackout: Bool) -> Double {
        let r = max(0.0, min(1.0, Double(raw)))
        guard preventBlackout else { return r }
        if r <= builtInSafeMin + 1e-5 { return 0.0 }
        return max(0.0, min(1.0, (r - builtInSafeMin) / (1.0 - builtInSafeMin)))
    }
}

/// 线程安全、零死锁的高频写入合并器（专治滑块快速拖动 I2C 积压与重入崩溃）
public final class CoalescedWorker<Key: Hashable & Sendable, Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let ioQueue: DispatchQueue
    private var pending: [Key: Value] = [:]
    private var isDraining = false
    private let handler: @Sendable (Key, Value) -> Void

    public init(label: String, handler: @escaping @Sendable (Key, Value) -> Void) {
        self.ioQueue = DispatchQueue(label: label, qos: .userInitiated)
        self.handler = handler
    }

    public func submit(key: Key, value: Value) {
        lock.lock()
        pending[key] = value
        let shouldStart = !isDraining
        if shouldStart { isDraining = true }
        lock.unlock()

        if shouldStart {
            ioQueue.async { [weak self] in
                self?.drainLoop()
            }
        }
    }

    private func drainLoop() {
        while true {
            lock.lock()
            let nextPair = pending.first
            if let (k, _) = nextPair {
                pending.removeValue(forKey: k)
            } else {
                isDraining = false
            }
            lock.unlock()

            guard let (key, value) = nextPair else { return }
            handler(key, value)
        }
    }
}

/// MonitorLux 多屏统一亮度、音量、输入源与色彩预设引擎
public final class MonitorLuxEngine: @unchecked Sendable {
    public let bridge: DisplayBridge
    public let ddcPool: DDCChannelPool

    public var usePerceptualSDRCurve: Bool = true
    public var preventBuiltInBlackout: Bool = true

    private struct WriteKey: Hashable, Sendable {
        let displayID: CGDirectDisplayID
        let kind: Int // 0 = brightness, 1 = volume, 2 = contrast
    }

    private lazy var ddcWriter: CoalescedWorker<WriteKey, Int> = CoalescedWorker(
        label: "io.github.go1f.monitorlux.coalesced.ddc"
    ) { [weak self] key, value in
        guard let self, let channel = self.ddcPool.channel(for: key.displayID) else { return }
        let clamped = UInt16(max(0, min(100, value)))
        switch key.kind {
        case 0:
            try? channel.writeSync(
                code: MonitorVCP.brightness,
                value: clamped,
                via99: channel.profile.usesMstar99Protocol,
                verify: false
            )
        case 1:
            try? channel.writeSync(code: MonitorVCP.volumePlain, value: clamped, via99: false, verify: false)
        case 2:
            try? channel.writeSync(
                code: MonitorVCP.contrast,
                value: clamped,
                via99: channel.profile.usesMstar99Protocol,
                verify: false
            )
        default:
            break
        }
    }

    public init(bridge: DisplayBridge = DisplayBridge(), ddcPool: DDCChannelPool = DDCChannelPool()) {
        self.bridge = bridge
        self.ddcPool = ddcPool
    }

    public func activePipeline(for display: DisplayInfo) -> BrightnessPipelineMode {
        if display.isBuiltIn {
            return .builtInSafeNative
        }
        if display.isHDREnabled && display.canUseNativeBrightness {
            return .nativeHDRReference
        }
        if let ch = ddcPool.channel(for: display.id), ch.isAvailableFast {
            return .hardwareDDC
        }
        return .nativeHDRReference
    }

    /// 零阻塞设置任意显示器亮度（主线程安全，绝不卡顿不死锁）
    @discardableResult
    public func setBrightness(
        for display: DisplayInfo,
        slider: Double,
        clearGammaIfNeeded: Bool = false
    ) -> (mode: BrightnessPipelineMode, hardwarePercent: Int?, lutScale: Float) {
        let clamped = max(0.0, min(1.0, slider))
        let mode = activePipeline(for: display)

        switch mode {
        case .builtInSafeNative:
            let safeVal = BrightnessCurve.sliderToBuiltIn(clamped, preventBlackout: preventBuiltInBlackout)
            bridge.setNativeBrightness(displayID: display.id, value: safeVal)
            return (.builtInSafeNative, nil, 1.0)

        case .nativeHDRReference:
            if clearGammaIfNeeded {
                bridge.restoreIdentityGamma(displayID: display.id)
            }
            let ds = BrightnessCurve.sliderToNativeHDR(clamped)
            bridge.setNativeBrightness(displayID: display.id, value: ds)
            return (.nativeHDRReference, nil, 1.0)

        case .hardwareDDC:
            let combined = BrightnessCurve.sliderToSDRCombined(
                clamped,
                perceptual: usePerceptualSDRCurve,
                deepDimming: true
            )
            // 仅对目标 SDR 外接屏应用暗室 1D LUT（>= 35% 恢复纯正 1.0 表；绝不影响内置屏与其他屏幕）
            bridge.setDisplayLuminanceScale(displayID: display.id, factor: combined.lutScale)
            ddcWriter.submit(key: WriteKey(displayID: display.id, kind: 0), value: combined.hardwareDDC)
            return (.hardwareDDC, combined.hardwareDDC, combined.lutScale)
        }
    }

    /// 零阻塞设置外接屏音量
    public func setVolume(for displayID: CGDirectDisplayID, percent: Int) {
        ddcWriter.submit(key: WriteKey(displayID: displayID, kind: 1), value: max(0, min(100, percent)))
    }

    /// 零阻塞设置外接屏对比度
    public func setContrast(for displayID: CGDirectDisplayID, percent: Int) {
        ddcWriter.submit(key: WriteKey(displayID: displayID, kind: 2), value: max(0, min(100, percent)))
    }

    /// 切换外接屏视频输入源（软 KVM）
    public func setInputSource(_ input: MonitorInputSource, for displayID: CGDirectDisplayID, sync: Bool = false) {
        guard let ch = ddcPool.channel(for: displayID) else { return }
        if ch.profile.usesMstar99Protocol {
            if sync {
                try? ch.writeSync(code: MonitorVCP.mstarInput99, value: input.mstar99Value, via99: true, verify: false)
            } else {
                ch.writeAsync(code: MonitorVCP.mstarInput99, value: input.mstar99Value, via99: true, verify: false)
            }
        } else if let mccs = input.mccsValue {
            if sync {
                try? ch.writeSync(code: MonitorVCP.inputSourcePlain, value: mccs, via99: false, verify: false)
            } else {
                ch.writeAsync(code: MonitorVCP.inputSourcePlain, value: mccs, via99: false, verify: false)
            }
        }
    }

    /// 后台执行一键色彩场景切换（数据驱动：联动 HDR + ColorSync ICC + 社区 JSON 硬件 VCP 步骤 + 舒适亮度）
    public func applyPreset(_ preset: ColorModePreset, on display: DisplayInfo) {
        bridge.restoreCleanGamma()

        let currentHDR = bridge.isHDREnabled(displayID: display.id)
        if currentHDR != preset.macHDREnabled {
            bridge.setHDREnabled(displayID: display.id, enabled: preset.macHDREnabled)
            // 等待显示器信号完成 SDR/HDR 握手
            Thread.sleep(forTimeInterval: 1.35)
            let updatedDisplays = bridge.listDisplays(includeNits: false)
            ddcPool.refreshChannels(for: updatedDisplays)
        }

        bridge.setColorProfile(displayID: display.id, choice: preset.colorProfile)

        if let ch = ddcPool.channel(for: display.id), ch.isAvailableFast {
            _ = ch.settleSync()
            for step in preset.vcpWrites {
                guard let code = step.parsedCode else { continue }
                try? ch.writeSync(
                    code: code,
                    value: step.value,
                    via99: step.via99 && ch.profile.usesMstar99Protocol,
                    verify: step.verify
                )
                if step.delayMs > 0 {
                    Thread.sleep(forTimeInterval: Double(step.delayMs) / 1000.0)
                }
            }
        }

        if let targetSlider = preset.suggestedSlider {
            if preset.macHDREnabled {
                bridge.restoreIdentityGamma(displayID: display.id)
                let ds = BrightnessCurve.sliderToNativeHDR(targetSlider)
                bridge.setNativeBrightness(displayID: display.id, value: ds)
            } else if let ch = ddcPool.channel(for: display.id), ch.isAvailableFast {
                let combined = BrightnessCurve.sliderToSDRCombined(
                    targetSlider,
                    perceptual: usePerceptualSDRCurve,
                    deepDimming: true
                )
                bridge.setDisplayLuminanceScale(displayID: display.id, factor: combined.lutScale)
                try? ch.writeSync(
                    code: MonitorVCP.brightness,
                    value: UInt16(combined.hardwareDDC),
                    via99: ch.profile.usesMstar99Protocol,
                    verify: true
                )
            }
        } else {
            bridge.restoreIdentityGamma(displayID: display.id)
        }
    }
}
