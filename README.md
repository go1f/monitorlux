# LumaBar

专为 Apple Silicon macOS 打造的极简、仿原生外接显示器亮度与色彩控制菜单栏工具，针对 **Titan Army P275MV MAX（QD-MiniLED）** 与 **AOC U27U2DP Ultra（Nano IPS Black HDR400）** 深度特调。

## 亮点特性

- **极致克制的仿原生控制中心菜单**：去掉冗余的音量滑条、重复 HDR 开关与独立内置屏条，仅保留通栏纯白亮度滑块、3 档色彩分段与清晰的 `设置… (⌘,)` / `退出 LumaBar (⌘Q)`。
- **HDR 全程原生参考白点调暗**：直接调用 Apple Silicon 原生 `DisplayServices` / `IOMFBBrightnessLevel`，彻底解决外接屏 HDR 滑块后半截失灵、Gamma 压暗发灰及微信输入法选字框刺眼问题。
- **智能外接屏音量键接管 + macOS 27 顶部胶囊 HUD**：默认开启。通过 CoreAudio 实时判断音频输出——输出到外接屏时自动接管键盘 `F10 / F11 / F12` 走硬件 DDC 调音量并弹出原生风格顶部胶囊进度条（替代系统灰色死横线）；切回 AirPods 或 MacBook 扬声器时自动归还系统原生控制。
- **双屏默认同步 + 最低亮度硬余度防黑屏**：默认同步调节外接屏与 MacBook 亮度；最低亮度留出 10% 暗室可见余度，到底即停，绝不黑屏。
- **默认开机自动启动**：首次启动自动注册开机启动（优先原生 `SMAppService`，受签名限制时自动回退自明 LaunchAgent），可在设置中随时开关。
- **零自定义快捷键记忆负担**：只接管最自然的系统键盘亮度键（`F1 / F2`）与音量键（`F10 / F11 / F12`）。
- **双品牌专属驱动**：
  - **Titan Army P275MV MAX**：原生打通 Mstar `[99]` 双寄存器 DDC/CI 协议，一键切换「原彩 / sRGB / HDR」。
  - **AOC U27U2DP Ultra**：Nano IPS Black HDR400 标准 MCCS 驱动，一键切换「原彩 P3 / sRGB / HDR400」。

## 安装

前往 [GitHub Releases](https://github.com/go1f/lumabar/releases/latest) 下载 `LumaBar-v1.2.0-arm64.zip`，解压后将 `LumaBar.app` 拖入 `/Applications` 打开即可。

> 首次打开若遇到 macOS 未公证提示，可在「系统设置 → 隐私与安全性」点击「仍要打开」，或执行 `xattr -cr /Applications/LumaBar.app`。  
> 授予「辅助功能」权限后，即可彻底启用键盘亮度键硬防黑屏与外接屏音量键接管。

## 源码构建

```bash
./scripts/build-release.sh 1.1.0
open dist/LumaBar.app
```

## License

MIT
