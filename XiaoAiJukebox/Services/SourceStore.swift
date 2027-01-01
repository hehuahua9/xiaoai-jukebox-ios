import Foundation
import Combine

/// 音源条目：磁盘上的一个 .js 文件 + 加载后的能力快照。
struct SourceItem: Identifiable {
    let id: String
    let fileName: String
    let meta: SourceMeta
    let capabilities: [String: SourceCapability]
    let enabled: Bool
    let loadError: String?
    let isSample: Bool
    let fileURL: URL

    var subtitleText: String {
        var parts: [String] = []
        if !meta.version.isEmpty { parts.append("v\(meta.version)") }
        if !meta.author.isEmpty { parts.append(meta.author) }
        return parts.joined(separator: " · ")
    }

    var capabilitySummary: String {
        if capabilities.isEmpty { return "未声明支持的平台" }
        let order = ["wy", "kw", "tx", "kg", "mg", "qs", "qsvip"]
        let keys = capabilities.keys.sorted { a, b in
            let ia = order.firstIndex(of: a) ?? order.count
            let ib = order.firstIndex(of: b) ?? order.count
            if ia != ib { return ia < ib }
            return a < b
        }
        return keys.map { key in
            let cap = capabilities[key]
            let qualities = (cap?.qualitys ?? []).joined(separator: "/")
            return "\(PlatformNames.name(key))" + (qualities.isEmpty ? "" : "(\(qualities))")
        }.joined(separator: " · ")
    }
}

/// 音源管理：存 Documents/sources/，可启用/停用/删除，按启用顺序解析直链。
@MainActor
final class SourceStore: ObservableObject {
    @Published private(set) var items: [SourceItem] = []
    @Published var lastImportMessage: String?

    private let defaults = UserDefaults.standard
    private var runtimes: [String: LXSourceRuntime] = [:]
    private var hasLoaded = false

    let sourcesDirectory: URL

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        sourcesDirectory = docs.appendingPathComponent("sources", isDirectory: true)
    }

    // MARK: - 加载

    func loadAll() async {
        guard !hasLoaded else { return }
        hasLoaded = true
        let fm = FileManager.default
        try? fm.createDirectory(at: sourcesDirectory, withIntermediateDirectories: true)
        let urls = (try? fm.contentsOfDirectory(at: sourcesDirectory, includingPropertiesForKeys: nil)) ?? []
        let jsURLs = urls
            .filter { $0.pathExtension.lowercased() == "js" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for url in jsURLs {
            guard let data = try? Data(contentsOf: url) else { continue }
            let code = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
            let fileName = url.lastPathComponent
            let enabled = defaults.object(forKey: "source.enabled.\(fileName)") as? Bool
                ?? !fileName.hasPrefix("example-mock")
            await registerExisting(fileName: fileName, code: code, enabled: enabled, fileURL: url)
        }
    }

    private func registerExisting(fileName: String, code: String, enabled: Bool, fileURL: URL) async {
        let meta = LXMetaParser.parse(code)
        let runtime = LXSourceRuntime(id: fileName, code: code, meta: meta)
        let snapshot = await runtime.load()
        runtimes[fileName] = runtime
        let item = SourceItem(
            id: fileName,
            fileName: fileName,
            meta: meta,
            capabilities: snapshot.sources,
            enabled: enabled,
            loadError: snapshot.error,
            isSample: fileName.hasPrefix("example-mock"),
            fileURL: fileURL
        )
        items.removeAll { $0.id == fileName }
        items.append(item)
    }

    // MARK: - 导入

    func importFile(from url: URL) async {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            guard !data.isEmpty else {
                lastImportMessage = "文件是空的"
                return
            }
            guard !Self.looksBinary(data) else {
                lastImportMessage = "文件看起来是图片等非文本文件，无法作为音源导入"
                return
            }
            guard let decoded = String(data: data, encoding: .utf8) else {
                lastImportMessage = "文件不是有效的 UTF-8 文本，无法作为音源导入"
                return
            }
            var code = decoded
            if code.hasPrefix("\u{FEFF}") {
                code.removeFirst()
            }
            let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                lastImportMessage = "文件是空的"
                return
            }
            let base = sanitizeFileName(url.deletingPathExtension().lastPathComponent)
            _ = await saveAndRegister(code: code, baseName: base.isEmpty ? "source" : base, enabled: true)
        } catch {
            lastImportMessage = "读取文件失败：\(error.localizedDescription)"
        }
    }

    /// 粗略识别二进制内容：NUL 字节或异常控制字符。
    /// 放行 JS 源码里可能出现的制表/换行/回车/垂直制表/换页/ESC，避免误杀正常音源。
    private static func looksBinary(_ data: Data) -> Bool {
        let allowedControls: Set<UInt8> = [0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x1B]
        for byte in data {
            if byte == 0x00 { return true }
            if byte < 0x20 && !allowedControls.contains(byte) {
                return true
            }
            if byte == 0x7F { return true }
        }
        return false
    }

    func importCode(_ code: String, preferredName: String?) async -> Bool {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            lastImportMessage = "代码不能为空"
            return false
        }
        let meta = LXMetaParser.parse(trimmed)
        var base = preferredName ?? meta.name
        if base.isEmpty || base == "未命名音源" {
            base = "source-\(Int(Date().timeIntervalSince1970))"
        }
        let safe = sanitizeFileName(base)
        return await saveAndRegister(code: code, baseName: safe.isEmpty ? "source" : safe, enabled: true)
    }

    func importURL(_ raw: String) async -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            lastImportMessage = "请输入有效的 http/https 地址"
            return false
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                lastImportMessage = "下载失败：HTTP \(http.statusCode)"
                return false
            }
            let code = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
            guard !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                lastImportMessage = "下载内容为空"
                return false
            }
            let base = sanitizeFileName(url.deletingPathExtension().lastPathComponent)
            return await saveAndRegister(code: code, baseName: base.isEmpty ? "source" : base, enabled: true)
        } catch {
            lastImportMessage = "下载失败：\(error.localizedDescription)"
            return false
        }
    }

    private func saveAndRegister(code: String, baseName: String, enabled: Bool) async -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(at: sourcesDirectory, withIntermediateDirectories: true)
        let cleanBase = baseName.hasSuffix(".js") ? String(baseName.dropLast(3)) : baseName
        var fileName = "\(cleanBase).js"
        var counter = 2
        while fm.fileExists(atPath: sourcesDirectory.appendingPathComponent(fileName).path) {
            fileName = "\(cleanBase)-\(counter).js"
            counter += 1
        }
        let fileURL = sourcesDirectory.appendingPathComponent(fileName)
        do {
            try code.write(to: fileURL, atomically: true, encoding: .utf8)
        } catch {
            lastImportMessage = "写入沙盒失败：\(error.localizedDescription)"
            return false
        }
        runtimes[fileName]?.unload()
        let meta = LXMetaParser.parse(code)
        let runtime = LXSourceRuntime(id: fileName, code: code, meta: meta)
        let snapshot = await runtime.load()
        runtimes[fileName] = runtime
        let item = SourceItem(
            id: fileName,
            fileName: fileName,
            meta: meta,
            capabilities: snapshot.sources,
            enabled: enabled,
            loadError: snapshot.error,
            isSample: fileName.hasPrefix("example-mock"),
            fileURL: fileURL
        )
        items.removeAll { $0.id == fileName }
        items.append(item)
        defaults.set(enabled, forKey: "source.enabled.\(fileName)")
        if let error = snapshot.error {
            lastImportMessage = "已保存，但音源加载报错：\(error)"
            return false
        }
        lastImportMessage = "已导入「\(meta.name)」"
        return true
    }

    func addSampleSource() async {
        if items.contains(where: { $0.id == "example-mock.js" }) {
            lastImportMessage = "示例音源已存在"
            return
        }
        let fileURL = sourcesDirectory.appendingPathComponent("example-mock.js")
        do {
            try FileManager.default.createDirectory(at: sourcesDirectory, withIntermediateDirectories: true)
            try Self.sampleSourceCode.write(to: fileURL, atomically: true, encoding: .utf8)
        } catch {
            lastImportMessage = "写入示例音源失败：\(error.localizedDescription)"
            return
        }
        await registerExisting(fileName: "example-mock.js", code: Self.sampleSourceCode, enabled: false, fileURL: fileURL)
        defaults.set(false, forKey: "source.enabled.example-mock.js")
        lastImportMessage = "已添加示例音源（默认停用，可手动打开开关验证链路）"
    }

    // MARK: - 启用 / 删除

    func setEnabled(_ itemID: String, _ enabled: Bool) {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        let old = items[index]
        items[index] = SourceItem(
            id: old.id,
            fileName: old.fileName,
            meta: old.meta,
            capabilities: old.capabilities,
            enabled: enabled,
            loadError: old.loadError,
            isSample: old.isSample,
            fileURL: old.fileURL
        )
        defaults.set(enabled, forKey: "source.enabled.\(old.fileName)")
    }

    func delete(_ item: SourceItem) {
        items.removeAll { $0.id == item.id }
        runtimes[item.id]?.unload()
        runtimes.removeValue(forKey: item.id)
        try? FileManager.default.removeItem(at: item.fileURL)
        defaults.removeObject(forKey: "source.enabled.\(item.fileName)")
    }

    // MARK: - 取链

    static let qualityOrder = ["flac24bit", "flac", "320k", "192k", "128k"]

    /// 从选定音质开始向下回退，例如 320k -> [320k, 192k, 128k]。
    static func qualityFallback(selected: String) -> [String] {
        guard let index = qualityOrder.firstIndex(of: selected) else {
            return ["320k", "192k", "128k"]
        }
        return Array(qualityOrder[index...])
    }

    func resolveURL(for music: MusicInfo, preferredQuality: String) async throws -> URL {
        let enabledItems = items.filter { $0.enabled }
        guard !enabledItems.isEmpty else {
            throw UserFacingError("还没有启用任何音源。点右上角设置按钮，在「音源」里导入并启用 LX 音源脚本。")
        }
        let qualities = Self.qualityFallback(selected: preferredQuality)
        var errors: [String] = []
        var triedAny = false

        for item in enabledItems {
            guard let capability = item.capabilities[music.source],
                  capability.actions.contains("musicUrl"),
                  let runtime = runtimes[item.id] else { continue }
            triedAny = true
            for quality in qualities {
                if !capability.qualitys.isEmpty && !capability.qualitys.contains(quality) {
                    continue
                }
                do {
                    let url = try await runtime.musicURL(platform: music.source, musicInfo: music, quality: quality)
                    return url
                } catch {
                    let message = (error as? UserFacingError)?.message ?? error.localizedDescription
                    errors.append("\(item.meta.name)[\(quality)]：\(message)")
                }
            }
        }

        if !triedAny {
            throw UserFacingError("已启用的音源都不支持「\(PlatformNames.name(music.source))」平台")
        }
        if errors.isEmpty {
            throw UserFacingError("音源不支持所选音质（\(qualities.joined(separator: "/"))），可在设置里换一个默认音质")
        }
        let summary = errors.suffix(6).joined(separator: "\n")
        throw UserFacingError("取链失败：\n\(summary)")
    }

    // MARK: - 工具

    private func sanitizeFileName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var out = ""
        for ch in trimmed {
            if ch.isLetter || ch.isNumber || ch == "-" || ch == "_" {
                out.append(ch)
            } else if ch == " " {
                out.append("-")
            }
        }
        return String(out.prefix(48))
    }

    /// 内置示例音源代码（仅验证链路，不含任何真实音源解析）。
    static let sampleSourceCode = #"""
    /**
     * @name 示例音源（仅验证链路，勿当真音源用）
     * @description 演示 LX 音源协议：无论搜什么都返回同一首公开测试音频
     * @version 0.1.0
     * @author xiaoai-jukebox
     */
    const { EVENT_NAMES, on, send } = globalThis.lx

    on(EVENT_NAMES.request, ({ source, action, info }) => {
      if (action !== 'musicUrl') return Promise.reject(new Error('action not support'))
      // 真音源这里会拿 info.musicInfo.songmid / hash 等去请求自己的解析接口
      return Promise.resolve('https://www.soundhelix.com/examples/mp3/SoundHelix-Song-1.mp3')
    })

    send(EVENT_NAMES.inited, {
      status: true,
      openDevTools: false,
      sources: {
        wy: { name: '网易云音乐', type: 'music', actions: ['musicUrl'], qualitys: ['128k', '320k', 'flac'] },
        kw: { name: '酷我音乐', type: 'music', actions: ['musicUrl'], qualitys: ['128k', '320k', 'flac'] },
        tx: { name: 'QQ音乐', type: 'music', actions: ['musicUrl'], qualitys: ['128k', '320k', 'flac'] },
        kg: { name: '酷狗音乐', type: 'music', actions: ['musicUrl'], qualitys: ['128k', '320k', 'flac'] },
      },
    })
    """#
}
