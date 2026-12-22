import Foundation

/// 轻量零依赖中英双语本地化（自动跟随 macOS 系统语言；支持 MONITORLUX_LANG=en|zh 强制切换用于截图与测试）
public enum L10n {
    public static var preferChinese: Bool {
        if let forced = ProcessInfo.processInfo.environment["MONITORLUX_LANG"]?.lowercased() {
            if forced.hasPrefix("en") { return false }
            if forced.hasPrefix("zh") { return true }
        }
        return Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true
    }

    public static func t(_ en: String, _ zh: String) -> String {
        preferChinese ? zh : en
    }
}
