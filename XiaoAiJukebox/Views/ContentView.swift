import SwiftUI
import UIKit
import Combine

enum LayoutKind {
    case padSplit
    case phoneLandscape
    case phonePortrait
}

struct ContentView: View {
    @EnvironmentObject var player: PlayerService
    @EnvironmentObject var sources: SourceStore
    @EnvironmentObject var settings: SettingsStore
    @EnvironmentObject var cast: DLNACastController

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var searchText = ""
    @State private var platform: SearchPlatform = .wy
    @State private var results: [MusicInfo] = []
    @State private var isSearching = false
    @State private var searchError: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var showManage = false
    @State private var showOutput = false
    @State private var showNowPlaying = false

    var body: some View {
        GeometryReader { geo in
            let kind = layoutKind(size: geo.size)
            Group {
                switch kind {
                case .padSplit:
                    padSplitLayout
                case .phoneLandscape:
                    phoneLandscapeLayout
                case .phonePortrait:
                    phonePortraitLayout
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
        }
        .accentColor(Color.gray)
        .sheet(isPresented: $showManage) {
            ManageSheet()
                .environmentObject(sources)
                .environmentObject(settings)
        }
        .sheet(isPresented: $showOutput) {
            OutputSheet()
                .environmentObject(player)
                .environmentObject(cast)
        }
        .sheet(isPresented: $showNowPlaying) {
            NowPlayingSheet()
                .environmentObject(player)
                .environmentObject(cast)
        }
        .alert("提示", isPresented: Binding(
            get: { player.errorMessage != nil },
            set: { newValue in if !newValue { player.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { player.errorMessage = nil }
        } message: {
            Text(player.errorMessage ?? "")
        }
        .onAppear {
            cast.attach(player: player)
        }
        .task {
            await sources.loadAll()
        }
    }

    // MARK: - 布局判定

    private func layoutKind(size: CGSize) -> LayoutKind {
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        if isPad {
            if horizontalSizeClass == .regular || size.width > size.height {
                return .padSplit
            }
            return .phonePortrait
        }
        return size.width > size.height ? .phoneLandscape : .phonePortrait
    }

    // MARK: - 三种布局

    /// iPad 左右分栏：左侧搜索 + 歌曲列表，右侧播放面板（大封面 / 进度 / 队列 / 输出）。
    private var padSplitLayout: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(spacing: 0) {
                SearchHeaderView(
                    searchText: $searchText,
                    platform: $platform,
                    isPad: true,
                    isCompactLandscape: false,
                    isSearching: isSearching,
                    onSearch: { runSearch() },
                    onManage: { showManage = true }
                )
                SongListView(
                    results: results,
                    isSearching: isSearching,
                    errorText: searchError,
                    currentTrackID: player.currentTrack?.id,
                    isPad: true,
                    isCompact: false,
                    onSelect: { song in player.playNow(song) }
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            Divider()

            SidePlayerPanel(
                isCompact: false,
                onOpenOutput: { showOutput = true }
            )
            .frame(width: 340)
            .frame(maxHeight: .infinity)
        }
        .frame(maxWidth: 1180)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// iPhone 横屏：左列表 + 右侧竖排紧凑播放栏，避免刘海 / 底部横条遮挡。
    private var phoneLandscapeLayout: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(spacing: 0) {
                SearchHeaderView(
                    searchText: $searchText,
                    platform: $platform,
                    isPad: false,
                    isCompactLandscape: true,
                    isSearching: isSearching,
                    onSearch: { runSearch() },
                    onManage: { showManage = true }
                )
                SongListView(
                    results: results,
                    isSearching: isSearching,
                    errorText: searchError,
                    currentTrackID: player.currentTrack?.id,
                    isPad: false,
                    isCompact: true,
                    onSelect: { song in player.playNow(song) }
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            Divider()

            SidePlayerPanel(
                isCompact: true,
                onOpenOutput: { showOutput = true }
            )
            .frame(width: 250)
            .frame(maxHeight: .infinity)
        }
    }

    /// iPhone 竖屏：顶部搜索 + 中间列表 + 底部播放栏。
    private var phonePortraitLayout: some View {
        VStack(spacing: 0) {
            SearchHeaderView(
                searchText: $searchText,
                platform: $platform,
                isPad: false,
                isCompactLandscape: false,
                isSearching: isSearching,
                onSearch: { runSearch() },
                onManage: { showManage = true }
            )
            SongListView(
                results: results,
                isSearching: isSearching,
                errorText: searchError,
                currentTrackID: player.currentTrack?.id,
                isPad: false,
                isCompact: false,
                onSelect: { song in player.playNow(song) }
            )
            BottomPlayerBar(
                onOpenNowPlaying: { showNowPlaying = true },
                onOpenOutput: { showOutput = true }
            )
        }
    }

    // MARK: - 搜索

    private func runSearch() {
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        searchTask?.cancel()
        guard !keyword.isEmpty else {
            results = []
            searchError = nil
            isSearching = false
            return
        }
        isSearching = true
        searchError = nil
        let selected = platform
        searchTask = Task { @MainActor in
            do {
                let list = try await SearchService.search(platform: selected, keyword: keyword, limit: 30)
                guard !Task.isCancelled else { return }
                self.results = list
                self.isSearching = false
                if list.isEmpty {
                    self.searchError = "没有搜到结果，换个关键词试试。"
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.results = []
                self.isSearching = false
                self.searchError = (error as? UserFacingError)?.message ?? error.localizedDescription
            }
        }
    }
}

// MARK: - 顶部搜索框 + 平台切换 + 右上角管理按钮

struct SearchHeaderView: View {
    @Binding var searchText: String
    @Binding var platform: SearchPlatform
    let isPad: Bool
    let isCompactLandscape: Bool
    let isSearching: Bool
    let onSearch: () -> Void
    let onManage: () -> Void

    @FocusState private var focused: Bool

    var body: some View {
        Group {
            if isCompactLandscape {
                VStack(spacing: 6) {
                    HStack(spacing: 8) {
                        searchField
                        manageButton
                    }
                    platformStrip
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            } else {
                VStack(spacing: 10) {
                    HStack(spacing: 8) {
                        searchField
                        manageButton
                    }
                    platformStrip
                }
                .padding(.horizontal, isPad ? 18 : 14)
                .padding(.top, 8)
                .padding(.bottom, 10)
            }
        }
        .background(Color(.systemGroupedBackground))
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: isPad ? 16 : 14))
                .foregroundColor(.secondary)
            TextField("搜索歌曲、歌手", text: $searchText)
                .textFieldStyle(PlainTextFieldStyle())
                .font(.system(size: isPad ? 17 : 15))
                .foregroundColor(.primary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .submitLabel(.search)
                .focused($focused)
                .onSubmit { onSearch() }
            if !searchText.isEmpty {
                Button(action: {
                    searchText = ""
                    focused = false
                }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(PlainButtonStyle())
            }
            if isSearching {
                ProgressView()
                    .scaleEffect(0.8)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: isPad ? 44 : 40)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .frame(maxWidth: .infinity)
    }

    private var platformStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(SearchPlatform.allCases) { item in
                    Button(action: { platform = item }) {
                        Text(item.displayName)
                            .font(.system(size: isPad ? 14 : 13, weight: platform == item ? .semibold : .regular))
                            .foregroundColor(platform == item ? Color(.systemBackground) : .primary)
                            .padding(.horizontal, isPad ? 14 : 11)
                            .padding(.vertical, isPad ? 7 : 6)
                            .background(platform == item ? Color.primary : Color(.secondarySystemGroupedBackground))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(PlainButtonStyle())
                }
            }
        }
    }

    private var manageButton: some View {
        Button(action: onManage) {
            Image(systemName: "gearshape")
                .font(.system(size: isPad ? 19 : 17, weight: .medium))
                .foregroundColor(.primary)
                .frame(width: isPad ? 44 : 40, height: isPad ? 44 : 40)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(PlainButtonStyle())
        .accessibilityLabel("音源与设置")
    }
}

// MARK: - 歌曲列表

struct SongListView: View {
    @EnvironmentObject var sources: SourceStore
    let results: [MusicInfo]
    let isSearching: Bool
    let errorText: String?
    let currentTrackID: String?
    let isPad: Bool
    let isCompact: Bool
    let onSelect: (MusicInfo) -> Void

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if isSearching && results.isEmpty {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("搜索中…")
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 48)
                } else if let errorText = errorText {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.circle")
                            .font(.system(size: 24))
                            .foregroundColor(.secondary)
                        Text(errorText)
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 48)
                } else if results.isEmpty {
                    emptyState
                } else {
                    ForEach(results) { song in
                        SongRow(
                            song: song,
                            isCurrent: currentTrackID == song.id,
                            isPad: isPad,
                            isCompact: isCompact,
                            onSelect: { onSelect(song) }
                        )
                        Divider()
                            .padding(.leading, isPad ? 92 : 78)
                    }
                }
            }
            .padding(.horizontal, isPad ? 18 : 12)
            .padding(.bottom, 12)
            .frame(maxWidth: 1180)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "music.note.list")
                .font(.system(size: 28))
                .foregroundColor(.secondary)
            if sources.items.filter({ $0.enabled }).isEmpty {
                Text("还没有启用音源")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(.primary)
                Text("点右上角设置按钮，在「音源」里导入并启用 LX 音源脚本。")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            } else {
                Text("搜索歌曲，点一下就能点歌")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(.primary)
                Text("已启用 \(sources.items.filter({ $0.enabled }).count) 个音源；点歌曲即播放 / 投送到小爱音箱。")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 56)
    }
}

struct SongRow: View {
    let song: MusicInfo
    let isCurrent: Bool
    let isPad: Bool
    let isCompact: Bool
    let onSelect: () -> Void

    private var coverSize: CGFloat {
        isPad ? 54 : (isCompact ? 44 : 46)
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 12) {
                CoverImage(urlString: song.img, size: coverSize, corner: 6)
                VStack(alignment: .leading, spacing: 3) {
                    Text(song.name)
                        .font(.system(size: isPad ? 16 : 15, weight: isCurrent ? .semibold : .regular))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: isPad ? 13 : 12))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if isCurrent {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                Text(song.durationText)
                    .font(.system(size: isPad ? 13 : 12).monospacedDigit())
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, isPad ? 10 : 6)
            .frame(minHeight: isPad ? 76 : 64)
            .background(isCurrent ? Color(.tertiarySystemGroupedBackground) : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }

    private var subtitle: String {
        var parts: [String] = []
        if !song.singer.isEmpty { parts.append(song.singer) }
        if let album = song.albumName, !album.isEmpty, album != song.name {
            parts.append(album)
        }
        return parts.isEmpty ? PlatformNames.name(song.source) : parts.joined(separator: " · ")
    }
}

// MARK: - 封面

struct CoverImage: View {
    let urlString: String?
    let size: CGFloat
    var corner: CGFloat = 6

    var body: some View {
        Group {
            if let urlString = urlString, let url = URL(string: urlString) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                    default:
                        placeholder
                    }
                }
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .background(Color(.tertiarySystemFill))
    }

    private var placeholder: some View {
        ZStack {
            Color(.tertiarySystemFill)
            Image(systemName: "music.note")
                .font(.system(size: max(10, size * 0.34)))
                .foregroundColor(.secondary)
        }
    }
}
