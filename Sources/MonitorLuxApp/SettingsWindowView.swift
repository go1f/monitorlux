import SwiftUI
import MonitorLuxCore

/// 原生 macOS 系统设置风格窗口（自动适配英文 / 简体中文）
public struct SettingsWindowView: View {
    @ObservedObject var state: MonitorLuxState

    public var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $state.selectedSettingsTab) {
                Text(L10n.t("General", "通用")).tag(0)
                Text(L10n.t("Displays", "显示器")).tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 196)
            .padding(.top, 12)
            .padding(.bottom, 10)
            .frame(maxWidth: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            if state.selectedSettingsTab == 0 {
                generalForm
            } else {
                advancedForm
            }
        }
        .frame(width: 490, height: 552)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var generalForm: some View {
        Form {
            Section(L10n.t("Brightness & Safety", "亮度与防黑屏")) {
                Toggle(L10n.t("Launch MonitorLux at login", "开机自动启动 MonitorLux"), isOn: Binding(
                    get: { state.launchAtLogin },
                    set: { state.setLaunchAtLogin($0) }
                ))
                Toggle(L10n.t("Sync external & MacBook brightness", "同步外接屏与 MacBook 亮度"), isOn: $state.syncDisplays)
                Toggle(L10n.t("Keep minimum visible floor (no blackout)", "最低亮度保留可见余度，防止黑屏"), isOn: $state.preventBuiltInBlackout)
            }

            Section {
                HStack {
                    Label(
                        state.accessibilityGranted
                            ? L10n.t("Accessibility permission granted", "辅助功能权限已开启")
                            : L10n.t("Accessibility permission required", "需要辅助功能权限"),
                        systemImage: state.accessibilityGranted ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
                    )
                    .foregroundStyle(state.accessibilityGranted ? .green : .orange)
                    Spacer()
                    if !state.accessibilityGranted {
                        Button(L10n.t("Grant Access", "前往授权")) {
                            state.requestAccessibilityPermission()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }

                Toggle(L10n.t("Control brightness keys (F1 / F2)", "接管键盘亮度键（F1 / F2）"), isOn: $state.interceptBrightnessKeys)
                Toggle(L10n.t("Smart external audio keys (F10 / F11 / F12)", "外接屏播音时自动接管音量键（F10 / F11 / F12）"), isOn: $state.interceptVolumeKeys)
            } header: {
                Text(L10n.t("Media Keys", "键盘接管"))
            } footer: {
                Text(L10n.t(
                    "Only intercepts volume keys when audio routes to an external display without native volume. Automatically yields back to AirPods or built-in speakers. After updating an ad-hoc build, toggle MonitorLux off and back on in Privacy & Security → Accessibility.",
                    "仅在音频输出到外接显示器时接管音量键，切回 MacBook 扬声器或耳机后自动归还系统原生控制。覆盖升级版本后若系统设置中已勾选，请先关闭再重新开启 MonitorLux 开关，约 1.5 秒内自动生效。"
                ))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section(L10n.t("Maintenance", "维护")) {
                HStack(spacing: 10) {
                    Button(L10n.t("Reset Gamma to 1:1", "还原纯净色彩曲线")) {
                        state.restoreCleanGamma()
                    }
                    Button(L10n.t("Refresh Displays", "刷新显示器")) {
                        state.refreshDisplays(syncDDCIfStale: true)
                    }
                    if state.hasConflictingController {
                        Button(L10n.t("Quit Conflicting Tool", "退出旧版控屏软件")) {
                            state.quitConflictingControllerAndRestore()
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var advancedForm: some View {
        let zh = L10n.preferChinese
        return Form {
            if state.externalDisplays.isEmpty {
                Section {
                    Text(L10n.t("No external display connected", "当前未连接外接显示器"))
                        .foregroundStyle(.secondary)
                }
            } else {
                if state.externalDisplays.count > 1 {
                    Section {
                        Picker(L10n.t("Target Display", "目标显示器"), selection: $state.selectedAdvancedDisplayID) {
                            ForEach(state.externalDisplays) { d in
                                Text(d.info.friendlyName(preferChinese: zh)).tag(d.id)
                            }
                        }
                    }
                }

                if let disp = state.externalDisplays.first(where: { $0.id == state.selectedAdvancedDisplayID }) ?? state.externalDisplays.first {
                    Section("\(disp.info.friendlyName(preferChinese: zh)) · \(disp.info.quirkProfile.localizedBadge(preferChinese: zh))") {
                        Picker(L10n.t("ColorSync Profile", "系统色彩配置"), selection: Binding(
                            get: { disp.info.currentProfileChoice },
                            set: { state.setColorProfile($0, for: disp.id) }
                        )) {
                            ForEach(ColorProfileChoice.allCases) { p in
                                Text(p.localizedName(preferChinese: zh)).tag(p)
                            }
                        }

                        Picker(L10n.t("Input Source (KVM)", "视频输入源"), selection: Binding(
                            get: { disp.inputSource },
                            set: { state.setInputSource($0, for: disp.id) }
                        )) {
                            ForEach(MonitorInputSource.allCases) { s in
                                Text(s.localizedName(preferChinese: zh)).tag(s)
                            }
                        }

                        LabeledContent(L10n.t("Hardware Volume", "硬件音量")) {
                            HStack(spacing: 8) {
                                Button {
                                    state.toggleExternalMute(for: disp.id, showHUD: false)
                                } label: {
                                    Image(systemName: disp.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                        .font(.system(size: 12))
                                        .foregroundStyle(disp.muted ? .orange : .secondary)
                                        .frame(width: 18)
                                }
                                .buttonStyle(.plain)
                                .help(disp.muted ? L10n.t("Unmute", "取消静音") : L10n.t("Mute", "静音"))

                                Slider(
                                    value: Binding(
                                        get: { disp.volume },
                                        set: { state.setExternalVolume(displayID: disp.id, percent: Int($0.rounded()), showHUD: false) }
                                    ),
                                    in: 0...100,
                                    step: 1
                                )
                                .frame(width: 126)

                                Text(disp.muted ? L10n.t("Muted", "静音") : "\(Int(disp.volume.rounded()))%")
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(disp.muted ? .orange : .secondary)
                                    .frame(width: 38, alignment: .trailing)
                            }
                        }

                        LabeledContent(L10n.t("Hardware Contrast", "硬件对比度")) {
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

                        if disp.info.quirkProfile.usesMstar99Protocol {
                            Picker(L10n.t("Hardware Gamma", "硬件伽马曲线"), selection: Binding(
                                get: { disp.mstarGamma },
                                set: { state.setMstarGamma($0, for: disp.id) }
                            )) {
                                ForEach(MstarGamma.allCases) { g in
                                    Text(g.localizedName(preferChinese: zh)).tag(g)
                                }
                            }
                            .disabled(disp.info.isHDREnabled)

                            Picker(L10n.t("MiniLED HDR Style", "HDR 风格"), selection: Binding(
                                get: { disp.mstarHDRMode },
                                set: { state.setMstarHDRMode($0, for: disp.id) }
                            )) {
                                ForEach(MstarHDRMode.allCases) { h in
                                    Text(h.localizedName(preferChinese: zh)).tag(h)
                                }
                            }
                        }
                    }

                    Section(L10n.t("Diagnostics", "遥测状态")) {
                        LabeledContent(L10n.t("Profile ID", "硬件配置档")) {
                            Text(disp.info.quirkProfile.id)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        LabeledContent(L10n.t("Display Mode", "显示模式")) {
                            Text(disp.info.isHDREnabled ? "HDR" : "SDR")
                                .foregroundStyle(.secondary)
                        }
                        if let audio = state.activeExternalAudioName {
                            LabeledContent(L10n.t("External Audio Takeover", "外接屏音频接管")) {
                                Text(L10n.t("\(audio) (Active)", "\(audio)（已激活）"))
                                    .foregroundStyle(.green)
                            }
                        }
                        if !disp.firmwareVersion.isEmpty {
                            LabeledContent(L10n.t("Monitor Firmware", "显示器固件")) {
                                Text("v\(disp.firmwareVersion)")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        LabeledContent(L10n.t("Gamma Table", "色彩曲线状态")) {
                            let isOwnDeepDim = !disp.info.isHDREnabled
                                && disp.sliderBrightness < BrightnessCurve.sdrHardwareSplit
                                && disp.info.hasResidualGammaDimming
                            if isOwnDeepDim {
                                Text(L10n.t(
                                    "Deep-dim LUT (\(Int((disp.info.gammaScaleMax * 100).rounded()))%)",
                                    "暗室扩展 (\(Int((disp.info.gammaScaleMax * 100).rounded()))%)"
                                ))
                                .foregroundStyle(.secondary)
                            } else {
                                Text(disp.info.hasResidualGammaDimming
                                    ? L10n.t("Residual dimming detected", "存在残留软件压暗")
                                    : L10n.t("Clean 1:1", "纯净 1:1"))
                                    .foregroundStyle(disp.info.hasResidualGammaDimming ? .orange : .secondary)
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
