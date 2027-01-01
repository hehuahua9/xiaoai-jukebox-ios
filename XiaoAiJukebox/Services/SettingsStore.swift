import Foundation
import Combine

/// 全局设置：默认音质（其余常量在界面里展示）。
@MainActor
final class SettingsStore: ObservableObject {
    static let qualities = ["128k", "320k", "flac", "flac24bit"]

    @Published var quality: String {
        didSet {
            UserDefaults.standard.set(quality, forKey: "settings.quality")
        }
    }

    init() {
        let stored = UserDefaults.standard.string(forKey: "settings.quality") ?? "320k"
        quality = SettingsStore.qualities.contains(stored) ? stored : "320k"
    }

    static func label(for quality: String) -> String {
        switch quality {
        case "128k": return "128k 标准"
        case "320k": return "320k 高品质"
        case "flac": return "FLAC 无损"
        case "flac24bit": return "FLAC 24bit"
        default: return quality
        }
    }

    static func hint(for quality: String) -> String {
        switch quality {
        case "128k": return "省流量，兼容性最好；失败会自动向下回退"
        case "320k": return "默认推荐；失败会回退 192k / 128k"
        case "flac": return "无损音质；失败会回退 320k / 192k / 128k"
        case "flac24bit": return "最高音质；失败会逐级回退"
        default: return ""
        }
    }
}
