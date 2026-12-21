import SwiftUI
import LumaCore

/// 原生 macOS 系统设置风格（Form .grouped）窗口：零孤字折行、零多余快捷键
public struct SettingsWindowView: View {
    @ObservedObject var state: LumaState

    public var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $state.selectedSettingsTab) {
                Text("通用").tag(0)
                Text("高级").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 180)
            .padding(.top, 12)
            .padding(.bottom, 10)

            Divider()

            if state.selectedSettingsTab == 0 {
                generalForm
            } else {
                advancedForm
            }
        }
        .frame(width: 470, height: 420)
    }

    // MARK: - 通用设置（原生系统设置分组表单）

    private var generalForm: some View {
        Form {
            Section("亮度与防黑屏") {
                Toggle("开机自动启动 LumaBar", isOn: Binding(
                    get: { state.launchAtLogin },
                    set: { state.setLaunchAtLogin($0) }
                ))
                Toggle("同步外接屏与 MacBook 亮度", isOn: $state.syncDisplays)
                Toggle("最低亮度保留可见余度，防止黑屏", isOn: $state.preventBuiltInBlackout)
            }

            Section {
                HStack {
                    Label(
                        state.accessibilityGranted ? "辅助功能权限已开启" : "需要辅助功能权限",
                        systemImage: state.accessibilityGranted ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
                    )
                    .foregroundStyle(state.accessibilityGranted ? .green : .orange)
                    Spacer()
                    if !state.accessibilityGranted {
                        Button("前往授权") {
                            state.requestAccessibilityPermission()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }

                Toggle("接管键盘亮度键（F1 / F2）", isOn: $state.interceptBrightnessKeys)
                Toggle("外接屏播音时自动接管音量键（F10 / F11 / F12）", isOn: $state.interceptVolumeKeys)
            } header: {
                Text("键盘接管")
            } footer: {
                Text("仅在音频输出到外接显示器时接管音量键，切回 MacBook 扬声器或耳机后自动归还系统原生控制。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Section("维护") {
                HStack(spacing: 10) {
                    Button("还原纯净色彩曲线") {
                        state.restoreCleanGamma()
                    }
                    Button("刷新显示器") {
                        state.refreshDisplays(syncDDCIfStale: true)
                    }
                    if state.hasLegacyMonitorControl {
                        Button("退出旧版控屏软件") {
                            state.quitLegacyMonitorControlAndRestore()
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - 高级显示调节

    private var advancedForm: some View {
        Form {
            if state.externalDisplays.isEmpty {
                Section {
                    Text("当前未连接外接显示器")
                        .foregroundStyle(.secondary)
                }
            } else {
                if state.externalDisplays.count > 1 {
                    Section {
                        Picker("目标显示器", selection: $state.selectedAdvancedDisplayID) {
                            ForEach(state.externalDisplays) { d in
                                Text(d.info.friendlyName).tag(d.id)
                            }
                        }
                    }
                }

                if let disp = state.externalDisplays.first(where: { $0.id == state.selectedAdvancedDisplayID }) ?? state.externalDisplays.first {
                    Section("\(disp.info.friendlyName) · \(disp.info.vendorProfile.displayTag)") {
                        Picker("系统色彩配置", selection: Binding(
                            get: { disp.info.currentProfileChoice },
                            set: { state.setColorProfile($0, for: disp.id) }
                        )) {
                            ForEach(ColorProfileChoice.allCases) { p in
                                Text(p.displayName).tag(p)
                            }
                        }

                        Picker("视频输入源", selection: Binding(
                            get: { disp.inputSource },
                            set: { state.setInputSource($0, for: disp.id) }
                        )) {
                            ForEach(MonitorInputSource.allCases) { s in
                                Text(s.displayName).tag(s)
                            }
                        }

                        LabeledContent("硬件对比度") {
                            HStack(spacing: 8) {
                                Slider(
                                    value: Binding(
                                        get: { Double(disp.hardwareContrast) },
                                        set: { state.setContrast(Int($0.rounded()), for: disp.id) }
                                    ),
                                    in: 0...100,
                                    step: 1
                                )
                                .frame(width: 150)
                                .disabled(disp.info.isHDREnabled)
                                Text("\(disp.hardwareContrast)")
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 28, alignment: .trailing)
                            }
                        }

                        if disp.info.vendorProfile.usesTitan99Protocol {
                            Picker("硬件伽马曲线", selection: Binding(
                                get: { disp.titanGamma },
                                set: { state.setTitanGamma($0, for: disp.id) }
                            )) {
                                ForEach(TitanGamma.allCases) { g in
                                    Text(g.displayName).tag(g)
                                }
                            }
                            .disabled(disp.info.isHDREnabled)

                            Picker("泰坦 HDR 风格", selection: Binding(
                                get: { disp.titanHDRMode },
                                set: { state.setTitanHDRMode($0, for: disp.id) }
                            )) {
                                ForEach(TitanHDRMode.allCases) { h in
                                    Text(h.displayName).tag(h)
                                }
                            }
                        }
                    }

                    Section("遥测状态") {
                        LabeledContent("显示模式") {
                            Text(disp.info.isHDREnabled ? "HDR" : "SDR")
                                .foregroundStyle(.secondary)
                        }
                        if let audio = state.activeExternalAudioName {
                            LabeledContent("外接屏音频接管") {
                                Text("\(audio)（已激活）")
                                    .foregroundStyle(.green)
                            }
                        }
                        if !disp.firmwareVersion.isEmpty {
                            LabeledContent("显示器固件") {
                                Text("v\(disp.firmwareVersion)")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        LabeledContent("色彩曲线状态") {
                            Text(disp.info.hasResidualGammaDimming ? "存在残留软件压暗" : "纯净 1:1")
                                .foregroundStyle(disp.info.hasResidualGammaDimming ? .orange : .secondary)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
