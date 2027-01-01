import SwiftUI
import UIKit

/// 输出设备弹窗：本机 / DLNA 音箱切换、搜索、手动 IP。
struct OutputSheet: View {
    @EnvironmentObject var player: PlayerService
    @EnvironmentObject var cast: DLNACastController
    @Environment(\.dismiss) private var dismiss

    @State private var manualIP = ""

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    currentOutputCard

                    HStack {
                        Text("DLNA 音箱")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.primary)
                        Spacer()
                        Button(action: { cast.search() }) {
                            HStack(spacing: 4) {
                                if cast.isSearching {
                                    ProgressView().scaleEffect(0.7)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 12, weight: .medium))
                                }
                                Text(cast.isSearching ? "搜索中…" : "搜索设备")
                                    .font(.system(size: 13))
                            }
                            .foregroundColor(.primary)
                        }
                        .buttonStyle(PlainButtonStyle())
                        .disabled(cast.isSearching)
                    }

                    if let status = cast.statusText {
                        Text(status)
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    outputRow(
                        title: "本机播放",
                        subtitle: "用手机扬声器 / 耳机播放",
                        iconName: "iphone",
                        selected: cast.activeDevice == nil,
                        busy: false
                    ) {
                        if cast.activeDevice != nil {
                            cast.disconnect()
                        }
                    }

                    if cast.devices.isEmpty {
                        if cast.isSearching {
                            HStack(spacing: 8) {
                                ProgressView().scaleEffect(0.8)
                                Text("正在局域网内搜索 DLNA 设备…")
                                    .font(.system(size: 12))
                                    .foregroundColor(.secondary)
                            }
                            .padding(.vertical, 6)
                        } else {
                            Text("还没有发现设备。点右上角「搜索设备」，或在下方手动输入音箱 IP。")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                                .padding(.vertical, 4)
                        }
                    } else {
                        ForEach(cast.devices) { device in
                            outputRow(
                                title: device.name,
                                subtitle: device.subtitle,
                                iconName: "hifispeaker.fill",
                                selected: cast.activeDevice?.id == device.id,
                                busy: cast.connectingID == device.id
                            ) {
                                cast.connect(to: device, player: player)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("手动输入音箱 IP")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.primary)
                        HStack(spacing: 8) {
                            TextField("例如 192.168.1.108", text: $manualIP)
                                .textFieldStyle(RoundedBorderTextFieldStyle())
                                .font(.system(size: 14))
                                .keyboardType(.numbersAndPunctuation)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled(true)
                                .foregroundColor(.primary)
                            Button("添加") {
                                let ip = manualIP
                                manualIP = ""
                                cast.addManualDevice(ip: ip)
                            }
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(.primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color(.tertiarySystemFill))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .buttonStyle(PlainButtonStyle())
                            .disabled(cast.isSearching)
                        }
                    }
                    .padding(12)
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                    Text("手机和音箱要在同一个 Wi-Fi；小爱音箱需在「小爱音箱」App 里打开「DLNA 音乐播放」。投送时手机会中继音频流，请保持 App 在后台播放，不要强行杀掉。")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("输出设备")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear {
            if cast.devices.isEmpty && !cast.isSearching {
                cast.search()
            }
        }
    }

    private var currentOutputCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("当前输出")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            HStack(spacing: 6) {
                Image(systemName: cast.activeDevice == nil ? "iphone" : "hifispeaker.fill")
                    .font(.system(size: 15))
                    .foregroundColor(.primary)
                Text(cast.activeDevice?.name ?? "本机播放")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
            }
            if let track = player.currentTrack {
                Text("\(track.name) · \(player.isPlaying ? "播放中" : "已暂停")")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func outputRow(title: String, subtitle: String, iconName: String,
                           selected: Bool, busy: Bool,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: iconName)
                    .font(.system(size: 15))
                    .foregroundColor(.primary)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 15, weight: selected ? .semibold : .regular))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if busy {
                    ProgressView().scaleEffect(0.8)
                } else if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.primary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }
}
