# LumaBar

专为 Apple Silicon macOS 打造的极简、仿原生外接显示器亮度与色彩控制菜单栏工具，针对 **Titan Army P275MV MAX（QD-MiniLED）** 与 **AOC U27U2DP Ultra（Nano IPS Black HDR400）** 深度特调。

## 为什么做 LumaBar？

原版 MonitorControl 在外接 HDR 显示器与广色域屏幕上存在几个明显痛点：
- **HDR 下滑块后半截失灵**：外接屏开 HDR 后硬件锁死 DDC 背光，原版软件把后半截滑块发给无效的 DDC，拉到一半就已最亮。
- **HDR 软件压暗发灰、微信输入法选字框刺眼**：暴力缩放 Gamma LUT 会扭曲 PQ 灰阶，而输入法候选窗/光标不受其约束，显得异常突兀。
- **SDR 下颜色错配**：广色域显示器若不同步切换硬件色彩模式、分区控光与 macOS ColorSync ICC，容易过饱和或双重缩限发灰。
- **笔记本同步易黑屏**：拉到最低亮度时 MacBook 屏幕会彻底熄灭变黑。

## 核心特性

- **仿 macOS 控制中心极简美学**：纯白圆润滑块、清晰分段模式选择、去除繁杂专业参数与转圈提示，底部提供一目了然的「退出 LumaBar」。
- **HDR 全程原生参考白点调暗**：在 Apple Silicon 上直接通过 `DisplayServices` / `IOMFBBrightnessLevel` 调节真实参考白点（实时显示 nits），不破坏 Gamma 曲线，输入法选字框与全屏窗口均匀变暗，同时保留完整 HDR 高光。
- **泰坦军团 P275MV MAX 专属私有协议**：原生打通 Mstar `[99]` 双寄存器 DDC/CI，一键在「日常原彩（MacView + Display P3 + 关分区光晕）」「精准 sRGB（ΔE≈0.85）」「HDR」之间无感切换，并在切换信号握手前后浮现柔和过渡提示。
- **AOC U27U2DP Ultra（Nano IPS Black HDR400）专属支持**：多屏 `IOAVService` 精确配对，支持「原彩 P3」「精准 sRGB」「HDR400」一键联动与标准 MCCS 硬件背光/音量控制。
- **免权限双屏亮度同步 + 防黑屏护栏**：开启「同步」后，即使不授予辅助功能权限，直接按 MacBook 键盘 F1 / F2 即可自动联动所有外接屏；笔记本最低亮度自动保留最低一格可见背光，绝不黑屏。

## 安装与运行

前往 [GitHub Releases](https://github.com/go1f/lumabar/releases/latest) 下载 `LumaBar-v1.0.0-arm64.zip`，解压后将 `LumaBar.app` 拖入 `/Applications` 打开即可。

或从源码构建（需要 macOS 14+ 与 Apple Silicon）：

```bash
chmod +x scripts/build-release.sh
./scripts/build-release.sh 1.0.0
open dist/LumaBar.app
```

> 首次打开若遇到 macOS 未公证提示，可在「系统设置 → 隐私与安全性」点击「仍要打开」，或执行 `xattr -cr /Applications/LumaBar.app`。

## 命令行工具 `luma-cli`

```bash
./dist/luma-cli status              # 查看所有在线显示器、驱动档、HDR/尼特、ICC 与 Gamma 状态
./dist/luma-cli brightness 55       # 调节外接屏亮度（HDR 原生白点 / SDR 物理背光）
./dist/luma-cli preset titan-mac    # 泰坦 P275MV MAX 一键切日常原彩
./dist/luma-cli preset aoc-p3       # AOC U27U2DP Ultra 一键切原彩 P3
./dist/luma-cli restore-gamma       # 清除残留软件 Gamma 压暗
```

## 快捷键

- **免权限即可用**：开启「同步」后，直接按 MacBook 键盘 **F1 / F2** 自动同步所有外接屏亮度。
- **外接键盘增强**（在「设置 → 前往授权」开启辅助功能权限后生效）：
  - 媒体亮度键 / `⌃⌥↑` / `⌃⌥↓`：调节亮度（按住 `⇧` 进行 1/4 格精细微调）
  - `⌃⌥H`：一键切换主外接屏 HDR

## License

MIT
