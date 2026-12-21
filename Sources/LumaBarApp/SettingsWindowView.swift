import SwiftUI
import LumaCore

/// 独立「设置与高级调节」窗口：把低频专业参数与快捷键配置收拢于此，保持主菜单栏极简清爽
public struct SettingsWindowView: View {
    @ObservedObject var state: LumaState

    public var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $state.selectedSettingsTab) {
                Text("通用与同步").tag(0)
                Text("显示器高级调节").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 10)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if state.selectedSettingsTab == 0 {
                        generalTab
                    } else {
                        advancedDisplayTab
                    }
                }
                .padding(20)
            }
        }
        .frame(width: 500, height: 460)
    }

    // MARK: - Tab 0: 通用、防黑屏与快捷键

    private var generalTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("多屏同步与防黑屏保护") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("同步调节外接屏与 MacBook 内置屏亮度", isOn: $state.syncDisplays)
                    Text("开启后，即使不授予辅助功能权限，直接按笔记本键盘 F1 / F2 亮度键也会自动同步外接显示器亮度。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)

                    Divider()

                    Toggle("防止 MacBook 内置屏最低亮度黑屏（保留最低可见背光）", isOn: $state.preventBuiltInBlackout)
                    Toggle("SDR 物理背光采用暗光感知曲线（低亮度更细腻）", isOn: $state.usePerceptualSDRCurve)
                }
                .padding(8)
            }

            GroupBox("外接键盘快捷键（可选增强）") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Image(systemName: state.accessibilityGranted ? "checkmark.circle.fill" : "info.circle.fill")
                            .foregroundStyle(state.accessibilityGranted ? .green : .secondary)
                        Text(state.accessibilityGranted ? "辅助功能权限已开启，支持外接键盘快捷键" : "如需外接键盘快捷键（⌃⌥↑ / ⌃⌥↓ / ⌃⌥H），请授予辅助功能权限")
                            .font(.system(size: 12))
                        Spacer()
                        if !state.accessibilityGranted {
                            Button("前往授权") {
                                state.requestAccessibilityPermission()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }

                    Toggle("接管亮度媒体键与 ⌃⌥↑ / ⌃⌥↓ 调亮（加 ⇧ 精细微调，⌃⌥H 切换 HDR）", isOn: $state.interceptBrightnessKeys)
                    Toggle("接管音量媒体键控制外接屏扬声器", isOn: $state.interceptVolumeKeys)
                }
                .padding(8)
            }

            GroupBox("维护与兼容") {
                HStack(spacing: 10) {
                    Button("还原纯净 Gamma 曲线") {
                        state.restoreCleanGamma()
                    }
                    Button("刷新显示器连接") {
                        state.refreshDisplays(syncDDCIfStale: true)
                    }
                    if state.hasLegacyMonitorControl {
                        Button("退出旧版 MonitorControl") {
                            state.quitLegacyMonitorControlAndRestore()
                        }
                        .tint(.orange)
                    }
                    Spacer()
                }
                .padding(8)
            }
        }
    }

    // MARK: - Tab 1: 显示器高级调节（按需使用）

    private var advancedDisplayTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            if state.externalDisplays.isEmpty {
                Text("当前未连接外接显示器")
                    .foregroundStyle(.secondary)
            } else {
                if state.externalDisplays.count > 1 {
                    Picker("选择显示器", selection: $state.selectedAdvancedDisplayID) {
                        ForEach(state.externalDisplays) { d in
                            Text(d.info.friendlyName).tag(d.id)
                        }
                    }
                }

                if let disp = state.externalDisplays.first(where: { $0.id == state.selectedAdvancedDisplayID }) ?? state.externalDisplays.first {
                    GroupBox("\(disp.info.friendlyName) · \(disp.info.vendorProfile.displayTag)") {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text("系统色彩配置 (ICC)").foregroundStyle(.secondary)
                                Spacer()
                                Picker("", selection: Binding(
                                    get: { disp.info.currentProfileChoice },
                                    set: { state.setColorProfile($0, for: disp.id) }
                                )) {
                                    ForEach(ColorProfileChoice.allCases) { p in
                                        Text(p.displayName).tag(p)
                                    }
                                }
                                .labelsHidden()
                                .frame(width: 170)
                            }

                            HStack {
                                Text("视频输入源").foregroundStyle(.secondary)
                                Spacer()
                                Picker("", selection: Binding(
                                    get: { disp.inputSource },
                                    set: { state.setInputSource($0, for: disp.id) }
                                )) {
                                    ForEach(MonitorInputSource.allCases) { s in
                                        Text(s.displayName).tag(s)
                                    }
                                }
                                .labelsHidden()
                                .frame(width: 170)
                            }

                            HStack {
                                Text("硬件对比度").foregroundStyle(.secondary)
                                Slider(
                                    value: Binding(
                                        get: { Double(disp.hardwareContrast) },
                                        set: { state.setContrast(Int($0.rounded()), for: disp.id) }
                                    ),
                                    in: 0...100,
                                    step: 1
                                )
                                .disabled(disp.info.isHDREnabled)
                                Text("\(disp.hardwareContrast)")
                                    .font(.system(size: 12, design: .monospaced))
                                    .frame(width: 30, alignment: .trailing)
                            }

                            if disp.info.vendorProfile.usesTitan99Protocol {
                                Divider()
                                HStack {
                                    Text("硬件伽马曲线").foregroundStyle(.secondary)
                                    Spacer()
                                    Picker("", selection: Binding(
                                        get: { disp.titanGamma },
                                        set: { state.setTitanGamma($0, for: disp.id) }
                                    )) {
                                        ForEach(TitanGamma.allCases) { g in
                                            Text(g.displayName).tag(g)
                                        }
                                    }
                                    .labelsHidden()
                                    .frame(width: 170)
                                    .disabled(disp.info.isHDREnabled)
                                }

                                HStack {
                                    Text("泰坦 HDR 风格").foregroundStyle(.secondary)
                                    Spacer()
                                    Picker("", selection: Binding(
                                        get: { disp.titanHDRMode },
                                        set: { state.setTitanHDRMode($0, for: disp.id) }
                                    )) {
                                        ForEach(TitanHDRMode.allCases) { h in
                                            Text(h.displayName).tag(h)
                                        }
                                    }
                                    .labelsHidden()
                                    .frame(width: 170)
                                }
                            }

                            Divider()
                            HStack {
                                Text("当前状态")
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(statusSummary(disp))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(8)
                    }
                }
            }
        }
    }

    private func statusSummary(_ disp: ExternalDisplayState) -> String {
        var parts: [String] = []
        parts.append(disp.info.isHDREnabled ? "HDR 开启" : "SDR")
        if let nits = disp.nits, disp.info.isHDREnabled {
            parts.append(String(format: "%.0f nits", nits))
        }
        if !disp.firmwareVersion.isEmpty {
            parts.append("固件 v\(disp.firmwareVersion)")
        }
        parts.append(disp.info.hasResidualGammaDimming ? "存在残留 Gamma 压暗" : "Gamma 纯净")
        return parts.joined(separator: " · ")
    }
}
