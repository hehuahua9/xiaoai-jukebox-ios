import SwiftUI
import UIKit

// MARK: - 底部播放栏（iPhone 竖屏）

struct BottomPlayerBar: View {
    @EnvironmentObject var player: PlayerService
    @EnvironmentObject var cast: DLNACastController
    let onOpenNowPlaying: () -> Void
    let onOpenOutput: () -> Void

    private var progressFraction: CGFloat {
        guard player.duration > 0 else { return 0 }
        return CGFloat(min(max(player.progress / player.duration, 0), 1))
    }

    private var subtitleText: String {
        if player.isResolving { return "正在解析播放地址…" }
        if let track = player.currentTrack {
            if !track.singer.isEmpty { return track.singer }
            return PlatformNames.name(track.source)
        }
        return "搜索歌曲后点一下即可播放"
    }

    var body: some View {
        VStack(spacing: 0) {
            if player.duration > 0 {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Rectangle().fill(Color(.tertiarySystemFill))
                        Rectangle()
                            .fill(Color.primary.opacity(0.75))
                            .frame(width: geo.size.width * progressFraction)
                    }
                }
                .frame(height: 2)
            }
            HStack(spacing: 10) {
                Button(action: onOpenNowPlaying) {
                    HStack(spacing: 10) {
                        CoverImage(urlString: player.currentTrack?.img, size: 44, corner: 6)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(player.currentTrack?.name ?? "未在播放")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundColor(.primary)
                                .lineLimit(1)
                            Text(subtitleText)
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: 150, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PlainButtonStyle())

                Spacer(minLength: 2)

                Button(action: { player.togglePlayPause() }) {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundColor(.primary)
                        .frame(width: 38, height: 40)
                }
                .buttonStyle(PlainButtonStyle())

                Button(action: { player.next() }) {
                    Image(systemName: "forward.end.fill")
                        .font(.system(size: 16))
                        .foregroundColor(.primary)
                        .frame(width: 32, height: 40)
                }
                .buttonStyle(PlainButtonStyle())

                Button(action: onOpenOutput) {
                    HStack(spacing: 4) {
                        Image(systemName: cast.activeDevice == nil ? "iphone" : "hifispeaker.fill")
                            .font(.system(size: 13))
                        Text(cast.activeDevice?.name ?? "本机")
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundColor(.primary)
                    .padding(.horizontal, 10)
                    .frame(height: 34)
                    .background(Color(.tertiarySystemFill))
                    .clipShape(Capsule())
                }
                .buttonStyle(PlainButtonStyle())
                .accessibilityLabel("输出设备")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(Color(.secondarySystemGroupedBackground))
        .overlay(
            Rectangle()
                .fill(Color(.separator))
                .frame(height: 0.5),
            alignment: .top
        )
    }
}

// MARK: - 右侧播放面板（iPad 分栏 / iPhone 横屏紧凑版）

struct SidePlayerPanel: View {
    @EnvironmentObject var player: PlayerService
    @EnvironmentObject var cast: DLNACastController
    let isCompact: Bool
    let onOpenOutput: () -> Void

    private var coverSize: CGFloat {
        isCompact ? 88 : 230
    }

    private var titleText: String {
        player.currentTrack?.name ?? "未在播放"
    }

    private var subtitleText: String {
        if player.isResolving { return "正在解析播放地址…" }
        if let track = player.currentTrack {
            if !track.singer.isEmpty { return track.singer }
            return PlatformNames.name(track.source)
        }
        return "从左侧搜歌，点一下即可播放"
    }

    var body: some View {
        ScrollView {
            VStack(spacing: isCompact ? 8 : 18) {
                CoverImage(urlString: player.currentTrack?.img, size: coverSize, corner: 12)
                    .padding(.top, isCompact ? 8 : 22)

                VStack(spacing: 4) {
                    Text(titleText)
                        .font(.system(size: isCompact ? 16 : 20, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text(subtitleText)
                        .font(.system(size: isCompact ? 12 : 14))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)

                ProgressSlider(
                    progress: player.progress,
                    duration: player.duration,
                    onSeek: { player.seek(to: $0) }
                )
                .padding(.horizontal, 14)

                TransportButtons(isSmall: isCompact)

                VolumeSliderView()
                    .padding(.horizontal, 16)

                Button(action: onOpenOutput) {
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
                .padding(.horizontal, 14)

                Divider()
                    .padding(.horizontal, 14)

                QueueSection(isCompact: isCompact)
                    .padding(.horizontal, 14)
            }
            .padding(.bottom, 18)
        }
        .background(Color(.secondarySystemGroupedBackground))
    }
}

// MARK: - 进度条

struct ProgressSlider: View {
    let progress: TimeInterval
    let duration: TimeInterval
    let onSeek: (TimeInterval) -> Void

    @State private var dragging = false
    @State private var dragValue: TimeInterval = 0

    private var upperBound: TimeInterval {
        max(duration, 1)
    }

    private var shownTime: TimeInterval {
        dragging ? dragValue : progress
    }

    var body: some View {
        VStack(spacing: 2) {
            Slider(
                value: Binding(
                    get: { min(max(dragging ? dragValue : progress, 0), upperBound) },
                    set: { newValue in
                        dragValue = newValue
                    }
                ),
                in: 0...upperBound,
                onEditingChanged: { editing in
                    if editing {
                        dragValue = progress
                        dragging = true
                    } else {
                        dragging = false
                        onSeek(dragValue)
                    }
                }
            )
            .accentColor(.gray)
            HStack {
                Text(Self.format(shownTime))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundColor(.secondary)
                Spacer()
                Text(Self.format(duration))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundColor(.secondary)
            }
        }
    }

    static func format(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded())
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

// MARK: - 播放控制按钮

struct TransportButtons: View {
    @EnvironmentObject var player: PlayerService
    let isSmall: Bool

    var body: some View {
        HStack(spacing: isSmall ? 24 : 34) {
            Button(action: { player.previous() }) {
                Image(systemName: "backward.end.fill")
                    .font(.system(size: isSmall ? 17 : 21))
                    .foregroundColor(.primary)
                    .frame(width: 42, height: 44)
            }
            .buttonStyle(PlainButtonStyle())

            Button(action: { player.togglePlayPause() }) {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: isSmall ? 21 : 27, weight: .semibold))
                    .foregroundColor(.primary)
                    .frame(width: isSmall ? 48 : 56, height: isSmall ? 48 : 56)
                    .background(Color(.tertiarySystemFill))
                    .clipShape(Circle())
            }
            .buttonStyle(PlainButtonStyle())

            Button(action: { player.next() }) {
                Image(systemName: "forward.end.fill")
                    .font(.system(size: isSmall ? 17 : 21))
                    .foregroundColor(.primary)
                    .frame(width: 42, height: 44)
            }
            .buttonStyle(PlainButtonStyle())
        }
    }
}

// MARK: - 音量（本机 / 音箱）

struct VolumeSliderView: View {
    @EnvironmentObject var player: PlayerService
    @EnvironmentObject var cast: DLNACastController

    private var binding: Binding<Double> {
        Binding(
            get: {
                if cast.activeDevice != nil, let volume = cast.speakerVolume {
                    return min(1, max(0, volume / 100.0))
                }
                return Double(player.volume)
            },
            set: { newValue in
                if cast.activeDevice != nil {
                    cast.setSpeakerVolume(newValue * 100.0)
                } else {
                    player.volume = Float(newValue)
                }
            }
        )
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "speaker.fill")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            Slider(value: binding, in: 0...1)
                .accentColor(.gray)
            Image(systemName: "speaker.wave.3.fill")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
    }
}

// MARK: - 队列

struct QueueSection: View {
    @EnvironmentObject var player: PlayerService
    let isCompact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("播放队列")
                    .font(.system(size: isCompact ? 13 : 15, weight: .semibold))
                    .foregroundColor(.primary)
                Text("\(player.queue.count)")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundColor(.secondary)
                Spacer()
            }
            if player.queue.isEmpty {
                Text("队列为空，搜到歌点一下就加入")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .padding(.vertical, 8)
            } else {
                ForEach(player.queue.indices, id: \.self) { index in
                    let track = player.queue[index]
                    HStack(spacing: 6) {
                        Button(action: { player.play(at: index) }) {
                            HStack(spacing: 8) {
                                Text("\(index + 1)")
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundColor(.secondary)
                                    .frame(width: 18, alignment: .leading)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(track.name)
                                        .font(.system(size: isCompact ? 12 : 13, weight: player.currentIndex == index ? .semibold : .regular))
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    Text(track.singer)
                                        .font(.system(size: 10))
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainButtonStyle())

                        Button(action: { player.removeFromQueue(at: index) }) {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(.secondary)
                                .frame(width: 24, height: 24)
                        }
                        .buttonStyle(PlainButtonStyle())
                        .accessibilityLabel("从队列移除")
                    }
                    .padding(.vertical, 3)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
