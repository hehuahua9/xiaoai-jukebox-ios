import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 右上角一个按钮打开的管理 sheet：内部切换「音源」与「设置」。
struct ManageSheet: View {
    @EnvironmentObject var sources: SourceStore
    @EnvironmentObject var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss

    @State private var mode = 0
    @State private var showImporter = false
    @State private var showPaste = false
    @State private var showURLInput = false

    /// 文件选择器允许的类型。
    /// 除显式放行 .js（按扩展名/MIME 动态构造，兼容微信等渠道下载后的动态 UTI）外，
    /// 还兜底加入 public.item，确保系统无法归类为 public.data 的非标准文件也能选中；
    /// 导入侧 SourceStore.importFile 会再做 UTF-8/二进制校验。
    static var allowedImportTypes: [UTType] {
        var types: [UTType] = []
        let candidates: [UTType?] = [
            UTType(filenameExtension: "js", conformingTo: .sourceCode),
            UTType(filenameExtension: "mjs", conformingTo: .sourceCode),
            UTType(filenameExtension: "cjs", conformingTo: .sourceCode),
            UTType(mimeType: "application/javascript", conformingTo: .sourceCode),
            UTType(mimeType: "application/x-javascript", conformingTo: .sourceCode),
            UTType(mimeType: "text/javascript", conformingTo: .sourceCode),
            UTType.plainText,
            UTType.text,
            UTType.sourceCode,
            UTType.data,
            UTType.item
        ]
        var seen = Set<String>()
        for type in candidates.compactMap({ $0 }) where !seen.contains(type.identifier) {
            seen.insert(type.identifier)
            types.append(type)
        }
        return types
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                Picker("", selection: $mode) {
                    Text("音源").tag(0)
                    Text("设置").tag(1)
                }
                .pickerStyle(SegmentedPickerStyle())
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                if mode == 0 {
                    SourcesPane(
                        showImporter: $showImporter,
                        showPaste: $showPaste,
                        showURLInput: $showURLInput
                    )
                } else {
                    SettingsPane()
                }
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("音源与设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: ManageSheet.allowedImportTypes,
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                Task { @MainActor in await sources.importFile(from: url) }
            case .failure(let error):
                sources.lastImportMessage = "文件选择失败：\(error.localizedDescription)"
            }
        }
        .sheet(isPresented: $showPaste) {
            PasteSourceSheet()
                .environmentObject(sources)
        }
        .sheet(isPresented: $showURLInput) {
            URLSourceSheet()
                .environmentObject(sources)
        }
    }
}

// MARK: - 音源管理

struct SourcesPane: View {
    @EnvironmentObject var sources: SourceStore
    @Binding var showImporter: Bool
    @Binding var showPaste: Bool
    @Binding var showURLInput: Bool
    @State private var pendingDelete: SourceItem?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("导入你自己的 LX 音源脚本（.js）。App 不内置任何真实音源，脚本保存在沙盒 Documents/sources/。")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    actionButton(title: "文件导入", icon: "folder") { showImporter = true }
                    actionButton(title: "粘贴代码", icon: "doc.on.clipboard") { showPaste = true }
                    actionButton(title: "URL 下载", icon: "link") { showURLInput = true }
                }

                Button(action: { Task { @MainActor in await sources.addSampleSource() } }) {
                    Text("添加示例音源（仅验证链路，默认停用）")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Color(.secondarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(PlainButtonStyle())

                if let message = sources.lastImportMessage {
                    Text(message)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if sources.items.isEmpty {
                    Text("还没有音源。导入后记得打开右侧开关启用。")
                        .font(.system(size: 13))
                        .foregroundColor(.secondary)
                        .padding(.top, 6)
                }

                ForEach(sources.items) { item in
                    sourceCard(item)
                }
            }
            .padding(16)
        }
        .confirmationDialog(
            "删除音源「\(pendingDelete?.meta.name ?? "")」？",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { newValue in if !newValue { pendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                if let item = pendingDelete {
                    sources.delete(item)
                }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) {
                pendingDelete = nil
            }
        }
    }

    private func actionButton(title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 17))
                    .foregroundColor(.primary)
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.primary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 11)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(PlainButtonStyle())
    }

    private func sourceCard(_ item: SourceItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.meta.name)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.primary)
                        if item.isSample {
                            Text("示例")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(Color(.tertiarySystemFill))
                                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        }
                    }
                    if !item.subtitleText.isEmpty {
                        Text(item.subtitleText)
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                }
                Spacer(minLength: 4)
                Toggle("", isOn: Binding(
                    get: { item.enabled },
                    set: { sources.setEnabled(item.id, $0) }
                ))
                .labelsHidden()
                .toggleStyle(SwitchToggleStyle(tint: .gray))
            }

            Text(item.capabilitySummary)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let error = item.loadError {
                Text("加载失败：\(error)")
                    .font(.system(size: 11))
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !item.meta.description.isEmpty {
                Text(item.meta.description)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }

            HStack {
                Spacer()
                Button(action: { pendingDelete = item }) {
                    HStack(spacing: 4) {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                        Text("删除")
                            .font(.system(size: 12))
                    }
                    .foregroundColor(.secondary)
                }
                .buttonStyle(PlainButtonStyle())
            }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - 粘贴导入

struct PasteSourceSheet: View {
    @EnvironmentObject var sources: SourceStore
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var errorText: String?
    @State private var isSaving = false

    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 10) {
                Text("粘贴 LX 音源脚本（JavaScript）")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                TextEditor(text: $code)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(.primary)
                    .padding(6)
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .frame(minHeight: 240)
                if let errorText = errorText {
                    Text(errorText)
                        .font(.system(size: 12))
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button(action: save) {
                    Text(isSaving ? "保存中…" : "保存并启用")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(Color(.systemBackground))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(PlainButtonStyle())
                .disabled(isSaving || code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(16)
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("粘贴音源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private func save() {
        let text = code
        isSaving = true
        errorText = nil
        Task { @MainActor in
            let ok = await sources.importCode(text, preferredName: nil)
            isSaving = false
            if ok {
                dismiss()
            } else {
                errorText = sources.lastImportMessage ?? "保存失败"
            }
        }
    }
}

// MARK: - URL 下载导入

struct URLSourceSheet: View {
    @EnvironmentObject var sources: SourceStore
    @Environment(\.dismiss) private var dismiss
    @State private var urlText = ""
    @State private var errorText: String?
    @State private var isDownloading = false

    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 12) {
                Text("填写 LX 音源脚本 .js 的下载地址（http/https）")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                TextField("https://example.com/source.js", text: $urlText)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .font(.system(size: 14))
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .foregroundColor(.primary)
                if let errorText = errorText {
                    Text(errorText)
                        .font(.system(size: 12))
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button(action: download) {
                    Text(isDownloading ? "下载中…" : "下载并启用")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(Color(.systemBackground))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(PlainButtonStyle())
                .disabled(isDownloading || urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Spacer()
            }
            .padding(16)
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("URL 导入音源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private func download() {
        let text = urlText
        isDownloading = true
        errorText = nil
        Task { @MainActor in
            let ok = await sources.importURL(text)
            isDownloading = false
            if ok {
                dismiss()
            } else {
                errorText = sources.lastImportMessage ?? "下载失败"
            }
        }
    }
}

// MARK: - 设置 / 说明

struct SettingsPane: View {
    @EnvironmentObject var settings: SettingsStore

    /// 从安装包读取真实版本，避免写死过期。
    static var appVersionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1.0.1"
        let build = info?["CFBundleVersion"] as? String ?? "3"
        return "\(version) (\(build))"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                sectionTitle("默认音质")
                VStack(spacing: 0) {
                    ForEach(SettingsStore.qualities, id: \.self) { quality in
                        Button(action: { settings.quality = quality }) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(SettingsStore.label(for: quality))
                                        .font(.system(size: 15))
                                        .foregroundColor(.primary)
                                    Text(SettingsStore.hint(for: quality))
                                        .font(.system(size: 11))
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                if settings.quality == quality {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundColor(.primary)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainButtonStyle())
                        if quality != SettingsStore.qualities.last {
                            Divider().padding(.leading, 14)
                        }
                    }
                }
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                sectionTitle("使用说明")
                VStack(alignment: .leading, spacing: 9) {
                    instructionRow(number: 1, text: "手机和小爱音箱连同一个 Wi-Fi。")
                    instructionRow(number: 2, text: "打开「小爱音箱」App，在设备里开启「DLNA 音乐播放」。")
                    instructionRow(number: 3, text: "在「音源」里导入并启用你自己的 LX 音源脚本。")
                    instructionRow(number: 4, text: "回到首页搜索歌曲，点一下即播放；在播放栏点输出设备可切到小爱音箱。")
                    instructionRow(number: 5, text: "搜不到音箱时，在输出设备里手动输入音箱的局域网 IP。")
                }
                .padding(14)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                sectionTitle("关于")
                VStack(alignment: .leading, spacing: 8) {
                    infoRow("版本", Self.appVersionText)
                    infoRow("系统要求", "iOS 15.0 及以上，iPhone / iPad")
                    Text("播放链路：App 内搜歌 → 手机本地 LX 音源取直链 → 本机播放，或经手机 HTTP 中继（Range/206）投送 DLNA 音箱。")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                Text("已知限制：音源脚本由你自行提供，可用性与版权归原作者；DLNA 投送时手机需保持 App 在后台播放，不要强行上滑杀掉；部分平台搜歌接口可能受网络地区限制。")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13, weight: .semibold))
            .foregroundColor(.secondary)
    }

    private func instructionRow(number: Int, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(number)")
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundColor(.primary)
                .frame(width: 22, height: 22)
                .background(Color(.tertiarySystemFill))
                .clipShape(Circle())
            Text(text)
                .font(.system(size: 13))
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 13))
                .foregroundColor(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 13))
                .foregroundColor(.primary)
        }
    }
}
