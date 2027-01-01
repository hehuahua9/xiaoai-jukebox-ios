import Combine
import Darwin
import Foundation
import Network
import SwiftUI
// MARK: - DLNA 投送（小爱音箱等 MediaRenderer）
//
// 独立实现，借鉴主人 Antunes 里真机验证过的 DLNACast：
// - 发现：SSDP 组播 + 广播 + 同网段逐 IP 单播（小爱常不回组播，单播是关键）
// - SOAP：AVTransport / RenderingControl 控制播放、暂停、Seek、音量
// - 中继：手机起本地 HTTP 服务给音箱拉流，正确实现 Range / 206（含尾部 Range）
// 投送期间本机 AVPlayer 静音续播，队列 / 进度 / 后台播放 / 锁屏控制全部沿用本机逻辑。

struct DLNADevice: Identifiable, Equatable {
    let id: String
    let name: String
    let model: String?
    let host: String
    let descriptionURL: URL
    let avTransportURL: URL
    let renderingControlURL: URL?

    var subtitle: String {
        [model, host].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

@MainActor
final class DLNACastController: ObservableObject {
    static let shared = DLNACastController()

    @Published private(set) var devices: [DLNADevice] = []
    @Published private(set) var isSearching = false
    @Published private(set) var activeDevice: DLNADevice?
    @Published private(set) var connectingID: String?
    @Published private(set) var statusText: String?
    /// 音箱音量 0...100，未连接时为 nil。
    @Published private(set) var speakerVolume: Double?

    private weak var player: PlayerService?
    private var cancellables: Set<AnyCancellable> = []
    private var pushTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var pushGeneration = 0
    private var lastPushedTrackID: String?
    private var lastPushAt: Date?
    private var stoppedAtQueueEnd = false
    private var suppressVolumeSync = false
    private var previousLocalVolume: Float?
    private let relay = DLNARelayServer()

    // 进度跳变检测（拖动进度条 / 单曲循环回绕）的基准采样。
    private var sampleProgress: TimeInterval = 0
    private var sampleAt = Date()
    private var sampleTrackID: String?
    private var samplePlaying = false

    private init() {}

    var isCasting: Bool { activeDevice != nil }

    // MARK: 接入播放器

    func attach(player: PlayerService) {
        guard self.player !== player else { return }
        self.player = player
        cancellables.removeAll()

        player.$currentTrack
            .map { $0?.id }
            .removeDuplicates()
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.isCasting else { return }
                    self.schedulePush()
                }
            }
            .store(in: &cancellables)

        player.$isPlaying
            .removeDuplicates()
            .sink { [weak self] playing in
                Task { @MainActor in
                    self?.handlePlayingChange(playing)
                }
            }
            .store(in: &cancellables)

        player.$volume
            .dropFirst()
            .debounce(for: .milliseconds(350), scheduler: RunLoop.main)
            .sink { [weak self] volume in
                Task { @MainActor in
                    self?.handleLocalVolumeChange(volume)
                }
            }
            .store(in: &cancellables)
    }

    private func handlePlayingChange(_ playing: Bool) {
        guard isCasting, let device = activeDevice, let player = self.player,
              let track = player.currentTrack,
              lastPushedTrackID == track.id else { return }
        Task {
            if playing {
                try? await Self.soap(device: device, service: .avTransport,
                                     action: "Play",
                                     args: [("InstanceID", "0"), ("Speed", "1")])
            } else {
                try? await Self.soap(device: device, service: .avTransport,
                                     action: "Pause",
                                     args: [("InstanceID", "0")])
            }
        }
    }

    private func handleLocalVolumeChange(_ volume: Float) {
        guard isCasting, !suppressVolumeSync,
              let device = activeDevice,
              device.renderingControlURL != nil else { return }
        let target = Int((volume * 100).rounded())
        speakerVolume = Double(target)
        Task {
            try? await Self.soap(device: device, service: .renderingControl,
                                 action: "SetVolume",
                                 args: [("InstanceID", "0"), ("Channel", "Master"),
                                        ("DesiredVolume", String(target))])
        }
    }

    // MARK: 搜索设备

    func search() {
        guard !isSearching else { return }
        isSearching = true
        statusText = nil
        Task {
            let found = await Self.discover()
            var merged = found
            if let saved = Self.savedDevice(), !merged.contains(where: { $0.id == saved.id }) {
                merged.append(saved)
            }
            if let active = activeDevice, !merged.contains(where: { $0.id == active.id }) {
                merged.insert(active, at: 0)
            }
            devices = merged.sorted { a, b in
                if a.id == activeDevice?.id { return true }
                if b.id == activeDevice?.id { return false }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            isSearching = false
            if devices.isEmpty {
                statusText = "没搜到 DLNA 设备。确认音箱与手机同一 Wi-Fi，且已在小爱音箱 App 里打开「DLNA 音乐播放」；也可以在下面手动填音箱 IP。"
            }
        }
    }

    func addManualDevice(ip rawIP: String) {
        let ip = rawIP.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isIPv4(ip) else {
            statusText = "IP 格式不对，填音箱在局域网里的地址，例如 192.168.1.108。"
            return
        }
        guard !isSearching else { return }
        isSearching = true
        statusText = nil
        Task {
            let found = await Self.discover(manualIP: ip)
            isSearching = false
            guard let device = found.first else {
                statusText = "连不上 \(ip) 的 DLNA 服务。确认 IP 没填错、音箱已开「DLNA 音乐播放」，且和手机同一 Wi-Fi。"
                return
            }
            var manual = UserDefaults.standard.stringArray(forKey: "dlna.manualIPs") ?? []
            if !manual.contains(ip) {
                manual.append(ip)
                UserDefaults.standard.set(manual, forKey: "dlna.manualIPs")
            }
            if !devices.contains(where: { $0.id == device.id }) {
                devices.insert(device, at: 0)
            }
            statusText = "找到 \(device.name)，点它即可投送。"
        }
    }

    // MARK: 连接 / 断开

    func connect(to device: DLNADevice, player: PlayerService) {
        attach(player: player)
        if activeDevice?.id == device.id {
            disconnect()
            return
        }
        connectingID = device.id
        statusText = nil
        Task {
            // 先重新拉一遍描述文件：音箱 IP / 控制地址可能已经变了。
            let fresh = await Self.fetchDevice(descriptionURL: device.descriptionURL) ?? device
            do {
                _ = try await relay.start()
            } catch {
                connectingID = nil
                statusText = "手机中继服务启动失败：\(error.localizedDescription)"
                return
            }
            if let old = activeDevice {
                try? await Self.soap(device: old, service: .avTransport,
                                     action: "Stop", args: [("InstanceID", "0")])
            }
            activeDevice = fresh
            connectingID = nil
            lastPushedTrackID = nil
            stoppedAtQueueEnd = false
            UserDefaults.standard.set(fresh.descriptionURL.absoluteString, forKey: "dlna.lastDescriptionURL")
            UserDefaults.standard.set(fresh.name, forKey: "dlna.lastName")
            if !devices.contains(where: { $0.id == fresh.id }) {
                devices.insert(fresh, at: 0)
            }
            // 本机静音续播，音量滑杆改控音箱；断开时恢复本机音量。
            if previousLocalVolume == nil { previousLocalVolume = player.volume }
            player.setDLNACasting(true)
            if let volume = await Self.fetchVolume(device: fresh) {
                speakerVolume = volume
                suppressVolumeSync = true
                player.volume = Float(volume / 100)
                suppressVolumeSync = false
            }
            statusText = player.currentTrack == nil
                ? "已连接 \(fresh.name)，播放歌曲后自动投送。"
                : "正在投送到 \(fresh.name)…"
            startPolling()
            schedulePush()
        }
    }

    func disconnect(stopSpeaker: Bool = true) {
        guard let device = activeDevice else { return }
        activeDevice = nil
        speakerVolume = nil
        lastPushedTrackID = nil
        pushTask?.cancel()
        pollTask?.cancel()
        pollTask = nil
        if let player = self.player {
            player.setDLNACasting(false)
            if let previousLocalVolume = previousLocalVolume {
                suppressVolumeSync = true
                player.volume = previousLocalVolume
                suppressVolumeSync = false
            }
        }
        previousLocalVolume = nil
        statusText = "已切回本机播放。"
        if stopSpeaker {
            Task {
                try? await Self.soap(device: device, service: .avTransport,
                                     action: "Stop", args: [("InstanceID", "0")])
            }
        }
    }

    func setSpeakerVolume(_ value: Double) {
        let clamped = min(100, max(0, value))
        speakerVolume = clamped
        guard let device = activeDevice, device.renderingControlURL != nil else { return }
        if let player = self.player {
            suppressVolumeSync = true
            player.volume = Float(clamped / 100)
            suppressVolumeSync = false
        }
        Task {
            try? await Self.soap(device: device, service: .renderingControl,
                                 action: "SetVolume",
                                 args: [("InstanceID", "0"), ("Channel", "Master"),
                                        ("DesiredVolume", String(Int(clamped.rounded())))])
        }
    }

    // MARK: 推流

    private func schedulePush() {
        pushTask?.cancel()
        pushGeneration += 1
        let generation = pushGeneration
        pushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            await self?.pushCurrentTrack(generation: generation)
        }
    }

    private func pushCurrentTrack(generation: Int) async {
        guard let device = activeDevice, let player = self.player,
              let track = player.currentTrack else { return }
        // 切歌后新歌的流地址是异步解析的，等它就绪再推，避免把上一首推过去。
        var source: PlayerService.CastSource?
        for _ in 0..<40 {
            if generation != pushGeneration || activeDevice?.id != device.id { return }
            if player.currentTrack?.id != track.id { return }
            if let found = player.castSource(for: track.id) {
                source = found
                break
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        guard let source = source else {
            statusText = "没拿到《\(track.name)》的播放地址，投送失败；本机播放不受影响。"
            return
        }
        guard let localIP = Self.localIP(preferringSubnetOf: device.host) else {
            statusText = "没连上 Wi-Fi，音箱够不到手机，无法投送。"
            return
        }
        do {
            let port = try await relay.start()
            let ext = source.formatExtension
            let mime = Self.mimeType(forExtension: ext)
            let token = relay.publish(remoteURL: source.url, headers: source.headers, mimeType: mime)
            let streamURL = "http://\(localIP):\(port)/stream/\(token).\(ext)"
            let pushDuration = player.duration > 0 ? player.duration : track.durationSeconds
            let metadata = Self.didlMetadata(track: track, streamURL: streamURL,
                                             mimeType: mime, duration: pushDuration)
            try await Self.soap(device: device, service: .avTransport,
                                action: "SetAVTransportURI",
                                args: [("InstanceID", "0"),
                                       ("CurrentURI", streamURL),
                                       ("CurrentURIMetaData", metadata)])
            guard generation == pushGeneration, activeDevice?.id == device.id else { return }
            lastPushedTrackID = track.id
            lastPushAt = Date()
            stoppedAtQueueEnd = false
            resetSample()
            if player.isPlaying {
                try await Self.soap(device: device, service: .avTransport,
                                    action: "Play",
                                    args: [("InstanceID", "0"), ("Speed", "1")])
                // 音箱起播比本机晚几秒，追到本机进度上。
                let progress = player.progress
                if progress > 3 {
                    try? await Task.sleep(nanoseconds: 900_000_000)
                    guard generation == pushGeneration, activeDevice?.id == device.id,
                          player.currentTrack?.id == track.id else { return }
                    try? await Self.soap(device: device, service: .avTransport,
                                         action: "Seek",
                                         args: [("InstanceID", "0"), ("Unit", "REL_TIME"),
                                                ("Target", Self.timeString(player.progress))])
                    resetSample()
                }
                statusText = "正在 \(device.name) 播放《\(track.name)》。"
            } else {
                statusText = "已把《\(track.name)》推到 \(device.name)，点播放即可。"
            }
        } catch {
            statusText = "投送到 \(device.name) 失败：\(error.localizedDescription)。确认音箱已开「DLNA 音乐播放」且与手机同一 Wi-Fi。"
        }
    }

    // MARK: 进度 / 状态同步

    private func resetSample() {
        guard let player = self.player else { return }
        sampleProgress = player.progress
        sampleAt = Date()
        sampleTrackID = player.currentTrack?.id
        samplePlaying = player.isPlaying
    }

    private func startPolling() {
        pollTask?.cancel()
        resetSample()
        pollTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, self.isCasting else { return }
                tick += 1
                await self.pollOnce(tick: tick)
            }
        }
    }

    private func pollOnce(tick: Int) async {
        guard let device = activeDevice, let player = self.player,
              let track = player.currentTrack else { return }
        let now = Date()
        let elapsed = now.timeIntervalSince(sampleAt)
        let progress = player.progress
        defer {
            sampleProgress = progress
            sampleAt = now
            sampleTrackID = track.id
            samplePlaying = player.isPlaying
        }
        guard lastPushedTrackID == track.id else { return }

        // 队列播完本机停了，音箱却会自己单曲循环，替它停掉。
        if !player.isPlaying, player.duration > 0, progress >= player.duration - 1,
           !stoppedAtQueueEnd {
            stoppedAtQueueEnd = true
            try? await Self.soap(device: device, service: .avTransport,
                                 action: "Stop", args: [("InstanceID", "0")])
            return
        }

        // 拖进度 / 单曲循环回绕：进度与按时间推进的预期差太多就同步 Seek。
        if sampleTrackID == track.id, elapsed > 0.2 {
            let expected = samplePlaying ? sampleProgress + elapsed : sampleProgress
            if abs(progress - expected) > 3 {
                try? await Self.soap(device: device, service: .avTransport,
                                     action: "Seek",
                                     args: [("InstanceID", "0"), ("Unit", "REL_TIME"),
                                            ("Target", Self.timeString(progress))])
                return
            }
        }

        // 音箱被语音 / 按键改了音量或停了，读回来对齐。
        if tick % 5 == 0 {
            if let volume = await Self.fetchVolume(device: device),
               let current = speakerVolume, abs(volume - current) > 2 {
                speakerVolume = volume
                suppressVolumeSync = true
                player.volume = Float(volume / 100)
                suppressVolumeSync = false
            }
            if player.isPlaying,
               let info = try? await Self.soap(device: device, service: .avTransport,
                                               action: "GetTransportInfo",
                                               args: [("InstanceID", "0")]),
               let state = Self.tagValue("CurrentTransportState", in: info),
               state == "STOPPED",
               let lastPushAt = lastPushAt, now.timeIntervalSince(lastPushAt) > 12,
               player.duration <= 0 || progress < player.duration - 8 {
                statusText = "\(device.name) 已停止播放（可能被语音或按键停掉）。重新点选设备可再次投送。"
                lastPushedTrackID = nil
            }
        }
    }
}

// MARK: - 发现与 SOAP

extension DLNACastController {
    enum Service {
        case avTransport
        case renderingControl

        var type: String {
            switch self {
            case .avTransport: return "urn:schemas-upnp-org:service:AVTransport:1"
            case .renderingControl: return "urn:schemas-upnp-org:service:RenderingControl:1"
            }
        }
    }

    nonisolated static func discover(manualIP: String? = nil) async -> [DLNADevice] {
        var locations: [URL] = []
        if let manualIP = manualIP {
            locations = await ssdpLocations(targets: [manualIP], timeout: 2.5)
            if locations.isEmpty {
                // 常见描述文件地址兜底（含小爱的 9999 端口）。
                for port in [9999, 49152, 2870, 8080, 80] {
                    if let url = URL(string: "http://\(manualIP):\(port)/description.xml") {
                        locations.append(url)
                    }
                }
            }
        } else {
            var targets = ["239.255.255.250", "255.255.255.255"]
            if let local = localIPv4() {
                let parts = local.ip.split(separator: ".").map(String.init)
                if parts.count == 4 {
                    for host in 1...254 where String(host) != parts[3] {
                        targets.append("\(parts[0]).\(parts[1]).\(parts[2]).\(host)")
                    }
                }
            }
            locations = await ssdpLocations(targets: targets, timeout: 3.5)
            if let saved = UserDefaults.standard.string(forKey: "dlna.lastDescriptionURL"),
               let url = URL(string: saved) {
                locations.append(url)
            }
            for ip in UserDefaults.standard.stringArray(forKey: "dlna.manualIPs") ?? [] {
                locations.append(contentsOf: await ssdpLocations(targets: [ip], timeout: 1.2))
            }
        }
        var seen = Set<String>()
        let unique = locations.filter { seen.insert($0.absoluteString).inserted }
        var devices: [DLNADevice] = []
        await withTaskGroup(of: DLNADevice?.self) { group in
            for url in unique {
                group.addTask { await fetchDevice(descriptionURL: url) }
            }
            for await found in group {
                if let found = found, !devices.contains(where: { $0.id == found.id }) {
                    devices.append(found)
                }
            }
        }
        return devices
    }

    private nonisolated static func savedDevice() -> DLNADevice? {
        guard let raw = UserDefaults.standard.string(forKey: "dlna.lastDescriptionURL"),
              let url = URL(string: raw), let host = url.host else { return nil }
        let name = UserDefaults.standard.string(forKey: "dlna.lastName") ?? "上次的音箱"
        let base = URL(string: "http://\(host)\(url.port.map { ":\($0)" } ?? "")") ?? url
        return DLNADevice(id: "saved:\(raw)", name: name, model: nil, host: host,
                          descriptionURL: url,
                          avTransportURL: base.appendingPathComponent("AVTransport/control"),
                          renderingControlURL: base.appendingPathComponent("RenderingControl/control"))
    }

    /// SSDP M-SEARCH。阻塞式 socket 放到后台队列，收集 LOCATION。
    private nonisolated static func ssdpLocations(targets: [String], timeout: TimeInterval) async -> [URL] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: ssdpSearch(targets: targets, timeout: timeout))
            }
        }
    }

    private nonisolated static func ssdpSearch(targets: [String], timeout: TimeInterval) -> [URL] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var broadcast: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &broadcast,
                   socklen_t(MemoryLayout<Int32>.size))
        var local = sockaddr_in()
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = 0
        local.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return [] }

        let message = [
            "M-SEARCH * HTTP/1.1",
            "HOST: 239.255.255.250:1900",
            "MAN: \"ssdp:discover\"",
            "MX: 1",
            "ST: urn:schemas-upnp-org:device:MediaRenderer:1",
            "", "",
        ].joined(separator: "\r\n")
        let bytes = Array(message.utf8)
        for _ in 0..<2 {
            for target in targets {
                var addr = sockaddr_in()
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = in_port_t(1900).bigEndian
                guard inet_pton(AF_INET, target, &addr.sin_addr) == 1 else { continue }
                bytes.withUnsafeBufferPointer { buffer in
                    withUnsafePointer(to: &addr) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                            _ = sendto(fd, buffer.baseAddress, buffer.count, 0,
                                       pointer, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }
        }

        var locations: [URL] = []
        var seen = Set<String>()
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 8192)
        while Date() < deadline {
            var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let remaining = max(0, Int(deadline.timeIntervalSinceNow * 1000))
            guard poll(&pollFD, 1, Int32(remaining)) > 0 else { break }
            let count = recv(fd, &buffer, buffer.count, 0)
            guard count > 0 else { continue }
            let text = String(decoding: buffer[..<count], as: UTF8.self)
            for line in text.components(separatedBy: "\r\n") {
                let parts = line.split(separator: ":", maxSplits: 1)
                guard parts.count == 2,
                      parts[0].trimmingCharacters(in: .whitespaces).uppercased() == "LOCATION"
                else { continue }
                let raw = parts[1].trimmingCharacters(in: .whitespaces)
                if let url = URL(string: raw), seen.insert(raw).inserted {
                    locations.append(url)
                }
            }
        }
        return locations
    }

    nonisolated static func fetchDevice(descriptionURL: URL) async -> DLNADevice? {
        var request = URLRequest(url: descriptionURL)
        request.timeoutInterval = 4
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false
        else { return nil }
        let parser = DLNADescriptionParser()
        let xml = XMLParser(data: data)
        xml.delegate = parser
        guard xml.parse(), let avTransport = parser.controlURL(forServiceContaining: "AVTransport")
        else { return nil }
        let base = parser.urlBase.flatMap { URL(string: $0) } ?? descriptionURL
        func resolve(_ raw: String) -> URL? {
            URL(string: raw, relativeTo: base)?.absoluteURL
        }
        guard let avURL = resolve(avTransport), let host = descriptionURL.host else { return nil }
        let name = parser.friendlyName?.trimmingCharacters(in: .whitespaces)
        return DLNADevice(
            id: parser.udn ?? descriptionURL.absoluteString,
            name: (name?.isEmpty == false ? name! : "DLNA 设备"),
            model: parser.modelName,
            host: host,
            descriptionURL: descriptionURL,
            avTransportURL: avURL,
            renderingControlURL: parser.controlURL(forServiceContaining: "RenderingControl").flatMap(resolve))
    }

    @discardableResult
    nonisolated static func soap(device: DLNADevice, service: Service, action: String,
                                 args: [(String, String)]) async throws -> String {
        let controlURL: URL
        switch service {
        case .avTransport: controlURL = device.avTransportURL
        case .renderingControl:
            guard let url = device.renderingControlURL else {
                throw DLNAError.message("这台设备不支持音量控制")
            }
            controlURL = url
        }
        let arguments = args.map { "<\($0.0)>\(xmlEscape($0.1))</\($0.0)>" }.joined()
        let envelope = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" \
        s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">\
        <s:Body><u:\(action) xmlns:u="\(service.type)">\(arguments)</u:\(action)></s:Body></s:Envelope>
        """
        var request = URLRequest(url: controlURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 8
        request.httpBody = Data(envelope.utf8)
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(service.type)#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        let (data, response) = try await URLSession.shared.data(for: request)
        let body = String(decoding: data, as: UTF8.self)
        if let fault = tagValue("faultstring", in: body), !fault.isEmpty {
            throw DLNAError.message("音箱拒绝了操作（\(fault)）")
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw DLNAError.message("音箱返回 HTTP \(http.statusCode)")
        }
        return body
    }

    nonisolated static func fetchVolume(device: DLNADevice) async -> Double? {
        guard device.renderingControlURL != nil,
              let body = try? await soap(device: device, service: .renderingControl,
                                         action: "GetVolume",
                                         args: [("InstanceID", "0"), ("Channel", "Master")]),
              let raw = tagValue("CurrentVolume", in: body),
              let value = Double(raw) else { return nil }
        return min(100, max(0, value))
    }

    // MARK: 工具

    enum DLNAError: LocalizedError {
        case message(String)

        var errorDescription: String? {
            switch self {
            case .message(let text): return text
            }
        }
    }

    nonisolated static func isIPv4(_ text: String) -> Bool {
        var addr = in_addr()
        return inet_pton(AF_INET, text, &addr) == 1
    }

    nonisolated static func xmlEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    nonisolated static func tagValue(_ tag: String, in xml: String) -> String? {
        let pattern = "<(?:[A-Za-z0-9_-]+:)?\(tag)(?:\\s[^>]*)?>(.*?)</(?:[A-Za-z0-9_-]+:)?\(tag)>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: xml) else { return nil }
        return String(xml[range])
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated static func timeString(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    nonisolated static func mimeType(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "mp3": return "audio/mpeg"
        case "m4a", "aac", "mp4": return "audio/mp4"
        case "flac": return "audio/flac"
        case "wav": return "audio/wav"
        case "ogg": return "audio/ogg"
        case "wma": return "audio/x-ms-wma"
        default: return "audio/mpeg"
        }
    }

    nonisolated static func didlMetadata(track: MusicInfo, streamURL: String,
                                         mimeType: String, duration: TimeInterval) -> String {
        let durationAttr = duration > 0 ? " duration=\"\(timeString(duration))\"" : ""
        let art: String
        if let cover = track.img, !cover.isEmpty {
            art = "<upnp:albumArtURI>\(xmlEscape(cover))</upnp:albumArtURI>"
        } else {
            art = ""
        }
        let album = track.albumName ?? ""
        return """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" \
        xmlns:dc="http://purl.org/dc/elements/1.1/" \
        xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">\
        <item id="0" parentID="-1" restricted="1">\
        <dc:title>\(xmlEscape(track.name))</dc:title>\
        <upnp:artist>\(xmlEscape(track.singer))</upnp:artist>\
        <upnp:album>\(xmlEscape(album))</upnp:album>\
        <upnp:class>object.item.audioItem.musicTrack</upnp:class>\
        <res protocolInfo="http-get:*:\(mimeType):DLNA.ORG_OP=01;DLNA.ORG_CI=0;\
        DLNA.ORG_FLAGS=01700000000000000000000000000000"\(durationAttr)>\
        \(xmlEscape(streamURL))</res>\(art)</item></DIDL-Lite>
        """
    }

    /// 本机局域网 IPv4（优先 en0 / 私网地址）。
    nonisolated static func localIPv4() -> (ip: String, netmask: String)? {
        let all = ipv4Interfaces()
        let picked = all.first(where: { $0.name == "en0" }) ?? all.first
        return picked.map { (ip: $0.ip, netmask: $0.netmask) }
    }

    /// 挑与音箱同网段的本机 IP，音箱才够得到中继地址。
    nonisolated static func localIP(preferringSubnetOf host: String) -> String? {
        let all = ipv4Interfaces()
        let hostPrefix = host.split(separator: ".").prefix(3).joined(separator: ".")
        if let match = all.first(where: {
            $0.ip.split(separator: ".").prefix(3).joined(separator: ".") == hostPrefix
        }) {
            return match.ip
        }
        return localIPv4()?.ip
    }

    private nonisolated static func ipv4Interfaces() -> [(name: String, ip: String, netmask: String)] {
        var result: [(String, String, String)] = []
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return [] }
        defer { freeifaddrs(interfaces) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let address = current.pointee.ifa_addr,
                  address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            func string(from sockaddr: UnsafeMutablePointer<sockaddr>?) -> String? {
                guard let sockaddr = sockaddr else { return nil }
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let ok = getnameinfo(sockaddr, socklen_t(MemoryLayout<sockaddr_in>.size),
                                     &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                return ok == 0 ? String(cString: host) : nil
            }
            guard let ip = string(from: address) else { continue }
            let name = String(cString: current.pointee.ifa_name)
            let netmask = string(from: current.pointee.ifa_netmask) ?? "255.255.255.0"
            let isPrivate = ip.hasPrefix("192.168.") || ip.hasPrefix("10.")
                || (ip.hasPrefix("172.") && (16...31).contains(Int(ip.split(separator: ".").dropFirst().first ?? "") ?? 0))
            if isPrivate {
                result.append((name, ip, netmask))
            }
        }
        return result
    }
}

/// 设备描述 XML 解析：名字、型号、UDN、URLBase 与各服务 controlURL。
private final class DLNADescriptionParser: NSObject, XMLParserDelegate {
    private(set) var friendlyName: String?
    private(set) var modelName: String?
    private(set) var udn: String?
    private(set) var urlBase: String?
    private var services: [(type: String, control: String)] = []
    private var currentText = ""
    private var inService = false
    private var serviceType = ""
    private var serviceControl = ""

    func controlURL(forServiceContaining keyword: String) -> String? {
        services.first(where: { $0.type.contains(keyword) })?.control
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        let short = elementName.components(separatedBy: ":").last ?? elementName
        currentText = ""
        if short == "service" {
            inService = true
            serviceType = ""
            serviceControl = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let name = elementName.components(separatedBy: ":").last ?? elementName
        let value = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "friendlyName": if friendlyName == nil { friendlyName = value }
        case "modelName": if modelName == nil { modelName = value }
        case "UDN": if udn == nil { udn = value }
        case "URLBase": urlBase = value
        case "serviceType" where inService: serviceType = value
        case "controlURL" where inService: serviceControl = value
        case "service":
            if inService, !serviceType.isEmpty, !serviceControl.isEmpty {
                services.append((serviceType, serviceControl))
            }
            inService = false
        default: break
        }
        currentText = ""
    }
}

// MARK: - 手机中继 HTTP 服务
//
// 音箱只认 http 地址；在线流由手机转发（顺带补上自定义请求头）。
// 小爱取流固定带 Range、会断开再带新 Range 续取、还会探文件尾部算时长，
// 所以 206 + Content-Range 必须做对，否则表现为「连上了没声音、进度不动」。

final class DLNARelayServer {
    struct Item {
        let remoteURL: URL
        let headers: [String: String]
        let mimeType: String
    }

    private let queue = DispatchQueue(label: "com.xiaoai.jukebox.dlna.relay", qos: .userInitiated)
    private var listener: NWListener?
    private var readyPort: UInt16?
    private var items: [String: Item] = [:]
    private var itemOrder: [String] = []
    private var proxies: [ObjectIdentifier: DLNAProxySession] = [:]
    private let lock = NSLock()

    func start() async throws -> UInt16 {
        lock.lock()
        let existing = readyPort
        lock.unlock()
        if let existing = existing { return existing }
        let listener = try NWListener(using: .tcp)
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        self.listener = listener
        return try await withCheckedThrowingContinuation { continuation in
            let box = RelayResumeBox()
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let port = listener.port, box.claim() {
                        self?.lock.lock()
                        self?.readyPort = port.rawValue
                        self?.lock.unlock()
                        continuation.resume(returning: port.rawValue)
                    }
                case .failed(let error):
                    if box.claim() {
                        continuation.resume(throwing: error)
                    }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    private final class RelayResumeBox {
        private var claimed = false
        private let lock = NSLock()

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if claimed { return false }
            claimed = true
            return true
        }
    }

    func publish(remoteURL: URL, headers: [String: String], mimeType: String) -> String {
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        lock.lock()
        items[token] = Item(remoteURL: remoteURL, headers: headers, mimeType: mimeType)
        itemOrder.append(token)
        // 保留最近几首，音箱切歌瞬间还在取上一首时不至于 404。
        while itemOrder.count > 6 {
            items.removeValue(forKey: itemOrder.removeFirst())
        }
        lock.unlock()
        return token
    }

    private func item(forToken token: String) -> Item? {
        lock.lock()
        defer { lock.unlock() }
        return items[token]
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(connection, buffer: Data())
    }

    private func receiveRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) {
            [weak self] data, _, isComplete, error in
            guard let self = self else { connection.cancel(); return }
            var buffer = buffer
            if let data = data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
                self.serve(connection, head: head)
            } else if isComplete || error != nil || buffer.count > 65536 {
                connection.cancel()
            } else {
                self.receiveRequest(connection, buffer: buffer)
            }
        }
    }

    private func serve(_ connection: NWConnection, head: String) {
        let lines = head.components(separatedBy: "\r\n")
        guard let first = lines.first else { connection.cancel(); return }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { connection.cancel(); return }
        let method = String(parts[0]).uppercased()
        let path = String(parts[1])
        var rangeHeader: String?
        for line in lines.dropFirst() {
            let pair = line.split(separator: ":", maxSplits: 1)
            guard pair.count == 2 else { continue }
            if pair[0].trimmingCharacters(in: .whitespaces).lowercased() == "range" {
                rangeHeader = pair[1].trimmingCharacters(in: .whitespaces)
            }
        }
        // /stream/<token>.<ext>
        let token = path.split(separator: "/").dropFirst().first
            .map { String($0).split(separator: ".").first.map(String.init) ?? "" } ?? ""
        guard let item = item(forToken: token) else {
            send(connection, status: "404 Not Found", headers: [:], body: Data())
            return
        }
        let range = Self.parseRange(rangeHeader)
        let proxy = DLNAProxySession(connection: connection, item: item,
                                     remoteURL: item.remoteURL, range: range,
                                     headOnly: method == "HEAD") { [weak self] session in
            self?.lock.lock()
            self?.proxies.removeValue(forKey: ObjectIdentifier(session))
            self?.lock.unlock()
        }
        lock.lock()
        proxies[ObjectIdentifier(proxy)] = proxy
        lock.unlock()
        proxy.start()
    }

    /// 解析 `Range: bytes=start-end`，返回 (start, end?)。start < 0 表示后缀范围。
    static func parseRange(_ header: String?) -> (start: Int64, end: Int64?)? {
        guard let header = header, header.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = header.dropFirst("bytes=".count)
            .split(separator: ",").first.map(String.init) ?? ""
        let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2 else { return nil }
        if bounds[0].isEmpty {
            guard let count = Int64(bounds[1]), count > 0 else { return nil }
            return (-count, nil)
        }
        guard let start = Int64(bounds[0]), start >= 0 else { return nil }
        let end = bounds[1].isEmpty ? nil : Int64(bounds[1])
        return (start, end)
    }

    static func dlnaHeaders(mimeType: String) -> [String: String] {
        [
            "Content-Type": mimeType,
            "Accept-Ranges": "bytes",
            "Connection": "close",
            "transferMode.dlna.org": "Streaming",
            "contentFeatures.dlna.org":
                "DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000",
        ]
    }

    private func send(_ connection: NWConnection, status: String,
                      headers: [String: String], body: Data) {
        var headers = headers
        headers["Content-Length"] = String(body.count)
        headers["Connection"] = "close"
        var payload = Self.responseHead(status: status, headers: headers)
        payload.append(body)
        connection.send(content: payload, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
    }

    static func responseHead(status: String, headers: [String: String]) -> Data {
        var text = "HTTP/1.1 \(status)\r\n"
        for (key, value) in headers.sorted(by: { $0.key < $1.key }) {
            text += "\(key): \(value)\r\n"
        }
        text += "\r\n"
        return Data(text.utf8)
    }
}

/// 在线流转发：把音箱的 Range 原样转给上游，上游不支持 Range 时自己跳过 / 截断，
/// 始终给音箱回它要的那一段。
private final class DLNAProxySession: NSObject, URLSessionDataDelegate {
    private let connection: NWConnection
    private let item: DLNARelayServer.Item
    private let remoteURL: URL
    private let range: (start: Int64, end: Int64?)?
    private let headOnly: Bool
    private let onFinish: (DLNAProxySession) -> Void
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var skipRemaining: Int64 = 0
    private var bytesRemaining: Int64?
    private var finished = false

    init(connection: NWConnection, item: DLNARelayServer.Item, remoteURL: URL,
         range: (start: Int64, end: Int64?)?, headOnly: Bool,
         onFinish: @escaping (DLNAProxySession) -> Void) {
        self.connection = connection
        self.item = item
        self.remoteURL = remoteURL
        self.range = range
        self.headOnly = headOnly
        self.onFinish = onFinish
    }

    func start() {
        var request = URLRequest(url: remoteURL)
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalCacheData
        for (key, value) in item.headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(
                "Mozilla/5.0 (iPhone; CPU iPhone OS 15_0 like Mac OS X) "
                    + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/15.0 Mobile/15E148 Safari/604.1",
                forHTTPHeaderField: "User-Agent")
        }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let range = range {
            if range.start < 0 {
                request.setValue("bytes=\(range.start)-", forHTTPHeaderField: "Range")
            } else if let end = range.end {
                request.setValue("bytes=\(range.start)-\(end)", forHTTPHeaderField: "Range")
            } else {
                request.setValue("bytes=\(range.start)-", forHTTPHeaderField: "Range")
            }
        }
        if headOnly { request.httpMethod = "HEAD" }
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: queue)
        self.session = session
        task = session.dataTask(with: request)
        task?.resume()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            fail()
            completionHandler(.cancel)
            return
        }
        guard (200..<300).contains(http.statusCode) else {
            fail()
            completionHandler(.cancel)
            return
        }
        let total = http.expectedContentLength
        var headers = DLNARelayServer.dlnaHeaders(mimeType: item.mimeType)
        var status = "200 OK"
        if http.statusCode == 206 {
            status = "206 Partial Content"
            if let contentRange = http.value(forHTTPHeaderField: "Content-Range") {
                headers["Content-Range"] = contentRange
            }
            if total > 0 { headers["Content-Length"] = String(total) }
            if let range = range, let end = range.end, range.start >= 0 {
                bytesRemaining = end - range.start + 1
            }
        } else if let range = range, total > 0 {
            // 上游忽略了 Range，自己切。
            let start = range.start < 0 ? max(0, total + range.start) : range.start
            let end = min(range.end ?? (total - 1), total - 1)
            guard start < total else {
                fail(status: "416 Range Not Satisfiable",
                     headers: ["Content-Range": "bytes */\(total)"])
                completionHandler(.cancel)
                return
            }
            status = "206 Partial Content"
            headers["Content-Range"] = "bytes \(start)-\(end)/\(total)"
            headers["Content-Length"] = String(end - start + 1)
            skipRemaining = start
            bytesRemaining = end - start + 1
        } else if total > 0 {
            headers["Content-Length"] = String(total)
        }
        let head = DLNARelayServer.responseHead(status: status, headers: headers)
        connection.send(content: head, isComplete: headOnly,
                        completion: .contentProcessed { [weak self] _ in
                            if self?.headOnly == true { self?.finish() }
                        })
        completionHandler(headOnly ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        var chunk = data
        if skipRemaining > 0 {
            if Int64(chunk.count) <= skipRemaining {
                skipRemaining -= Int64(chunk.count)
                return
            }
            chunk = Data(chunk.dropFirst(Int(skipRemaining)))
            skipRemaining = 0
        }
        if let remaining = bytesRemaining {
            if remaining <= 0 { return }
            if Int64(chunk.count) > remaining {
                chunk = Data(chunk.prefix(Int(remaining)))
            }
            bytesRemaining = remaining - Int64(chunk.count)
        }
        let isLast = bytesRemaining == 0
        connection.send(content: chunk, isComplete: isLast,
                        completion: .contentProcessed { [weak self] error in
                            if error != nil || isLast {
                                self?.task?.cancel()
                                self?.finish()
                            }
                        })
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        finish()
    }

    private func fail(status: String = "502 Bad Gateway",
                      headers: [String: String] = [:]) {
        var headers = headers
        headers["Content-Length"] = "0"
        headers["Connection"] = "close"
        let head = DLNARelayServer.responseHead(status: status, headers: headers)
        connection.send(content: head, isComplete: true,
                        completion: .contentProcessed { [weak self] _ in self?.finish() })
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        connection.cancel()
        session?.invalidateAndCancel()
        onFinish(self)
    }
}
