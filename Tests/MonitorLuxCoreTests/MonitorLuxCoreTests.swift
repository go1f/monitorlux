import Testing
import Foundation
@testable import MonitorLuxCore

@Suite("MonitorLuxCore 协议、社区 JSON 配置库、并发安全与多屏曲线测试")
struct MonitorLuxCoreTests {
    @Test("DDC GET/SET 帧校验和准确")
    func ddcFrameEncoding() {
        #expect(DDCFrameCodec.encodeGet(code: 0x10) == [0x82, 0x01, 0x10, 0xAC])
        #expect(DDCFrameCodec.encodeGet(code: 0x99) == [0x82, 0x01, 0x99, 0x25])
        #expect(DDCFrameCodec.encodeSet(code: 0x47, value: 6) == [0x84, 0x03, 0x47, 0x00, 0x06, 0xF9])
    }

    @Test("通用外接屏优先开箱即用，同时精准匹配社区特调配置档")
    func profileRegistryResolution() {
        let registry = MonitorProfileRegistry()

        // 任意主流外接显示器自动回落标准 DDC/CI 通用配置档
        let dell = registry.resolve(name: "DELL U2723QE", vendorID: 4268, productID: 41502, isBuiltIn: false)
        #expect(dell.id == "generic-external")
        #expect(!dell.usesMstar99Protocol)
        #expect(ColorModePreset.presets(for: dell).count == 3)

        let lg = registry.resolve(name: "LG HDR 4K", vendorID: 7789, productID: 23310, isBuiltIn: false)
        #expect(lg.id == "generic-external")

        // 社区验证特调配置档精准匹配
        let titan = registry.resolve(name: "P275MV MAX", vendorID: 12547, productID: 37090, isBuiltIn: false)
        #expect(titan.id == "titan-army-p275mv-max")
        #expect(titan.usesMstar99Protocol)
        #expect(titan.ddc.muteValue == 0)
        #expect(ColorModePreset.presets(for: titan).count == 3)

        let aoc = registry.resolve(name: "U27U2D", vendorID: 1507, productID: 9987, isBuiltIn: false)
        #expect(aoc.id == "aoc-u27u2dp")
        #expect(!aoc.usesMstar99Protocol)
        #expect(aoc.ddc.muteValue == 2)

        let builtIn = registry.resolve(name: "Built-in Retina Display", vendorID: 1552, productID: 41042, isBuiltIn: true)
        #expect(builtIn.id == "apple-built-in")
    }

    @Test("仓库 profiles/*.json 全部合法可解码且支持用户目录热加载")
    func repoAndUserProfileJSONValidation() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let profilesDir = root.appendingPathComponent("profiles", isDirectory: true)
        let loaded = MonitorProfileRegistry.loadProfiles(in: profilesDir)
        #expect(loaded.count >= 2)
        #expect(loaded.contains(where: { $0.id == "titan-army-p275mv-max" }))
        #expect(loaded.contains(where: { $0.id == "aoc-u27u2dp" }))

        // 验证自定义社区 JSON 文件可无编译加载并匹配
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("monitorlux-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let customJSON = """
        {
          "schema": 1,
          "id": "ktc-m27p20-pro",
          "displayName": "KTC M27P20 Pro",
          "badge": "MiniLED",
          "vendor": "KTC",
          "match": { "vendorIDs": [11875], "productIDs": [2720], "nameContains": ["M27P20"] },
          "ddc": { "protocol": "standard-mccs", "minGapMs": 60, "replyDelayMs": 40, "retryWaitMs": 150, "muteValue": 2, "unmuteValue": 1, "forbiddenWriteCodes": ["0xF0"], "plainOnlyCodes": [] },
          "presets": []
        }
        """
        try Data(customJSON.utf8).write(to: tmp.appendingPathComponent("ktc.json"))
        let customRegistry = MonitorProfileRegistry(extraDirectories: [tmp])
        let ktc = customRegistry.resolve(name: "M27P20 Pro", vendorID: 11875, productID: 2720, isBuiltIn: false)
        #expect(ktc.id == "ktc-m27p20-pro")
        // 预设留空时自动回退标准 3 档 P3 / sRGB / HDR
        #expect(ColorModePreset.presets(for: ktc).count == 3)
    }

    @Test("doctor 导出模板合法且可直接回读")
    func doctorExportTemplateRoundtrip() throws {
        let info = DisplayInfo(
            id: 42,
            name: "ASUS ProArt PA279CRV",
            vendorID: 1555,
            productID: 9999,
            isBuiltIn: false,
            quirkProfile: .genericExternal,
            supportsHDR: true,
            isHDREnabled: false,
            canUseNativeBrightness: true,
            currentNativeBrightness: nil,
            currentNits: nil,
            edrPotentialMax: 2.0,
            gammaScaleMax: 1.0,
            currentProfileChoice: .displayP3,
            currentProfileName: "Display P3"
        )
        let data = MonitorProfileRegistry.exportProfileTemplate(for: info)
        let decoded = try MonitorProfileRegistry.decodeProfile(from: data)
        #expect(decoded.id == "asus-proart-pa279crv")
        #expect(decoded.match.vendorIDs == [1555])
        #expect(decoded.match.productIDs == [9999])
    }

    @Test("危险寄存器安全护栏")
    func dangerousWriteGuards() {
        let registry = MonitorProfileRegistry()
        let titan = registry.resolve(name: "P275MV MAX", vendorID: 12547, productID: 0, isBuiltIn: false)
        let generic = MonitorQuirkProfile.genericExternal

        #expect(MonitorVCP.validateWrite(code: 0xF0, value: 1, profile: titan) != nil)
        #expect(MonitorVCP.validateWrite(code: 0x22, value: 0, profile: titan) != nil)
        #expect(MonitorVCP.validateWrite(code: 0xD6, value: 5, profile: generic) != nil)
        #expect(MonitorVCP.validateWrite(code: 0x10, value: 50, profile: generic) == nil)
        #expect(MonitorVCP.validateWrite(code: 0x22, value: 0x12, profile: titan) == nil)
    }

    @Test("笔记本最低亮度防黑屏余度与 SDR 暗室深度延伸曲线")
    func builtInBlackoutPreventionAndSDRDeepDimming() {
        // MacBook 内置屏防黑屏余度 (0.08 ≈ 2.84 nits，绝不黑屏)
        let minVal = BrightnessCurve.sliderToBuiltIn(0.0, preventBlackout: true)
        #expect(minVal >= 0.079 && minVal <= 0.085)
        #expect(BrightnessCurve.builtInToSlider(minVal, preventBlackout: true) == 0.0)
        #expect(BrightnessCurve.sliderToBuiltIn(1.0, preventBlackout: true) == 1.0)
        #expect(BrightnessCurve.sliderToBuiltIn(0.0, preventBlackout: false) == 0.0)

        // SDR 外接屏两段式无缝深度调暗（解决 AOC Nano IPS Black 硬件 0% 仍刺眼）
        let low = BrightnessCurve.sliderToSDRCombined(0.0, perceptual: true, deepDimming: true)
        #expect(low.hardwareDDC == 0)
        #expect(abs(Double(low.lutScale) - BrightnessCurve.sdrMinLUTScale) < 0.01)

        let split = BrightnessCurve.sliderToSDRCombined(BrightnessCurve.sdrHardwareSplit, perceptual: true, deepDimming: true)
        #expect(split.hardwareDDC == 0)
        #expect(abs(split.lutScale - 1.0) < 0.001)

        let high = BrightnessCurve.sliderToSDRCombined(1.0, perceptual: true, deepDimming: true)
        #expect(high.hardwareDDC == 100)
        #expect(high.lutScale == 1.0)

        // 暗室区和硬件区全段双向可逆
        for i in 0...20 {
            let s = Double(i) / 20.0
            let c = BrightnessCurve.sliderToSDRCombined(s, perceptual: true, deepDimming: true)
            let back = BrightnessCurve.sdrCombinedToSlider(hardwareDDC: c.hardwareDDC, lutScale: c.lutScale, perceptual: true, deepDimming: true)
            #expect(abs(back - s) < 0.03)
        }
    }

    @Test("HDR 与 SDR 滑块全程有效且超低暗室白点可逆")
    func hdrAndSdrCurves() {
        #expect(BrightnessCurve.sliderToNativeHDR(0.0) <= 0.025)
        for i in 0...10 {
            let s = Double(i) / 10.0
            let ds = BrightnessCurve.sliderToNativeHDR(s)
            let back = BrightnessCurve.nativeHDRToSlider(ds)
            #expect(abs(back - s) < 0.01)
        }
        #expect(BrightnessCurve.sliderToHardwareDDC(0.0, deepDimming: false) == 0)
        #expect(BrightnessCurve.sliderToHardwareDDC(1.0, deepDimming: false) == 100)
    }

    private final class StressRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _lastWritten = -1
        private var _callCount = 0

        func record(_ value: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            _lastWritten = value
            _callCount += 1
            return value == 99
        }

        func snapshot() -> (last: Int, count: Int) {
            lock.lock()
            defer { lock.unlock() }
            return (_lastWritten, _callCount)
        }
    }

    @Test("高频滑块并发拖动 CoalescedWorker 零死锁不闪退且收敛到最终值")
    func coalescedWorkerStressNoDeadlock() {
        let recorder = StressRecorder()
        let sem = DispatchSemaphore(value: 0)

        let worker = CoalescedWorker<Int, Int>(label: "test.stress.worker") { _, value in
            usleep(2_000)
            if recorder.record(value) { sem.signal() }
        }

        for v in 0...99 {
            worker.submit(key: 1, value: v)
        }

        let waitResult = sem.wait(timeout: .now() + 3.0)
        #expect(waitResult == .success)

        let snap = recorder.snapshot()
        #expect(snap.last == 99)
        #expect(snap.count < 50)
    }

    @Test("虚拟代理声卡听感增益曲线与外接屏音频匹配过滤")
    func virtualAudioGainAndDeviceMatching() {
        #expect(AudioProxyBridge.perceptualGain(forScalar: 0.0, muted: false) == 0.0)
        #expect(AudioProxyBridge.perceptualGain(forScalar: 0.5, muted: true) == 0.0)
        #expect(AudioProxyBridge.perceptualGain(forScalar: 1.0, muted: false) == 1.0)
        let mid = AudioProxyBridge.perceptualGain(forScalar: 0.5, muted: false)
        #expect(mid > 0.20 && mid < 0.30)

        let ext = DisplayInfo(
            id: 2,
            name: "P275MV MAX",
            vendorID: 12547,
            productID: 37090,
            isBuiltIn: false,
            quirkProfile: .genericExternal,
            supportsHDR: true,
            isHDREnabled: true,
            canUseNativeBrightness: true,
            currentNativeBrightness: 0.7,
            currentNits: 160,
            edrPotentialMax: 4.0,
            gammaScaleMax: 1.0,
            currentProfileChoice: .displayP3,
            currentProfileName: "Factory Default"
        )

        // 物理 DP 外接屏（无原生音量）应命中
        let dpMon = AudioOutputDeviceInfo(deviceID: 83, uid: "DP-1", name: "P275MV MAX", transportType: 0x64707274, nativeVolumeSettable: false)
        #expect(AudioOutputDetector.matchExternalDisplayID(for: dpMon, among: [ext]) == 2)

        // MonitorLux 虚拟声卡自身绝不重复匹配为物理外接屏（防死循环）
        let virtualDev = AudioOutputDeviceInfo(deviceID: 99, uid: AudioProxyBridge.virtualDeviceUID, name: "P275MV MAX (MonitorLux)", transportType: 0x76697274, nativeVolumeSettable: true)
        #expect(AudioOutputDetector.matchExternalDisplayID(for: virtualDev, among: [ext]) == nil)

        // 内置扬声器 / 蓝牙耳机绝不误拦截
        let builtIn = AudioOutputDeviceInfo(deviceID: 71, uid: "BuiltInSpeakerDevice", name: "MacBook Air扬声器", transportType: 0x626C746E, nativeVolumeSettable: true)
        #expect(AudioOutputDetector.matchExternalDisplayID(for: builtIn, among: [ext]) == nil)
    }
}
