import SwiftUI
import UIKit

/// 正在播放 / 队列弹窗（iPhone 点底部播放栏封面或标题打开）。
struct NowPlayingSheet: View {
    @EnvironmentObject var player: PlayerService
    @EnvironmentObject var cast: DLNACastController
    @Environment(\.dismiss) private var dismiss

    @State private var showOutput = false

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 16) {
                    CoverImage(urlString: player.currentTrack?.img, size: 230, corner: 14)
                        .padding(.top, 10)

                    VStack(spacing: 4) {
                        Text(player.currentTrack?.name ?? "未在播放")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                        Text(subtitleText)
                            .font(.system(size: 14))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                        if let album = player.currentTrack?.albumName, !album.isEmpty {
                            Text(album)
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 20)

                    ProgressSlider(
                        progress: player.progress,
                        duration: player.duration,
                        onSeek: { player.seek(to: $0) }
                    )
                    .padding(.horizontal, 22)

                    TransportButtons(isSmall: false)

                    VolumeSliderView()
                        .padding(.horizontal, 24)

                    Button(action: { showOutput = true }) {
                        HStack(spacing: 10) {
                            Image(systemName: cast.activeDevice == nil ? "iphone" : "hifispeaker.fill")
                                .font(.system(size: 15))
                                .foregroundColor(.primary)
                                .frame(width: 22)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("输出设备")
                                    .font(.system(size: 10))
                                    .foregroundColor(.secondary)
                                Text(cast.activeDevice?.name ?? "本机")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundColor(.primary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(.secondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(Color(.tertiarySystemFill))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(PlainButtonStyle())
                    .padding(.horizontal, 20)

                    Divider()
                        .padding(.horizontal, 20)

                    QueueSection(isCompact: false)
                        .padding(.horizontal, 20)
                }
                .padding(.bottom, 20)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("正在播放")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showOutput) {
                OutputSheet()
                    .environmentObject(player)
                    .environmentObject(cast)
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private var subtitleText: String {
        if player.isResolving { return "正在解析播放地址…" }
        if let track = player.currentTrack {
            if !track.singer.isEmpty { return track.singer }
            return PlatformNames.name(track.source)
        }
        return "搜索歌曲后点一下即可播放"
    }
}
