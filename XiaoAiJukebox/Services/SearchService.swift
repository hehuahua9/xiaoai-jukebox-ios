import Foundation

/// 多平台搜歌，接口与 ~/workspace/xiaoai-jukebox/lib/search.js 对齐。
enum SearchService {
    private static let userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36"
    private static let qualityOrder = ["flac24bit", "flac", "320k", "192k", "128k"]

    static func search(platform: SearchPlatform, keyword: String, limit: Int = 30) async throws -> [MusicInfo] {
        switch platform {
        case .wy:
            return try await searchWy(keyword: keyword, limit: limit)
        case .kw:
            return try await searchKw(keyword: keyword, limit: limit)
        case .tx:
            return try await searchTx(keyword: keyword, limit: limit)
        case .kg:
            return try await searchKg(keyword: keyword, limit: limit)
        }
    }

    // MARK: - 网络

    private static func fetchJson(_ urlString: String,
                                  method: String = "GET",
                                  headers: [String: String] = [:],
                                  body: Data? = nil) async throws -> [String: Any] {
        guard let url = URL(string: urlString) else {
            throw UserFacingError("搜索地址无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 12
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.httpBody = body
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw UserFacingError("搜索请求失败：\(error.localizedDescription)")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else {
            throw UserFacingError("搜索接口返回非 JSON (HTTP \(status))")
        }
        return dict
    }

    // MARK: - 网易云 wy

    private static func searchWy(keyword: String, limit: Int) async throws -> [MusicInfo] {
        let url = "https://music.163.com/api/cloudsearch/pc?s=\(keyword.urlEncoded)&type=1&limit=\(limit)&offset=0&total=true"
        let data = try await fetchJson(url, headers: ["Referer": "https://music.163.com/"])
        let result = data["result"] as? [String: Any]
        let songs = result?["songs"] as? [[String: Any]] ?? []
        return songs.compactMap { s in
            var qualitys = ["128k"]
            if isTruthy(s["h"]) || isTruthy(s["hr"]) { qualitys.append("320k") }
            if isTruthy(s["sq"]) { qualitys.append("flac") }
            if isTruthy(s["hr"]) { qualitys.append("flac24bit") }
            let artists = s["ar"] as? [[String: Any]] ?? []
            let singer = artists.compactMap { $0["name"] as? String }.joined(separator: "、")
            let album = s["al"] as? [String: Any]
            let dt = toDouble(s["dt"]) / 1000
            return MusicInfo(
                name: stringValue(s["name"]),
                singer: singer,
                source: "wy",
                songmid: stringValue(s["id"]),
                albumName: album?["name"] as? String,
                albumId: optionalString(album?["id"]),
                interval: fmtInterval(dt),
                img: album?["picUrl"] as? String,
                types: typesFrom(qualitys),
                hash: nil,
                strMediaMid: nil,
                copyrightId: nil
            )
        }
    }

    // MARK: - 酷我 kw

    private static func searchKw(keyword: String, limit: Int) async throws -> [MusicInfo] {
        let url = "https://search.kuwo.cn/r.s?client=kt&all=\(keyword.urlEncoded)"
            + "&pn=0&rn=\(limit)&uid=794762570&ver=kwplayer_ar_9.2.2.1&vipver=1&show_copyright_off=1&newver=1"
            + "&ft=music&cluster=0&strategy=2012&encoding=utf8&rformat=json&vermerge=1&mobi=1&issubtitle=1"
        let data = try await fetchJson(url)
        let list = data["abslist"] as? [[String: Any]] ?? []
        return list.compactMap { s in
            var qualitys = ["128k"]
            let nInfo = stringValue(s["N_MINFO"])
            if nInfo.range(of: "level:hh|bitrate:320", options: .regularExpression) != nil {
                qualitys.append("320k")
            }
            if nInfo.range(of: "level:ff|format:flac", options: .regularExpression) != nil {
                qualitys.append("flac")
            }
            if nInfo.range(of: "level:zp", options: .regularExpression) != nil {
                qualitys.append("flac24bit")
            }
            let songmid = stringValue(s["MUSICRID"]).replacingOccurrences(of: "MUSIC_", with: "")
            let picShort = stringValue(s["web_albumpic_short"])
            let img = picShort.isEmpty ? nil : "https://img4.kuwo.cn/star/albumcover/\(picShort)"
            return MusicInfo(
                name: decodeName(s["SONGNAME"]),
                singer: decodeName(s["ARTIST"]),
                source: "kw",
                songmid: songmid,
                albumName: decodeName(s["ALBUM"]),
                albumId: optionalString(s["ALBUMID"]),
                interval: fmtInterval(toDouble(s["DURATION"])),
                img: img,
                types: typesFrom(qualitys),
                hash: nil,
                strMediaMid: nil,
                copyrightId: nil
            )
        }
    }

    // MARK: - QQ音乐 tx

    private static func searchTx(keyword: String, limit: Int) async throws -> [MusicInfo] {
        var rawList: [[String: Any]] = []
        let url = "https://c.y.qq.com/soso/fcgi-bin/client_search_cp?ct=24&qqmusic_ver=1298&new_json=1"
            + "&remoteplace=txt.yqq.song&t=0&aggr=1&cr=1&catZhida=1&lossless=0&flag_qc=0"
            + "&p=1&n=\(limit)&w=\(keyword.urlEncoded)&g_tk=5381&loginUin=0&hostUin=0&format=json"
            + "&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0"
        if let data = try? await fetchJson(url, headers: ["Referer": "https://y.qq.com/"]),
           let song = (data["data"] as? [String: Any])?["song"] as? [String: Any],
           let list = song["list"] as? [[String: Any]] {
            rawList = list
        }
        if rawList.isEmpty {
            let payload: [String: Any] = [
                "comm": ["ct": 24, "cv": 0],
                "req_1": [
                    "method": "DoSearchForQQMusicDesktop",
                    "module": "music.search.SearchCgiService",
                    "param": [
                        "num_per_page": limit,
                        "page_num": 1,
                        "query": keyword,
                        "search_type": 0,
                    ],
                ],
            ]
            let body = try JSONSerialization.data(withJSONObject: payload)
            let data = try await fetchJson(
                "https://u.y.qq.com/cgi-bin/musicu.fcg",
                method: "POST",
                headers: ["Content-Type": "application/json", "Referer": "https://y.qq.com/"],
                body: body
            )
            let req1 = data["req_1"] as? [String: Any]
            let bodyDict = (req1?["data"] as? [String: Any])?["body"] as? [String: Any]
            let songDict = bodyDict?["song"] as? [String: Any]
            let list = songDict?["list"] as? [[String: Any]] ?? []
            rawList = list.map { item in
                var copy = item
                if copy["name"] == nil || (copy["name"] as? String)?.isEmpty == true {
                    copy["name"] = copy["title"]
                }
                return copy
            }
        }
        if rawList.isEmpty {
            throw UserFacingError("QQ音乐搜索无结果（当前网络 IP 可能被地区限制，先用网易云/酷我/酷狗）")
        }
        return rawList.compactMap { s in
            var qualitys = ["128k"]
            let file = s["file"] as? [String: Any] ?? [:]
            if isTruthy(file["size_320mp3"]) { qualitys.append("320k") }
            if isTruthy(file["size_flac"]) { qualitys.append("flac") }
            if isTruthy(file["size_hires"]) { qualitys.append("flac24bit") }
            let singers = s["singer"] as? [[String: Any]] ?? []
            let singer = singers.compactMap { $0["name"] as? String }.joined(separator: "、")
            let album = s["album"] as? [String: Any]
            let albumMid = album?["mid"] as? String
            let img = albumMid.map { "https://y.gtimg.cn/music/photo_new/T002R500x500M000\($0).jpg" }
            return MusicInfo(
                name: stringValue(s["name"]),
                singer: singer,
                source: "tx",
                songmid: stringValue(s["mid"]),
                albumName: album?["name"] as? String,
                albumId: albumMid,
                interval: fmtInterval(toDouble(s["interval"])),
                img: img,
                types: typesFrom(qualitys),
                hash: nil,
                strMediaMid: optionalString(file["media_mid"]),
                copyrightId: nil
            )
        }
    }

    // MARK: - 酷狗 kg

    private static func searchKg(keyword: String, limit: Int) async throws -> [MusicInfo] {
        let url = "https://songsearch.kugou.com/song_search_v2?keyword=\(keyword.urlEncoded)"
            + "&page=1&pagesize=\(limit)&userid=-1&clientver=&platform=WebFilter&tag=em&filter=2&iscorrection=1&privilege_filter=0"
        let data = try await fetchJson(url)
        let inner = data["data"] as? [String: Any]
        let list = inner?["lists"] as? [[String: Any]] ?? []
        return list.compactMap { s in
            var qualitys = ["128k"]
            if isTruthy(s["HQFileHash"]) { qualitys.append("320k") }
            if isTruthy(s["SQFileHash"]) { qualitys.append("flac") }
            if isTruthy(s["ResFileHash"]) { qualitys.append("flac24bit") }
            let rawImage = s["Image"] as? String
            let img = rawImage?.replacingOccurrences(of: "{size}", with: "400")
            return MusicInfo(
                name: stripTags(s["SongName"]),
                singer: stripTags(s["SingerName"]),
                source: "kg",
                songmid: stringValue(s["Audioid"]),
                albumName: stripTags(s["AlbumName"]),
                albumId: optionalString(s["AlbumID"]),
                interval: fmtInterval(toDouble(s["Duration"])),
                img: img,
                types: typesFrom(qualitys),
                hash: optionalString(s["FileHash"]),
                strMediaMid: nil,
                copyrightId: nil
            )
        }
    }

    // MARK: - 工具

    private static func fmtInterval(_ sec: Double) -> String? {
        let rounded = sec.rounded()
        guard rounded != 0, rounded.isFinite else { return nil }
        let total = Int(rounded)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    private static func typesFrom(_ qualitys: [String]) -> [MusicInfo.MusicType] {
        qualityOrder.filter { qualitys.contains($0) }.map { MusicInfo.MusicType(type: $0, size: nil) }
    }

    private static func decodeName(_ value: Any?) -> String {
        let raw = stringValue(value)
        if raw.isEmpty { return "" }
        let plusFixed = raw.replacingOccurrences(of: "+", with: " ")
        return plusFixed.removingPercentEncoding ?? raw
    }

    private static func stripTags(_ value: Any?) -> String {
        stringValue(value).replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
    }

    private static func optionalString(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        return stringValue(value)
    }

    private static func stringValue(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "" }
        if let string = value as? String { return string }
        if let number = value as? NSNumber {
            let double = number.doubleValue
            if double == double.rounded(), abs(double) < 1e15 {
                return String(format: "%.0f", double)
            }
            return number.stringValue
        }
        return String(describing: value)
    }

    private static func toDouble(_ value: Any?) -> Double {
        guard let value, !(value is NSNull) else { return 0 }
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String { return Double(string) ?? 0 }
        return 0
    }

    private static func isTruthy(_ value: Any?) -> Bool {
        guard let value, !(value is NSNull) else { return false }
        if let number = value as? NSNumber { return number.doubleValue != 0 }
        if let string = value as? String { return !string.isEmpty }
        if let bool = value as? Bool { return bool }
        return false
    }
}

extension String {
    /// 对应 JS 的 encodeURIComponent。
    var urlEncoded: String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
        return addingPercentEncoding(withAllowedCharacters: allowed) ?? self
    }
}
