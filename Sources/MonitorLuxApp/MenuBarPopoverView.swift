import SwiftUI
import MonitorLuxCore

/// 极致精简、高呼吸感的仿 macOS 控制中心菜单栏弹窗（自动适配中英文）
public struct MenuBarPopoverView: View {
    @ObservedObject var state: MonitorLuxState
    let onOpenSettings: () -> Void
    let onQuit: () -> Void

    public var body: some View {
        VStack(spacing: 10) {
            if state.hasConflictingController {
                conflictBanner
            } else if state.hasResidualGamma {
                residualGammaBanner
            }

            if !state.externalDisplays.isEmpty {
                ForEach(state.externalDisplays) { disp in
                    externalDisplayCard(disp)
                }
                if let audioDisp = state.activeAudioExternalDisplay {
                    externalAudioCard(audioDisp)
                }
            } else if state.builtInDisplay != nil {
                builtInFallbackCard
            } else {
                Text(L10n.t("No displays detected", "未检测到显示器"))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 16)
            }

            if state.shouldSuggestAudioDriverInstall {
                audioDriverTipRow
            }

            Divider()
                .padding(.vertical, 2)

            VStack(spacing: 2) {
                NativeMenuActionRow(title: L10n.t("Settings…", "设置…"), shortcut: "⌘,", icon: "gearshape") {
                    onOpenSettings()
                }
                NativeMenuActionRow(title: L10n.t("Quit MonitorLux", "退出 MonitorLux"), shortcut: "⌘Q", icon: "power") {
                    onQuit()
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 8)
        .frame(width: 296)
    }

    private func externalDisplayCard(_ disp: ExternalDisplayState) -> some View {
        let zh = L10n.preferChinese
        return VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(disp.info.friendlyName(preferChinese: zh))
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(brightnessReadout(disp))
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }

            NativeControlCenterSlider(
                value: Binding(
                    get: { disp.sliderBrightness },
                    set: { state.setExternalBrightness(displayID: disp.id, slider: $0) }
                ),
                icon: disp.sliderBrightness <= 0.01 ? "sun.min.fill" : "sun.max.fill"
            )

            let presets = ColorModePreset.presets(for: disp.info.quirkProfile)
            Picker("", selection: Binding(
                get: { disp.activePresetID },
                set: { newID in
                    if let target = presets.first(where: { $0.id == newID }) {
                        state.applyPreset(target, for: disp.id)
                    }
                }
            )) {
                ForEach(presets) { p in
                    Text(p.localizedShortTitle(preferChinese: zh)).tag(p.id)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.regular)
            .disabled(disp.isSwitchingMode)
        }
        .padding(12)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    private func externalAudioCard(_ disp: ExternalDisplayState) -> some View {
        let volInt = Int(disp.volume.rounded())
        let iconName: String = {
            if disp.muted || volInt <= 0 { return "speaker.slash.fill" }
            if volInt < 34 { return "speaker.wave.1.fill" }
            if volInt < 67 { return "speaker.wave.2.fill" }
            return "speaker.wave.3.fill"
        }()

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(L10n.t("Sound", "声音"))
                    .font(.system(size: 13, weight: .semibold))
                Text(state.activeExternalAudioName ?? disp.info.name)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 6)
                SoundMuteReadoutButton(
                    volumePercent: volInt,
                    muted: disp.muted
                ) {
                    state.toggleExternalMute(for: disp.id, showHUD: false)
                }
            }

            NativeControlCenterSlider(
                value: Binding(
                    get: { disp.volume / 100.0 },
                    set: { newRatio in
                        let pct = Int((max(0.0, min(1.0, newRatio)) * 100.0).rounded())
                        state.setExternalVolume(displayID: disp.id, percent: pct, showHUD: false)
                    }
                ),
                icon: iconName,
                dimmed: disp.muted
            )
        }
        .padding(12)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    private func brightnessReadout(_ disp: ExternalDisplayState) -> String {
        if disp.pipelineMode == .nativeHDRReference, let nits = disp.nits {
            return String(format: "%.0f nits", nits)
        }
        return "\(Int((disp.sliderBrightness * 100).rounded()))%"
    }

    private var builtInFallbackCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .firstTextBaseline) {
                Text(L10n.t("Built-in Display", "MacBook 内置屏"))
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("\(Int((state.builtInSlider * 100).rounded()))%")
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }

            NativeControlCenterSlider(
                value: Binding(
                    get: { state.builtInSlider },
                    set: { state.setBuiltInBrightness(slider: $0) }
                ),
                icon: state.builtInSlider <= 0.01 ? "sun.min.fill" : "sun.max.fill"
            )
        }
        .padding(12)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    private var audioDriverTipRow: some View {
        let isUpdate = state.virtualAudioStatus.needsDriverUpdate
        return HStack(alignment: .center, spacing: 8) {
            Image(systemName: isUpdate ? "arrow.triangle.2.circlepath.circle.fill" : "speaker.wave.2.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(isUpdate ? Color.orange : Color.accentColor)
            VStack(alignment: .leading, spacing: 1.5) {
                Text(
                    isUpdate
                        ? L10n.t("Update native audio driver", "有新版原生音频驱动可更新")
                        : L10n.t("Unlock native volume HUD & keys", "解锁系统音量胶囊与 F10–F12")
                )
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                Text(
                    isUpdate
                        ? L10n.t("Better fidelity & lower idle power", "进一步优化音质与待机功耗")
                        : L10n.t("Lightweight audio driver · No Accessibility needed", "轻量音频驱动 · 无需高危系统权限")
                )
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button(
                state.isInstallingAudioDriver
                    ? (isUpdate ? L10n.t("Updating…", "更新中…") : L10n.t("Installing…", "安装中…"))
                    : (isUpdate ? L10n.t("Update", "更新") : L10n.t("Enable", "启用"))
            ) {
                state.installAudioDriver()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(state.isInstallingAudioDriver)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private var conflictBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.orange)
                .font(.system(size: 12.5))
            Text(L10n.t("Another display tool is running", "检测到旧版控屏软件在运行"))
                .font(.system(size: 11.5))
                .lineLimit(1)
            Spacer()
            Button(L10n.t("Quit & Reset", "退出并还原")) {
                state.quitConflictingControllerAndRestore()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private var residualGammaBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "wand.and.stars")
                .foregroundStyle(.secondary)
                .font(.system(size: 12))
            Text(L10n.t("Residual gamma dimming found", "检测到残留软件压暗曲线"))
                .font(.system(size: 11.5))
            Spacer()
            Button(L10n.t("Reset", "还原")) {
                state.restoreCleanGamma()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}

public struct NativeControlCenterSlider: View {
    @Binding var value: Double
    let icon: String
    var dimmed: Bool = false

    public var body: some View {
        let height: CGFloat = 24
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let clamped = max(0, min(1, value))
            let knob = height - 2
            let fillW = max(height, w * clamped)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.12))
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )

                Capsule()
                    .fill(dimmed ? Color.white.opacity(0.36) : Color.white.opacity(0.94))
                    .frame(width: fillW)

                Circle()
                    .fill(dimmed ? Color.white.opacity(0.75) : Color.white)
                    .shadow(color: Color.black.opacity(0.18), radius: 1.5, y: 0.5)
                    .frame(width: knob, height: knob)
                    .offset(x: max(1, min(w - knob - 1, fillW - knob - 1)))

                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(dimmed ? Color.black.opacity(0.42) : Color.black.opacity(0.52))
                    .frame(width: height, height: height)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        let ratio = max(0, min(1, drag.location.x / w))
                        value = ratio
                    }
            )
        }
        .frame(height: height)
    }
}

private struct SoundMuteReadoutButton: View {
    let volumePercent: Int
    let muted: Bool
    let action: () -> Void

    @ObservedObject private var hoverModel = HoverFlag()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                if muted {
                    Image(systemName: "speaker.slash.fill")
                        .font(.system(size: 10))
                }
                Text(muted ? L10n.t("Muted", "静音") : "\(volumePercent)%")
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
            }
            .foregroundStyle(muted ? .orange : (hoverModel.isHovered ? .primary : .secondary))
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(
                hoverModel.isHovered ? Color.primary.opacity(0.09) : Color.clear,
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .padding(.trailing, -5)
            .lineLimit(1)
            .fixedSize()
        }
        .buttonStyle(.plain)
        .help(muted ? L10n.t("Click to unmute", "点击取消静音") : L10n.t("Click to mute", "点击静音"))
        .onHover { hoverModel.isHovered = $0 }
    }
}

private struct NativeMenuActionRow: View {
    let title: String
    let shortcut: String
    let icon: String
    let action: () -> Void

    @ObservedObject private var hoverModel = HoverFlag()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12))
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 13))
                Spacer()
                Text(shortcut)
                    .font(.system(size: 11.5))
                    .foregroundStyle(hoverModel.isHovered ? Color.white.opacity(0.85) : .secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
            .foregroundStyle(hoverModel.isHovered ? .white : .primary)
            .background(
                hoverModel.isHovered ? Color.accentColor : Color.clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hoverModel.isHovered = $0 }
    }
}

private final class HoverFlag: ObservableObject {
    @Published var isHovered: Bool = false
}
