import Foundation

/// 与 LX 桌面版 musicInfo 字段对齐的歌曲信息。
struct MusicInfo: Codable, Identifiable, Hashable {
    var name: String
    var singer: String
    var source: String
    var songmid: String
    var albumName: String?
    var albumId: String?
    var interval: String?
    var img: String?
    var types: [MusicType]
    var hash: String?
    var strMediaMid: String?
    var copyrightId: String?

    struct MusicType: Codable, Hashable {
        var type: String
        var size: Int?
    }

    var id: String { "\(source)-\(songmid)" }

    /// 由 interval（mm:ss）换算的秒数，供界面显示与 DLNA 时长使用。
    var durationSeconds: TimeInterval {
        guard let interval else { return 0 }
        let parts = interval.split(separator: ":").map { Double($0) ?? 0 }
        if parts.count == 2 { return parts[0] * 60 + parts[1] }
        if parts.count == 3 { return parts[0] * 3600 + parts[1] * 60 + parts[2] }
        return 0
    }

    var durationText: String {
        let total = Int(durationSeconds.rounded())
        guard total > 0 else { return "--:--" }
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

enum SearchPlatform: String, CaseIterable, Identifiable {
    case wy
    case kw
    case tx
    case kg

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .wy: return "网易云"
        case .kw: return "酷我"
        case .tx: return "QQ音乐"
        case .kg: return "酷狗"
        }
    }
}

enum PlatformNames {
    static let all: [String: String] = [
        "wy": "网易云",
        "kw": "酷我",
        "tx": "QQ音乐",
        "kg": "酷狗",
        "mg": "咪咕",
        "qs": "全音",
        "qsvip": "全音VIP",
    ]

    static func name(_ code: String) -> String {
        all[code] ?? code
    }
}

struct SourceMeta: Codable, Hashable {
    var name: String = "未命名音源"
    var description: String = ""
    var version: String = ""
    var author: String = ""
    var homepage: String = ""

    enum CodingKeys: String, CodingKey {
        case name, description, version, author, homepage
    }

    init(name: String = "未命名音源", description: String = "", version: String = "",
         author: String = "", homepage: String = "") {
        self.name = name
        self.description = description
        self.version = version
        self.author = author
        self.homepage = homepage
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = (try? container.decode(String.self, forKey: .name)) ?? "未命名音源"
        description = (try? container.decode(String.self, forKey: .description)) ?? ""
        version = (try? container.decode(String.self, forKey: .version)) ?? ""
        author = (try? container.decode(String.self, forKey: .author)) ?? ""
        homepage = (try? container.decode(String.self, forKey: .homepage)) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(description, forKey: .description)
        try container.encode(version, forKey: .version)
        try container.encode(author, forKey: .author)
        try container.encode(homepage, forKey: .homepage)
    }
}

struct SourceCapability: Codable, Hashable {
    var name: String
    var actions: [String]
    var qualitys: [String]
}

struct UserFacingError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}
