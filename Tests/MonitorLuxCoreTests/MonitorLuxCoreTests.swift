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

    @Test("笔记本与外接屏最低亮度防黑屏余度保护")
    func builtInBlackoutPrevention() {
        let minVal = BrightnessCurve.sliderToBuiltIn(0.0, preventBlackout: true)
        #expect(minVal >= 0.099)
        #expect(BrightnessCurve.builtInToSlider(minVal, preventBlackout: true) == 0.0)
        #expect(BrightnessCurve.sliderToBuiltIn(1.0, preventBlackout: true) == 1.0)
        #expect(BrightnessCurve.sliderToBuiltIn(0.0, preventBlackout: false) == 0.0)
        #expect(BrightnessCurve.sliderToHardwareDDC(0.0, preventBlackout: true) == 5)
        #expect(BrightnessCurve.sliderToHardwareDDC(1.0, preventBlackout: true) == 100)
    }

    @Test("HDR 与 SDR 滑块全程有效且双向可逆")
    func hdrAndSdrCurves() {
        for i in 0...10 {
            let s = Double(i) / 10.0
            let ds = BrightnessCurve.sliderToNativeHDR(s)
            let back = BrightnessCurve.nativeHDRToSlider(ds)
            #expect(abs(back - s) < 0.01)
        }
        #expect(BrightnessCurve.sliderToHardwareDDC(0.0, preventBlackout: false) == 0)
        #expect(BrightnessCurve.sliderToHardwareDDC(1.0, preventBlackout: false) == 100)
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
}
