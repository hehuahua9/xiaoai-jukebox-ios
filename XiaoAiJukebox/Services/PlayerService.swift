import Foundation
import Combine
import AVFoundation
import MediaPlayer
import UIKit

/// 播放器：本机 AVPlayer 播放 + 队列 + 后台播放 + 锁屏 Now Playing；
/// 投送音箱时由 DLNACastController 观察状态并同步，本机静音续播保持进度与队列。
@MainActor
final class PlayerService: NSObject, ObservableObject {
    struct CastSource {
        let url: URL
        let headers: [String: String]
        let formatExtension: String
    }

    // MARK: 对外状态

    @Published private(set) var queue: [MusicInfo] = []
    @Published private(set) var currentIndex: Int?
    @Published private(set) var currentTrack: MusicInfo?
    @Published private(set) var isPlaying = false
    @Published private(set) var isResolving = false
    @Published var progress: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published var volume: Float = 0.8 {
        didSet {
            let clamped = min(1, max(0, volume))
            if clamped != volume {
                volume = clamped
                return
            }
            avPlayer.volume = clamped
        }
    }
    @Published private(set) var isDLNACasting = false
    @Published private(set) var currentURL: URL?
    @Published private(set) var formatExtension = "mp3"
    @Published var errorMessage: String?

    // MARK: 内部

    let sources: SourceStore
    let settings: SettingsStore
    private let avPlayer = AVPlayer()
    private var loadGeneration = 0
    private var timeObserver: Any?
    private var observerTokens: [NSObjectProtocol] = []
    private var remoteCommandTargets: [(MPRemoteCommand, Any)] = []
    private var currentArtwork: MPMediaItemArtwork?
    private var artworkTask: Task<Void, Never>?
    private var artworkTrackID: String?

    init(sources: SourceStore, settings: SettingsStore) {
        self.sources = sources
        self.settings = settings
        super.init()
        configureAudioSession()
        setupRemoteCommands()
        setupObservers()
        avPlayer.volume = volume
    }

    // MARK: - 音频会话与远程控制

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [])
        try? session.setActive(true)
    }

    private func ensureSessionActive() {
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true
        center.changePlaybackPositionCommand.isEnabled = true

        let playTarget = center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.play() }
            return .success
        }
        let pauseTarget = center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        let toggleTarget = center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        let nextTarget = center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.next() }
            return .success
        }
        let prevTarget = center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previous() }
            return .success
        }
        let seekTarget = center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let seekEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            let position = seekEvent.positionTime
            Task { @MainActor in self?.seek(to: position) }
            return .success
        }
        remoteCommandTargets = [
            (center.playCommand, playTarget),
            (center.pauseCommand, pauseTarget),
            (center.togglePlayPauseCommand, toggleTarget),
            (center.nextTrackCommand, nextTarget),
            (center.previousTrackCommand, prevTarget),
            (center.changePlaybackPositionCommand, seekTarget),
        ]
    }

    private func setupObservers() {
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                self?.handleTime(time)
            }
        }

        let center = NotificationCenter.default
        let endToken = center.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in
                guard let self, let item = note.object as? AVPlayerItem,
                      item === self.avPlayer.currentItem else { return }
                self.handleTrackEnded()
            }
        }
        let failToken = center.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in
                guard let self, let item = note.object as? AVPlayerItem,
                      item === self.avPlayer.currentItem else { return }
                self.isPlaying = false
                self.errorMessage = "播放失败：音频流无法播放，请换一首或换一个音源。"
                self.updateNowPlayingInfo()
            }
        }
        let interruptionToken = center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in
                self?.handleInterruption(note)
            }
        }
        observerTokens = [endToken, failToken, interruptionToken]
    }

    private func handleInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        if type == .began {
            avPlayer.pause()
            isPlaying = false
            updateNowPlayingInfo()
        } else if type == .ended {
            if let rawOptions = info[AVAudioSessionInterruptionOptionKey] as? UInt,
               AVAudioSession.InterruptionOptions(rawValue: rawOptions).contains(.shouldResume) {
                play()
            }
        }
    }

    // MARK: - 投送协作

    func setDLNACasting(_ casting: Bool) {
        isDLNACasting = casting
        avPlayer.isMuted = casting
    }

    func castSource(for trackID: String) -> CastSource? {
        guard currentTrack?.id == trackID, let url = currentURL else { return nil }
        return CastSource(url: url, headers: [:], formatExtension: formatExtension)
    }

    // MARK: - 队列与点歌

    func playNow(_ track: MusicInfo) {
        if let existing = queue.firstIndex(where: { $0.id == track.id }) {
            if currentIndex == existing, currentTrack?.id == track.id {
                if avPlayer.currentItem == nil {
                    reloadCurrent()
                } else {
                    seek(to: 0)
                    if !isPlaying { play() }
                }
                return
            }
            loadTrack(at: existing, autoplay: true)
        } else {
            queue.append(track)
            loadTrack(at: queue.count - 1, autoplay: true)
        }
    }

    func play(at index: Int) {
        loadTrack(at: index, autoplay: true)
    }

    func removeFromQueue(at index: Int) {
        guard queue.indices.contains(index) else { return }
        let current = currentIndex
        queue.remove(at: index)
        if current == index {
            loadGeneration += 1
            avPlayer.pause()
            avPlayer.replaceCurrentItem(with: nil)
            currentIndex = nil
            currentTrack = nil
            currentURL = nil
            isPlaying = false
            isResolving = false
            progress = 0
            duration = 0
            currentArtwork = nil
            artworkTrackID = nil
            updateNowPlayingInfo()
        } else if let current = current, index < current {
            currentIndex = current - 1
        }
    }

    // MARK: - 播放控制

    func play() {
        guard currentTrack != nil else {
            if !queue.isEmpty { loadTrack(at: 0, autoplay: true) }
            return
        }
        if avPlayer.currentItem == nil {
            reloadCurrent()
            return
        }
        ensureSessionActive()
        avPlayer.play()
        isPlaying = true
        updateNowPlayingInfo()
    }

    func pause() {
        avPlayer.pause()
        isPlaying = false
        updateNowPlayingInfo()
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func next() {
        guard let index = currentIndex else {
            if !queue.isEmpty { loadTrack(at: 0, autoplay: true) }
            return
        }
        if index + 1 < queue.count {
            loadTrack(at: index + 1, autoplay: true)
        } else {
            pause()
            seek(to: 0)
        }
    }

    func previous() {
        if progress > 3 {
            seek(to: 0)
            return
        }
        guard let index = currentIndex else { return }
        if index > 0 {
            loadTrack(at: index - 1, autoplay: true)
        } else {
            seek(to: 0)
        }
    }

    func seek(to seconds: TimeInterval) {
        let maxDuration = max(duration, 0)
        let target = max(0, min(seconds, maxDuration > 0 ? maxDuration : seconds))
        progress = target
        avPlayer.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                      toleranceBefore: .zero, toleranceAfter: .zero)
        updateNowPlayingInfo()
    }

    func reloadCurrent() {
        guard let index = currentIndex else { return }
        loadTrack(at: index, autoplay: true)
    }

    // MARK: - 加载与解析直链

    private func loadTrack(at index: Int, autoplay: Bool) {
        guard queue.indices.contains(index) else { return }
        loadGeneration += 1
        let generation = loadGeneration
        let track = queue[index]
        currentIndex = index
        currentTrack = track
        currentURL = nil
        isResolving = true
        isPlaying = false
        progress = 0
        duration = track.durationSeconds
        errorMessage = nil
        avPlayer.pause()
        avPlayer.replaceCurrentItem(with: nil)
        updateNowPlayingInfo()
        updateArtwork(for: track)

        Task { [weak self] in
            guard let self else { return }
            do {
                let url = try await self.sources.resolveURL(for: track, preferredQuality: self.settings.quality)
                guard generation == self.loadGeneration, self.currentTrack?.id == track.id else { return }
                self.startPlayback(url: url, track: track, autoplay: autoplay)
            } catch {
                guard generation == self.loadGeneration else { return }
                self.isResolving = false
                self.isPlaying = false
                self.errorMessage = (error as? UserFacingError)?.message ?? error.localizedDescription
                self.updateNowPlayingInfo()
            }
        }
    }

    private func startPlayback(url: URL, track: MusicInfo, autoplay: Bool) {
        isResolving = false
        currentURL = url
        let ext = url.pathExtension.lowercased()
        if !ext.isEmpty && ext.count <= 5 {
            formatExtension = ext
        } else {
            formatExtension = "mp3"
        }
        let item = AVPlayerItem(url: url)
        avPlayer.replaceCurrentItem(with: item)
        avPlayer.volume = volume
        avPlayer.isMuted = isDLNACasting
        if track.durationSeconds > 0 { duration = track.durationSeconds }
        progress = 0
        if autoplay {
            ensureSessionActive()
            avPlayer.play()
            isPlaying = true
        } else {
            isPlaying = false
        }
        updateNowPlayingInfo()
    }

    private func handleTime(_ time: CMTime) {
        let seconds = time.seconds
        if seconds.isFinite && seconds >= 0 {
            if abs(progress - seconds) > 0.15 {
                progress = seconds
            }
        }
        if let item = avPlayer.currentItem {
            let itemDuration = item.duration.seconds
            if itemDuration.isFinite && itemDuration > 0 && abs(duration - itemDuration) > 0.5 {
                duration = itemDuration
            }
        }
    }

    private func handleTrackEnded() {
        progress = duration
        if let index = currentIndex, index + 1 < queue.count {
            loadTrack(at: index + 1, autoplay: true)
        } else {
            avPlayer.pause()
            isPlaying = false
            progress = 0
            avPlayer.seek(to: .zero)
            updateNowPlayingInfo()
        }
    }

    // MARK: - 锁屏 Now Playing

    private func updateNowPlayingInfo() {
        var info: [String: Any] = [:]
        if let track = currentTrack {
            info[MPMediaItemPropertyTitle] = track.name
            info[MPMediaItemPropertyArtist] = track.singer
            if let album = track.albumName, !album.isEmpty {
                info[MPMediaItemPropertyAlbumTitle] = album
            }
        } else {
            info[MPMediaItemPropertyTitle] = "小爱点歌台"
        }
        info[MPMediaItemPropertyPlaybackDuration] = duration
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = progress
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        if let artwork = currentArtwork {
            info[MPMediaItemPropertyArtwork] = artwork
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
    }

    private func updateArtwork(for track: MusicInfo) {
        artworkTask?.cancel()
        if artworkTrackID == track.id { return }
        artworkTrackID = track.id
        currentArtwork = nil
        guard let imgString = track.img, let url = URL(string: imgString) else { return }
        let trackID = track.id
        artworkTask = Task { [weak self] in
            guard let self else { return }
            guard let result = try? await URLSession.shared.data(from: url) else { return }
            guard let image = UIImage(data: result.0) else { return }
            guard !Task.isCancelled, self.currentTrack?.id == trackID else { return }
            self.currentArtwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            self.updateNowPlayingInfo()
        }
    }
}
