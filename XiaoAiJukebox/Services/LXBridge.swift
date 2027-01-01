import Foundation
import JavaScriptCore
import CommonCrypto
import Security
import Compression

// MARK: - LX 音源运行时（JavaScriptCore）
//
// 兼容面与旧服务器版 lib/lx-runtime.js 对齐：
//   globalThis.lx / window.lx，EVENT_NAMES、on/send、request、utils.crypto/buffer/zlib
// 每个音源独立 JSContext，所有 JS 访问（求值、回调、定时器、网络返回）都串行在
// LXSourceRuntime.sharedQueue 上，保证不会跨线程碰 JSContext。

/// 加载结果快照，供 SourceStore 展示与筛选。
struct LXLoadSnapshot {
    let meta: SourceMeta
    let sources: [String: SourceCapability]
    let hasHandler: Bool
    let error: String?
}

/// LX 运行时只读元信息解析（@name / @version / @author / @description / @homepage）。
enum LXMetaParser {
    static func parse(_ code: String) -> SourceMeta {
        var meta = SourceMeta()
        let prefix = String(code.prefix(4000))
        meta.name = match("name", in: prefix) ?? "未命名音源"
        meta.description = match("description", in: prefix) ?? ""
        meta.version = match("version", in: prefix) ?? ""
        meta.author = match("author", in: prefix) ?? ""
        meta.homepage = match("homepage", in: prefix) ?? ""
        return meta
    }

    private static func match(_ key: String, in text: String) -> String? {
        let pattern = "@" + key + "\\s+(.+)"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges > 1 else { return nil }
        var value = ns.substring(with: m.range(at: 1))
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let end = value.range(of: "*/") {
            value = String(value[..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return value
    }
}

/// 将 Swift 字符串编码成 JS 字符串字面量（两侧带引号）。
func lxJSStringLiteral(_ string: String) -> String {
    if let data = try? JSONEncoder().encode([string]),
       let text = String(data: data, encoding: .utf8),
       text.count >= 2 {
        var literal = String(text.dropFirst().dropLast())
        literal = literal.replacingOccurrences(of: "\u{2028}", with: "\\u2028")
        literal = literal.replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        return literal
    }
    return "\"\""
}

private final class LXStringBox {
    var value: String?
}

private final class LXResumeBox {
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

// MARK: - 本地密码学 / 压缩实现

enum LXOps {
    static func md5Hex(_ text: String) -> String {
        let data = Data(text.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { ptr in
            _ = CC_MD5(ptr.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func randomBytesBase64(_ count: Int) -> String {
        let size = max(0, count)
        var bytes = [UInt8](repeating: 0, count: size)
        if size > 0 {
            _ = SecRandomCopyBytes(kSecRandomDefault, size, &bytes)
        }
        return Data(bytes).base64EncodedString()
    }

    static func aesEncrypt(inputBase64: String, mode: String,
                           keyBase64: String, ivBase64: String) -> String {
        guard let input = Data(base64Encoded: inputBase64),
              let keyData = Data(base64Encoded: keyBase64) else {
            return "ERR:Invalid AES input"
        }
        let lower = mode.lowercased()
        let isECB = lower.contains("ecb")
        var options = CCOptions(kCCOptionPKCS7Padding)
        if isECB { options |= CCOptions(kCCOptionECBMode) }

        let keyBytes = [UInt8](keyData)
        guard keyBytes.count == 16 || keyBytes.count == 24 || keyBytes.count == 32 else {
            return "ERR:Invalid AES key length (\(keyBytes.count))"
        }
        var ivBytes = [UInt8](repeating: 0, count: 16)
        if !isECB {
            let ivData = Data(base64Encoded: ivBase64) ?? Data()
            let rawIV = [UInt8](ivData)
            for (index, byte) in rawIV.enumerated() where index < 16 {
                ivBytes[index] = byte
            }
        }
        let inputBytes = [UInt8](input)
        let outputCapacity = inputBytes.count + kCCBlockSizeAES128
        var output = [UInt8](repeating: 0, count: outputCapacity)
        var outputLength = 0
        let keyLength = keyBytes.count
        let inputLength = inputBytes.count

        let status: CCCryptorStatus = keyBytes.withUnsafeBytes { keyPtr in
            inputBytes.withUnsafeBytes { inPtr in
                ivBytes.withUnsafeBytes { ivPtr in
                    output.withUnsafeMutableBufferPointer { outPtr in
                        CCCrypt(CCOperation(kCCEncrypt),
                                CCAlgorithm(kCCAlgorithmAES),
                                options,
                                keyPtr.baseAddress,
                                keyLength,
                                isECB ? nil : ivPtr.baseAddress,
                                inPtr.baseAddress,
                                inputLength,
                                outPtr.baseAddress,
                                outputCapacity,
                                &outputLength)
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            return "ERR:AES encrypt failed (\(status))"
        }
        let result = Data(output.prefix(outputLength))
        return "OK:" + result.base64EncodedString()
    }

    static func rsaEncrypt(inputBase64: String, publicKey: String) -> String {
        guard let input = Data(base64Encoded: inputBase64) else {
            return "ERR:Invalid RSA input"
        }
        var pem = publicKey
        if !pem.contains("BEGIN") {
            pem = "-----BEGIN PUBLIC KEY-----\n\(pem)\n-----END PUBLIC KEY-----"
        }
        let body = pem
            .components(separatedBy: .newlines)
            .filter { !$0.contains("-----") }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let der = Data(base64Encoded: body) else {
            return "ERR:Invalid RSA key"
        }
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPublic,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(der as CFData, attributes as CFDictionary, &error) else {
            return "ERR:Invalid RSA key"
        }
        guard let encrypted = SecKeyCreateEncryptedData(key, .rsaEncryptionPKCS1, input as CFData, &error) else {
            let message: String
            if let error = error {
                message = (error.takeRetainedValue() as Error).localizedDescription
            } else {
                message = "RSA encrypt failed"
            }
            return "ERR:" + message
        }
        return "OK:" + (encrypted as Data).base64EncodedString()
    }

    static func zlibTransform(inputBase64: String, deflate: Bool) -> String {
        guard let data = Data(base64Encoded: inputBase64) else {
            return "ERR:Invalid zlib input"
        }
        let output: Data?
        if deflate {
            output = deflateZlib(data)
        } else {
            output = inflateZlib(data)
        }
        guard let result = output else {
            return "ERR:zlib \(deflate ? "deflate" : "inflate") failed"
        }
        return "OK:" + result.base64EncodedString()
    }

    private static func rawInflate(_ data: Data) -> Data? {
        guard !data.isEmpty else { return Data() }
        var capacity = max(4096, data.count * 4)
        let bytes = [UInt8](data)
        for _ in 0..<6 {
            var out = [UInt8](repeating: 0, count: capacity)
            let decoded = bytes.withUnsafeBufferPointer { src -> Int in
                guard let srcBase = src.baseAddress else { return 0 }
                return out.withUnsafeMutableBufferPointer { dst -> Int in
                    guard let dstBase = dst.baseAddress else { return 0 }
                    return compression_decode_buffer(dstBase, capacity, srcBase, bytes.count, nil, COMPRESSION_ZLIB)
                }
            }
            if decoded > 0 {
                return Data(out.prefix(decoded))
            }
            if capacity >= 16 * 1024 * 1024 { break }
            capacity *= 4
        }
        // 最后再试一次直接兜底（可能恰好是空输出或容量极限）
        return nil
    }

    private static func inflateZlib(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        if bytes.count > 6, (bytes[0] & 0x0F) == 8,
           ((Int(bytes[0]) << 8) + Int(bytes[1])) % 31 == 0 {
            let stripped = Data(bytes[2..<(bytes.count - 4)])
            if let decoded = rawInflate(stripped) { return decoded }
        }
        if let decoded = rawInflate(data) { return decoded }
        return nil
    }

    private static func rawDeflate(_ data: Data) -> Data? {
        guard !data.isEmpty else { return Data() }
        var capacity = data.count + data.count / 2 + 64
        let bytes = [UInt8](data)
        for _ in 0..<5 {
            var out = [UInt8](repeating: 0, count: capacity)
            let encoded = bytes.withUnsafeBufferPointer { src -> Int in
                guard let srcBase = src.baseAddress else { return 0 }
                return out.withUnsafeMutableBufferPointer { dst -> Int in
                    guard let dstBase = dst.baseAddress else { return 0 }
                    return compression_encode_buffer(dstBase, capacity, srcBase, bytes.count, nil, COMPRESSION_ZLIB)
                }
            }
            if encoded > 0 {
                return Data(out.prefix(encoded))
            }
            capacity *= 2
        }
        return nil
    }

    private static func deflateZlib(_ data: Data) -> Data? {
        guard let raw = rawDeflate(data) else { return nil }
        var out = Data([0x78, 0x9C])
        out.append(raw)
        let checksum = adler32(data)
        out.append(contentsOf: [
            UInt8(truncatingIfNeeded: checksum >> 24),
            UInt8(truncatingIfNeeded: checksum >> 16),
            UInt8(truncatingIfNeeded: checksum >> 8),
            UInt8(truncatingIfNeeded: checksum),
        ])
        return out
    }

    private static func adler32(_ data: Data) -> UInt32 {
        var a: UInt32 = 1
        var b: UInt32 = 0
        for byte in data {
            a = (a + UInt32(byte)) % 65521
            b = (b + a) % 65521
        }
        return (b << 16) | a
    }
}

// MARK: - LXSourceRuntime

final class LXSourceRuntime {
    /// 所有 JSContext 访问共用的专用串行队列。
    static let sharedQueue = DispatchQueue(label: "com.xiaoai.jukebox.lx.runtime", qos: .userInitiated)

    let sourceID: String
    let meta: SourceMeta
    private let code: String
    private let queue = LXSourceRuntime.sharedQueue

    // 以下状态只在 queue 上访问
    private var context: JSContext?
    private var exceptionBox = LXStringBox()
    private var loadError: String?
    private var activeTimers: [Int: (delayMs: Double, repeats: Bool)] = [:]
    private var activeRequests: [Int: (task: URLSessionDataTask, timeout: Double)] = [:]
    private var pendingCallbacks: [Int: (Result<URL, Error>) -> Void] = [:]
    private var callSeq = 0

    init(id: String, code: String, meta: SourceMeta) {
        self.sourceID = id
        self.code = code
        self.meta = meta
    }

    deinit {
        // 正常情况下 unload() 已经在队列上清空了 context；这里只做兜底取消。
        activeRequests.values.forEach { $0.task.cancel() }
    }

    // MARK: 加载

    func load() async -> LXLoadSnapshot {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: LXLoadSnapshot(meta: SourceMeta(), sources: [:], hasHandler: false, error: "音源已释放"))
                    return
                }
                continuation.resume(returning: self.loadOnQueue())
            }
        }
    }

    private func loadOnQueue() -> LXLoadSnapshot {
        cleanupContextOnQueue()
        loadError = nil

        guard let ctx = JSContext() else {
            loadError = "无法创建 JavaScript 上下文"
            return LXLoadSnapshot(meta: meta, sources: [:], hasHandler: false, error: loadError)
        }
        let box = LXStringBox()
        exceptionBox = box
        ctx.exceptionHandler = { _, exception in
            box.value = exception?.toString() ?? "JavaScript 异常"
        }
        context = ctx
        installNativeBridge(in: ctx)

        box.value = nil
        _ = ctx.evaluateScript(LXBootstrap.script, withSourceURL: URL(string: "lx-bootstrap.js"))
        if let error = box.value {
            loadError = error
            return LXLoadSnapshot(meta: meta, sources: [:], hasHandler: false, error: loadError)
        }

        let metaData = (try? JSONEncoder().encode(meta)) ?? Data()
        let metaJSON = String(data: metaData, encoding: .utf8) ?? "{}"
        let initJS = "globalThis.__lxInit(\(lxJSStringLiteral(sourceID)), \(lxJSStringLiteral(metaJSON)), \(lxJSStringLiteral(code)));"
        box.value = nil
        _ = ctx.evaluateScript(initJS, withSourceURL: URL(string: "lx-init.js"))
        if let error = box.value {
            loadError = error
            return LXLoadSnapshot(meta: meta, sources: [:], hasHandler: false, error: loadError)
        }

        box.value = nil
        _ = ctx.evaluateScript(code, withSourceURL: URL(string: "lx-source-\(sourceID).js"))
        if let error = box.value {
            loadError = error
            return LXLoadSnapshot(meta: meta, sources: [:], hasHandler: false, error: loadError)
        }

        let snapshotJSON = ctx.evaluateScript("globalThis.__lxBridge.snapshot()")?.toString() ?? "{}"
        var capabilities: [String: SourceCapability] = [:]
        var hasHandler = false
        if let data = snapshotJSON.data(using: .utf8),
           let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            hasHandler = (object["hasHandler"] as? Bool) ?? false
            if let sources = object["sources"] as? [String: Any] {
                for (platform, raw) in sources {
                    guard let dict = raw as? [String: Any] else { continue }
                    let name = (dict["name"] as? String) ?? platform
                    let actions = stringArray(dict["actions"])
                    let qualitys = stringArray(dict["qualitys"])
                    capabilities[platform] = SourceCapability(name: name, actions: actions, qualitys: qualitys)
                }
            }
        } else {
            loadError = "音源能力快照解析失败"
        }

        if loadError == nil {
            if !hasHandler {
                loadError = "脚本没有注册 request 处理器"
            } else if capabilities.isEmpty {
                loadError = "脚本没有通过 inited 声明任何平台音源"
            }
        }
        return LXLoadSnapshot(meta: meta, sources: capabilities, hasHandler: hasHandler, error: loadError)
    }

    private func stringArray(_ raw: Any?) -> [String] {
        if let list = raw as? [String] { return list }
        if let list = raw as? [Any] { return list.compactMap { $0 as? String } }
        return []
    }

    private func cleanupContextOnQueue() {
        activeRequests.values.forEach { $0.task.cancel() }
        activeRequests.removeAll()
        activeTimers.removeAll()
        let pending = pendingCallbacks
        pendingCallbacks.removeAll()
        for (_, callback) in pending {
            callback(.failure(UserFacingError("音源已卸载")))
        }
        context?.exceptionHandler = nil
        context = nil
    }

    func unload() {
        queue.async { [weak self] in
            self?.cleanupContextOnQueue()
        }
    }

    // MARK: 原生桥接函数

    private func installNativeBridge(in ctx: JSContext) {
        let md5: @convention(block) (String) -> String = { text in
            LXOps.md5Hex(text)
        }
        ctx.setObject(unsafeBitCast(md5, to: AnyObject.self), forKeyedSubscript: "__nativeMd5" as NSString)

        let randomBytes: @convention(block) (Double) -> String = { size in
            LXOps.randomBytesBase64(Int(size))
        }
        ctx.setObject(unsafeBitCast(randomBytes, to: AnyObject.self), forKeyedSubscript: "__nativeRandomBytes" as NSString)

        let aes: @convention(block) (String, String, String, String) -> String = { input, mode, key, iv in
            LXOps.aesEncrypt(inputBase64: input, mode: mode, keyBase64: key, ivBase64: iv)
        }
        ctx.setObject(unsafeBitCast(aes, to: AnyObject.self), forKeyedSubscript: "__nativeAes" as NSString)

        let rsa: @convention(block) (String, String) -> String = { input, pem in
            LXOps.rsaEncrypt(inputBase64: input, publicKey: pem)
        }
        ctx.setObject(unsafeBitCast(rsa, to: AnyObject.self), forKeyedSubscript: "__nativeRsa" as NSString)

        let zlib: @convention(block) (String, Double) -> String = { input, deflate in
            LXOps.zlibTransform(inputBase64: input, deflate: deflate != 0)
        }
        ctx.setObject(unsafeBitCast(zlib, to: AnyObject.self), forKeyedSubscript: "__nativeZlib" as NSString)

        let log: @convention(block) (String) -> Void = { text in
            #if DEBUG
            print("[LX] \(text)")
            #endif
        }
        ctx.setObject(unsafeBitCast(log, to: AnyObject.self), forKeyedSubscript: "__nativeLog" as NSString)

        let request: @convention(block) (Double, String, String) -> Void = { [weak self] requestID, url, options in
            self?.startRequestOnQueue(id: Int(requestID), urlString: url, optionsJSON: options)
        }
        ctx.setObject(unsafeBitCast(request, to: AnyObject.self), forKeyedSubscript: "__nativeRequest" as NSString)

        let cancelRequest: @convention(block) (Double) -> Void = { [weak self] requestID in
            self?.cancelRequestOnQueue(id: Int(requestID))
        }
        ctx.setObject(unsafeBitCast(cancelRequest, to: AnyObject.self), forKeyedSubscript: "__nativeCancelRequest" as NSString)

        let setTimer: @convention(block) (Double, Double, Double) -> Void = { [weak self] timerID, delay, repeats in
            self?.startTimerOnQueue(id: Int(timerID), delayMs: delay, repeats: repeats != 0)
        }
        ctx.setObject(unsafeBitCast(setTimer, to: AnyObject.self), forKeyedSubscript: "__nativeSetTimer" as NSString)

        let clearTimer: @convention(block) (Double) -> Void = { [weak self] timerID in
            self?.activeTimers.removeValue(forKey: Int(timerID))
        }
        ctx.setObject(unsafeBitCast(clearTimer, to: AnyObject.self), forKeyedSubscript: "__nativeClearTimer" as NSString)

        let complete: @convention(block) (Double, String, String) -> Void = { [weak self] callID, status, value in
            self?.completeCallOnQueue(id: Int(callID), status: status, value: value)
        }
        ctx.setObject(unsafeBitCast(complete, to: AnyObject.self), forKeyedSubscript: "__nativeLxComplete" as NSString)
    }

    // MARK: lx.request 实现

    private func startRequestOnQueue(id: Int, urlString: String, optionsJSON: String) {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            deliverRequest(id: id, errorMessage: "无效的请求地址", responseJSON: nil)
            return
        }
        let parsed = (try? JSONSerialization.jsonObject(with: Data(optionsJSON.utf8))) as? [String: Any] ?? [:]
        let timeoutMs = (parsed["timeout"] as? Double) ?? 15000
        let timeoutSec = max(1.0, min(timeoutMs / 1000.0, 120.0))
        let method = (parsed["method"] as? String) ?? "GET"
        let headersRaw = parsed["headers"] as? [String: Any] ?? [:]

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeoutSec
        request.cachePolicy = .reloadIgnoringLocalCacheData
        for (key, value) in headersRaw {
            request.setValue(String(describing: value), forHTTPHeaderField: key)
        }
        if let kind = parsed["bodyKind"] as? String, kind != "none", let body = parsed["body"] as? String {
            if kind == "base64" {
                request.httpBody = Data(base64Encoded: body)
            } else {
                request.httpBody = Data(body.utf8)
            }
        }
        if request.value(forHTTPHeaderField: "Accept-Encoding") == nil {
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }

        let task = URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            let http = response as? HTTPURLResponse
            var responseDict: [String: Any] = [:]
            if let http = http {
                responseDict["statusCode"] = http.statusCode
                responseDict["statusMessage"] = HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
                var headerMap: [String: String] = [:]
                for (key, value) in http.allHeaderFields {
                    if let keyString = key as? String {
                        headerMap[keyString.lowercased()] = String(describing: value)
                    }
                }
                responseDict["headers"] = headerMap
            } else {
                responseDict["statusCode"] = 0
                responseDict["statusMessage"] = ""
                responseDict["headers"] = [String: String]()
            }
            responseDict["bodyBase64"] = (data ?? Data()).base64EncodedString()
            let responseJSON: String
            if let jsonData = try? JSONSerialization.data(withJSONObject: responseDict),
               let text = String(data: jsonData, encoding: .utf8) {
                responseJSON = text
            } else {
                responseJSON = "{}"
            }

            var errorMessage: String?
            if let error = error {
                if (error as NSError).code == NSURLErrorCancelled {
                    errorMessage = "cancelled"
                } else {
                    errorMessage = error.localizedDescription
                }
            } else if http == nil {
                errorMessage = "无响应"
            }
            self.queue.async { [weak self] in
                guard let self else { return }
                if self.activeRequests.removeValue(forKey: id) != nil {
                    self.deliverRequest(id: id, errorMessage: errorMessage, responseJSON: errorMessage == nil ? responseJSON : nil)
                }
            }
        }
        activeRequests[id] = (task, timeoutSec)
        task.resume()

        queue.asyncAfter(deadline: .now() + timeoutSec + 0.2) { [weak self] in
            guard let self else { return }
            if let entry = self.activeRequests.removeValue(forKey: id) {
                entry.task.cancel()
                self.deliverRequest(id: id, errorMessage: "request timeout", responseJSON: nil)
            }
        }
    }

    private func cancelRequestOnQueue(id: Int) {
        if let entry = activeRequests.removeValue(forKey: id) {
            entry.task.cancel()
        }
    }

    private func deliverRequest(id: Int, errorMessage: String?, responseJSON: String?) {
        guard context != nil else { return }
        let script: String
        if let errorMessage = errorMessage {
            script = "globalThis.__lxOnResponse(\(id), \(lxJSStringLiteral(errorMessage)), null);"
        } else {
            script = "globalThis.__lxOnResponse(\(id), null, \(lxJSStringLiteral(responseJSON ?? "{}")));"
        }
        _ = context?.evaluateScript(script)
    }

    // MARK: 定时器

    private func startTimerOnQueue(id: Int, delayMs: Double, repeats: Bool) {
        activeTimers.removeValue(forKey: id)
        let safeDelay = max(0, delayMs)
        activeTimers[id] = (safeDelay, repeats)
        scheduleTimerFire(id: id, delayMs: safeDelay)
    }

    private func scheduleTimerFire(id: Int, delayMs: Double) {
        let delaySeconds = max(0, delayMs) / 1000.0
        queue.asyncAfter(deadline: .now() + delaySeconds) { [weak self] in
            guard let self, let info = self.activeTimers[id] else { return }
            _ = self.context?.evaluateScript("globalThis.__lxFireTimer(\(id));")
            if info.repeats {
                if self.activeTimers[id] != nil {
                    self.scheduleTimerFire(id: id, delayMs: max(1, info.delayMs))
                }
            } else {
                self.activeTimers.removeValue(forKey: id)
            }
        }
    }

    // MARK: 取链

    func musicURL(platform: String, musicInfo: MusicInfo, quality: String) async throws -> URL {
        let musicData = (try? JSONEncoder().encode(musicInfo)) ?? Data()
        let musicJSON = String(data: musicData, encoding: .utf8) ?? "{}"
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: UserFacingError("音源已释放"))
                    return
                }
                if let error = self.loadError {
                    continuation.resume(throwing: UserFacingError("音源「\(self.meta.name)」加载失败: \(error)"))
                    return
                }
                guard self.context != nil else {
                    continuation.resume(throwing: UserFacingError("音源未加载"))
                    return
                }
                self.callSeq += 1
                let callID = self.callSeq
                let resume = LXResumeBox()
                self.pendingCallbacks[callID] = { result in
                    if resume.claim() {
                        continuation.resume(with: result)
                    }
                }
                let script = "globalThis.__lxBridge.dispatch(\(callID), \(lxJSStringLiteral(platform)), \(lxJSStringLiteral(quality)), \(lxJSStringLiteral(musicJSON)));"
                self.exceptionBox.value = nil
                _ = self.context?.evaluateScript(script)
                if let error = self.exceptionBox.value {
                    if let callback = self.pendingCallbacks.removeValue(forKey: callID) {
                        callback(.failure(UserFacingError("音源脚本异常：\(error)")))
                    }
                    return
                }
                self.queue.asyncAfter(deadline: .now() + 20.0) { [weak self] in
                    guard let self else { return }
                    if let callback = self.pendingCallbacks.removeValue(forKey: callID) {
                        callback(.failure(UserFacingError("音源取链超时(20s)")))
                    }
                }
            }
        }
    }

    private func completeCallOnQueue(id: Int, status: String, value: String) {
        guard let callback = pendingCallbacks.removeValue(forKey: id) else { return }
        if status == "OK" {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if let url = URL(string: trimmed),
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                callback(.success(url))
            } else {
                callback(.failure(UserFacingError("音源没有返回有效的播放地址")))
            }
        } else {
            callback(.failure(UserFacingError(value.isEmpty ? "音源取链失败" : value)))
        }
    }
}

// MARK: - 注入 JSContext 的 LX 兼容层（纯 JS，无外部依赖）

enum LXBootstrap {
    static let script: String = #"""
    var __lxState = { handler: null, sources: {}, inited: false, updateAlert: null };
    var __lxPendingRequests = {};
    var __lxReqSeq = 0;
    var __lxTimerSeq = 0;
    var __lxTimers = {};

    function __lxConsoleLog(line) {
      try { if (typeof __nativeLog === 'function') __nativeLog(String(line)); } catch (e) {}
    }
    function __lxStringify(v) {
      if (typeof v === 'string') return v;
      if (typeof v === 'undefined') return 'undefined';
      try { var s = JSON.stringify(v); return s === undefined ? String(v) : s; } catch (e) { return String(v); }
    }
    globalThis.console = {
      log: function () { var p = []; for (var i = 0; i < arguments.length; i++) p.push(__lxStringify(arguments[i])); __lxConsoleLog(p.join(' ')); },
      info: function () { var p = []; for (var i = 0; i < arguments.length; i++) p.push(__lxStringify(arguments[i])); __lxConsoleLog(p.join(' ')); },
      warn: function () { var p = []; for (var i = 0; i < arguments.length; i++) p.push(__lxStringify(arguments[i])); __lxConsoleLog(p.join(' ')); },
      error: function () { var p = []; for (var i = 0; i < arguments.length; i++) p.push(__lxStringify(arguments[i])); __lxConsoleLog(p.join(' ')); },
      debug: function () { var p = []; for (var i = 0; i < arguments.length; i++) p.push(__lxStringify(arguments[i])); __lxConsoleLog(p.join(' ')); }
    };

    var __lxB64Chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    function __lxB64Encode(bytes) {
      var out = '';
      var len = bytes.length;
      var i = 0;
      while (i < len) {
        var b0 = bytes[i++] & 255;
        var has1 = i < len;
        var b1 = has1 ? (bytes[i++] & 255) : 0;
        var has2 = i < len;
        var b2 = has2 ? (bytes[i++] & 255) : 0;
        out += __lxB64Chars.charAt(b0 >> 2);
        out += __lxB64Chars.charAt(((b0 & 3) << 4) | (b1 >> 4));
        out += has1 ? __lxB64Chars.charAt(((b1 & 15) << 2) | (b2 >> 6)) : '=';
        out += has2 ? __lxB64Chars.charAt(b2 & 63) : '=';
      }
      return out;
    }
    function __lxB64Decode(str) {
      str = String(str == null ? '' : str).replace(/[^A-Za-z0-9+/=]/g, '');
      var out = [];
      var i = 0;
      while (i < str.length) {
        var c0 = __lxB64Chars.indexOf(str.charAt(i++));
        var c1 = __lxB64Chars.indexOf(str.charAt(i++));
        var c2 = __lxB64Chars.indexOf(str.charAt(i++));
        var c3 = __lxB64Chars.indexOf(str.charAt(i++));
        if (c0 < 0 || c1 < 0) break;
        var n = (c0 << 18) | (c1 << 12) | ((c2 < 0 ? 0 : c2) << 6) | (c3 < 0 ? 0 : c3);
        out.push((n >> 16) & 255);
        if (c2 >= 0) out.push((n >> 8) & 255);
        if (c3 >= 0) out.push(n & 255);
      }
      return new Uint8Array(out);
    }

    function __lxUtf8Encode(str) {
      str = String(str);
      var out = [];
      for (var i = 0; i < str.length; i++) {
        var code = str.charCodeAt(i);
        if (code >= 0xD800 && code <= 0xDBFF && i + 1 < str.length) {
          var next = str.charCodeAt(i + 1);
          if (next >= 0xDC00 && next <= 0xDFFF) {
            code = 0x10000 + ((code - 0xD800) << 10) + (next - 0xDC00);
            i++;
          }
        }
        if (code < 0x80) {
          out.push(code);
        } else if (code < 0x800) {
          out.push(0xC0 | (code >> 6));
          out.push(0x80 | (code & 63));
        } else if (code < 0x10000) {
          out.push(0xE0 | (code >> 12));
          out.push(0x80 | ((code >> 6) & 63));
          out.push(0x80 | (code & 63));
        } else {
          out.push(0xF0 | (code >> 18));
          out.push(0x80 | ((code >> 12) & 63));
          out.push(0x80 | ((code >> 6) & 63));
          out.push(0x80 | (code & 63));
        }
      }
      return new Uint8Array(out);
    }
    function __lxUtf8Decode(bytes) {
      var out = '';
      var i = 0;
      var len = bytes.length;
      while (i < len) {
        var b0 = bytes[i++];
        if (b0 < 0x80) {
          out += String.fromCharCode(b0);
        } else if (b0 >= 0xC0 && b0 < 0xE0 && i < len) {
          var b1 = bytes[i++];
          out += String.fromCharCode(((b0 & 31) << 6) | (b1 & 63));
        } else if (b0 >= 0xE0 && b0 < 0xF0 && i + 1 < len) {
          var b2 = bytes[i++];
          var b3 = bytes[i++];
          out += String.fromCharCode(((b0 & 15) << 12) | ((b2 & 63) << 6) | (b3 & 63));
        } else if (b0 >= 0xF0 && i + 2 < len) {
          var b4 = bytes[i++];
          var b5 = bytes[i++];
          var b6 = bytes[i++];
          var cp = ((b0 & 7) << 18) | ((b4 & 63) << 12) | ((b5 & 63) << 6) | (b6 & 63);
          cp -= 0x10000;
          out += String.fromCharCode(0xD800 + (cp >> 10), 0xDC00 + (cp & 1023));
        } else {
          out += '\uFFFD';
        }
      }
      return out;
    }

    function __lxToBytes(input) {
      if (input == null) return new Uint8Array(0);
      if (typeof input === 'string') return __lxUtf8Encode(input);
      if (input instanceof Uint8Array) return input;
      if (input instanceof ArrayBuffer) return new Uint8Array(input);
      if (ArrayBuffer.isView(input)) return new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
      if (Array.isArray(input)) return new Uint8Array(input);
      if (typeof input === 'object' && typeof input.length === 'number') {
        var arr = new Uint8Array(input.length);
        for (var i = 0; i < input.length; i++) arr[i] = input[i] & 255;
        return arr;
      }
      throw new Error('Unsupported data type: ' + typeof input);
    }

    globalThis.btoa = function (s) {
      s = String(s);
      var bytes = new Uint8Array(s.length);
      for (var i = 0; i < s.length; i++) bytes[i] = s.charCodeAt(i) & 255;
      return __lxB64Encode(bytes);
    };
    globalThis.atob = function (s) {
      var bytes = __lxB64Decode(String(s));
      var out = '';
      for (var i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i]);
      return out;
    };
    globalThis.TextEncoder = function () {};
    globalThis.TextEncoder.prototype.encode = function (s) { return __lxUtf8Encode(String(s)); };
    globalThis.TextDecoder = function (encoding) { this.encoding = encoding || 'utf-8'; };
    globalThis.TextDecoder.prototype.decode = function (input) {
      if (input == null) return '';
      var bytes = input instanceof Uint8Array ? input : __lxToBytes(input);
      return __lxUtf8Decode(bytes);
    };

    globalThis.URLSearchParams = function (init) {
      this._entries = [];
      if (typeof init === 'string') {
        var s = init.charAt(0) === '?' ? init.slice(1) : init;
        if (s.length) {
          var parts = s.split('&');
          for (var i = 0; i < parts.length; i++) {
            if (!parts[i]) continue;
            var eq = parts[i].indexOf('=');
            var k = eq >= 0 ? parts[i].slice(0, eq) : parts[i];
            var v = eq >= 0 ? parts[i].slice(eq + 1) : '';
            try { k = decodeURIComponent(k.replace(/\+/g, ' ')); } catch (e1) {}
            try { v = decodeURIComponent(v.replace(/\+/g, ' ')); } catch (e2) {}
            this._entries.push([k, v]);
          }
        }
      } else if (init && typeof init === 'object') {
        if (typeof init.length === 'number') {
          for (var j = 0; j < init.length; j++) {
            var pair = init[j];
            if (pair && pair.length >= 2) this._entries.push([String(pair[0]), String(pair[1])]);
          }
        } else {
          var keys = Object.keys(init);
          for (var n = 0; n < keys.length; n++) this._entries.push([keys[n], String(init[keys[n]])]);
        }
      }
    };
    globalThis.URLSearchParams.prototype.append = function (k, v) { this._entries.push([String(k), String(v)]); };
    globalThis.URLSearchParams.prototype.set = function (k, v) {
      k = String(k);
      var found = false;
      for (var i = 0; i < this._entries.length; i++) {
        if (this._entries[i][0] === k) {
          if (!found) { this._entries[i][1] = String(v); found = true; }
          else { this._entries.splice(i, 1); i--; }
        }
      }
      if (!found) this._entries.push([k, String(v)]);
    };
    globalThis.URLSearchParams.prototype.get = function (k) {
      k = String(k);
      for (var i = 0; i < this._entries.length; i++) if (this._entries[i][0] === k) return this._entries[i][1];
      return null;
    };
    globalThis.URLSearchParams.prototype.getAll = function (k) {
      k = String(k);
      var out = [];
      for (var i = 0; i < this._entries.length; i++) if (this._entries[i][0] === k) out.push(this._entries[i][1]);
      return out;
    };
    globalThis.URLSearchParams.prototype.has = function (k) {
      return this.get(k) !== null;
    };
    globalThis.URLSearchParams.prototype['delete'] = function (k) {
      k = String(k);
      for (var i = 0; i < this._entries.length; i++) {
        if (this._entries[i][0] === k) { this._entries.splice(i, 1); i--; }
      }
    };
    globalThis.URLSearchParams.prototype.toString = function () {
      var out = [];
      for (var i = 0; i < this._entries.length; i++) {
        out.push(encodeURIComponent(this._entries[i][0]) + '=' + encodeURIComponent(this._entries[i][1]));
      }
      return out.join('&');
    };
    globalThis.URLSearchParams.prototype.forEach = function (cb, thisArg) {
      for (var i = 0; i < this._entries.length; i++) cb.call(thisArg, this._entries[i][1], this._entries[i][0], this);
    };
    globalThis.URLSearchParams.prototype.entries = function () {
      var list = this._entries.slice();
      var idx = 0;
      return {
        next: function () {
          if (idx >= list.length) return { done: true, value: undefined };
          return { done: false, value: list[idx++] };
        }
      };
    };
    if (typeof globalThis.URLSearchParams.prototype[Symbol.iterator] === 'undefined') {
      globalThis.URLSearchParams.prototype[Symbol.iterator] = globalThis.URLSearchParams.prototype.entries;
    }

    globalThis.URL = function (input, base) {
      var raw = String(input);
      if (base) {
        var baseURL = new globalThis.URL(String(base));
        if (!/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(raw)) {
          if (raw.indexOf('//') === 0) {
            raw = baseURL.protocol + raw;
          } else if (raw.charAt(0) === '/') {
            raw = baseURL.protocol + '//' + baseURL.host + raw;
          } else {
            var basePath = baseURL.pathname || '/';
            var dir = basePath.substring(0, basePath.lastIndexOf('/') + 1);
            raw = baseURL.protocol + '//' + baseURL.host + dir + raw;
          }
        }
      }
      var m = /^([a-zA-Z][a-zA-Z0-9+.-]*:)?(\/\/)?([^\/?#]*)([^?#]*)(\?[^#]*)?(#.*)?$/.exec(raw);
      var scheme = m && m[1] ? m[1].slice(0, -1) : '';
      var auth = (m && m[3]) || '';
      var path = (m && m[4]) || '';
      var query = (m && m[5]) || '';
      var hash = (m && m[6]) || '';
      var at = auth.lastIndexOf('@');
      var hostPart = at >= 0 ? auth.slice(at + 1) : auth;
      var userinfo = at >= 0 ? auth.slice(0, at) : '';
      var hostname = hostPart;
      var port = '';
      var colon = hostPart.lastIndexOf(':');
      if (colon >= 0 && hostPart.indexOf(']') < colon) {
        hostname = hostPart.slice(0, colon);
        port = hostPart.slice(colon + 1);
      }
      this.protocol = scheme ? scheme + ':' : '';
      this.username = userinfo;
      this.host = hostPart;
      this.hostname = hostname;
      this.port = port;
      this.pathname = path || '/';
      this.search = query;
      this.hash = hash;
      this.origin = this.protocol + '//' + this.host;
      this.searchParams = new globalThis.URLSearchParams(query);
    };
    globalThis.URL.prototype.toString = function () {
      var search = this.search;
      try {
        if (this.searchParams) {
          var ps = this.searchParams.toString();
          if (search && search.charAt(0) === '?') {
            var orig = search.slice(1);
            if (ps !== orig && ps.length > 0) search = '?' + ps;
          } else if (ps.length > 0) {
            search = '?' + ps;
          }
        }
      } catch (e) {}
      return this.protocol + '//' + this.host + (this.pathname || '') + (search || '') + (this.hash || '');
    };

    globalThis.setTimeout = function (fn, delay) {
      var id = ++__lxTimerSeq;
      var args = Array.prototype.slice.call(arguments, 2);
      __lxTimers[id] = { fn: fn, args: args, interval: false };
      if (typeof __nativeSetTimer === 'function') __nativeSetTimer(id, Math.max(0, Number(delay) || 0), 0);
      return id;
    };
    globalThis.clearTimeout = function (id) {
      if (__lxTimers[id]) {
        delete __lxTimers[id];
        if (typeof __nativeClearTimer === 'function') __nativeClearTimer(id);
      }
    };
    globalThis.setInterval = function (fn, delay) {
      var id = ++__lxTimerSeq;
      var args = Array.prototype.slice.call(arguments, 2);
      __lxTimers[id] = { fn: fn, args: args, interval: true };
      if (typeof __nativeSetTimer === 'function') __nativeSetTimer(id, Math.max(1, Number(delay) || 0), 1);
      return id;
    };
    globalThis.clearInterval = globalThis.clearTimeout;
    globalThis.__lxFireTimer = function (id) {
      var t = __lxTimers[id];
      if (!t) return;
      if (!t.interval) delete __lxTimers[id];
      try {
        if (typeof t.fn === 'function') t.fn.apply(null, t.args);
      } catch (e) {
        __lxConsoleLog('timer error: ' + ((e && e.message) || e));
      }
    };

    function __lxRequest(url, options, callback) {
      if (typeof options === 'function') { callback = options; options = {}; }
      options = options || {};
      var reqId = ++__lxReqSeq;
      var headers = {};
      if (options.headers) {
        var hkeys = Object.keys(options.headers);
        for (var i = 0; i < hkeys.length; i++) headers[hkeys[i]] = String(options.headers[hkeys[i]]);
      }
      function hasHeader(name) {
        var lname = name.toLowerCase();
        var keys = Object.keys(headers);
        for (var j = 0; j < keys.length; j++) if (keys[j].toLowerCase() === lname) return true;
        return false;
      }
      var method = String(options.method || 'GET').toUpperCase();
      var bodyKind = 'none';
      var bodyPayload = '';
      if (options.formData) {
        var boundary = '----XiaoAiJukebox' + Date.now() + Math.floor(Math.random() * 1000000);
        var parts = [];
        var fkeys = Object.keys(options.formData);
        for (var f = 0; f < fkeys.length; f++) {
          var fk = fkeys[f];
          var fv = options.formData[fk];
          parts.push('--' + boundary + '\r\nContent-Disposition: form-data; name="' + String(fk).replace(/"/g, '') + '"\r\n\r\n' + String(fv) + '\r\n');
        }
        parts.push('--' + boundary + '--\r\n');
        bodyPayload = parts.join('');
        bodyKind = 'utf8';
        if (!hasHeader('Content-Type')) headers['Content-Type'] = 'multipart/form-data; boundary=' + boundary;
      } else if (options.form) {
        var pairs = [];
        var fmkeys = Object.keys(options.form);
        for (var k = 0; k < fmkeys.length; k++) {
          pairs.push(encodeURIComponent(fmkeys[k]) + '=' + encodeURIComponent(String(options.form[fmkeys[k]])));
        }
        bodyPayload = pairs.join('&');
        bodyKind = 'utf8';
        if (!hasHeader('Content-Type')) headers['Content-Type'] = 'application/x-www-form-urlencoded';
      } else if (options.body !== undefined && options.body !== null) {
        var b = options.body;
        if (typeof b === 'string') {
          bodyPayload = b;
          bodyKind = 'utf8';
        } else if (b instanceof Uint8Array || b instanceof ArrayBuffer || ArrayBuffer.isView(b) || Array.isArray(b)) {
          bodyPayload = __lxB64Encode(__lxToBytes(b));
          bodyKind = 'base64';
        } else {
          bodyPayload = JSON.stringify(b);
          bodyKind = 'utf8';
          if (!hasHeader('Content-Type')) headers['Content-Type'] = 'application/json';
        }
      }
      var timeoutMs = (typeof options.timeout === 'number' && options.timeout > 0) ? options.timeout : 15000;
      __lxPendingRequests[reqId] = { callback: callback, binary: !!options.binary };
      var norm = JSON.stringify({ method: method, headers: headers, bodyKind: bodyKind, body: bodyPayload, timeout: timeoutMs });
      try {
        __nativeRequest(reqId, String(url), norm);
      } catch (e) {
        delete __lxPendingRequests[reqId];
        if (typeof callback === 'function') callback(e, null, null);
        return function () {};
      }
      return function cancel() {
        if (__lxPendingRequests[reqId]) delete __lxPendingRequests[reqId];
        try { __nativeCancelRequest(reqId); } catch (e2) {}
      };
    }

    globalThis.__lxOnResponse = function (reqId, err, respJSON) {
      var pending = __lxPendingRequests[reqId];
      if (!pending) return;
      delete __lxPendingRequests[reqId];
      var callback = pending.callback;
      if (err != null) {
        if (typeof callback === 'function') callback(new Error(String(err)), null, null);
        return;
      }
      try {
        var raw = JSON.parse(respJSON);
        var bytes = __lxB64Decode(raw.bodyBase64 || '');
        var body;
        if (pending.binary) {
          body = bytes;
        } else {
          var text = __lxUtf8Decode(bytes);
          try { body = JSON.parse(text); } catch (e2) { body = text; }
        }
        var resp = {
          statusCode: raw.statusCode,
          statusMessage: raw.statusMessage || '',
          headers: raw.headers || {},
          body: body
        };
        if (typeof callback === 'function') callback(null, resp, body);
      } catch (e3) {
        if (typeof callback === 'function') callback(e3, null, null);
      }
    };

    function __lxZlibRun(buf, deflate, cb) {
      var p = new Promise(function (resolve, reject) {
        var res;
        try {
          res = __nativeZlib(__lxB64Encode(__lxToBytes(buf)), deflate ? 1 : 0);
        } catch (e) {
          reject(e);
          return;
        }
        if (res.indexOf('ERR:') === 0) reject(new Error(res.slice(4)));
        else resolve(__lxB64Decode(res.slice(3)));
      });
      if (typeof cb === 'function') {
        p.then(function (v) { cb(null, v); }, function (e) { cb(e); });
      }
      return p;
    }

    var __lxLx = {
      EVENT_NAMES: { request: 'request', inited: 'inited', updateAlert: 'updateAlert' },
      version: '2.0.0',
      env: 'desktop',
      currentScriptInfo: {},
      on: function (eventName, handler) {
        if (eventName !== 'request') {
          return Promise.reject(new Error('event not supported: ' + eventName));
        }
        __lxState.handler = handler;
        return Promise.resolve();
      },
      send: function (eventName, data) {
        return new Promise(function (resolve, reject) {
          if (eventName === 'inited') {
            if (__lxState.inited) {
              reject(new Error('Script is inited'));
              return;
            }
            __lxState.inited = true;
            var declared = (data && data.sources) || {};
            var platforms = ['kw', 'kg', 'tx', 'wy', 'mg', 'qs', 'qsvip'];
            for (var i = 0; i < platforms.length; i++) {
              var platform = platforms[i];
              var s = declared[platform];
              if (!s || s.type !== 'music') continue;
              var actions = [];
              if (Array.isArray(s.actions)) {
                for (var a = 0; a < s.actions.length; a++) if (typeof s.actions[a] === 'string') actions.push(s.actions[a]);
              }
              var qualitys = [];
              if (Array.isArray(s.qualitys)) {
                for (var q = 0; q < s.qualitys.length; q++) if (typeof s.qualitys[q] === 'string') qualitys.push(s.qualitys[q]);
              }
              __lxState.sources[platform] = {
                name: typeof s.name === 'string' ? s.name : platform,
                actions: actions,
                qualitys: qualitys
              };
            }
            resolve();
            return;
          }
          if (eventName === 'updateAlert') {
            __lxState.updateAlert = data || null;
            resolve();
            return;
          }
          reject(new Error('event not supported: ' + eventName));
        });
      },
      request: __lxRequest,
      utils: {
        crypto: {
          md5: function (text) {
            if (typeof text !== 'string') throw new Error('param required a string');
            return __nativeMd5(text);
          },
          randomBytes: function (size) {
            var n = Number(size) || 0;
            return __lxB64Decode(__nativeRandomBytes(n));
          },
          aesEncrypt: function (buffer, mode, keyBytes, iv) {
            var algo = String(mode).toLowerCase();
            var inputBytes = __lxToBytes(buffer);
            var keyBytesNorm = __lxToBytes(keyBytes);
            var ivBytes = algo.indexOf('ecb') >= 0 ? new Uint8Array(0) : (iv == null ? new Uint8Array(16) : __lxToBytes(iv));
            var res = __nativeAes(__lxB64Encode(inputBytes), algo, __lxB64Encode(keyBytesNorm), __lxB64Encode(ivBytes));
            if (res.indexOf('ERR:') === 0) throw new Error(res.slice(4));
            return __lxB64Decode(res.slice(3));
          },
          rsaEncrypt: function (buffer, publicKey) {
            if (typeof publicKey !== 'string') throw new Error('Invalid RSA key');
            var res = __nativeRsa(__lxB64Encode(__lxToBytes(buffer)), publicKey);
            if (res.indexOf('ERR:') === 0) throw new Error(res.slice(4));
            return __lxB64Decode(res.slice(3));
          }
        },
        buffer: {
          from: function (input, encoding) {
            if (typeof input === 'string') {
              var enc = String(encoding || 'utf8').toLowerCase();
              if (enc === 'base64') return __lxB64Decode(input);
              if (enc === 'hex') {
                var out = [];
                var s = input.replace(/[^0-9a-fA-F]/g, '');
                for (var i = 0; i + 1 < s.length; i += 2) out.push(parseInt(s.substr(i, 2), 16));
                return new Uint8Array(out);
              }
              if (enc === 'latin1' || enc === 'binary') {
                var arr = new Uint8Array(input.length);
                for (var j = 0; j < input.length; j++) arr[j] = input.charCodeAt(j) & 255;
                return arr;
              }
              return __lxUtf8Encode(input);
            }
            return new Uint8Array(__lxToBytes(input));
          },
          bufToString: function (buf, format) {
            var bytes = __lxToBytes(buf);
            var fmt = String(format || 'utf8').toLowerCase();
            if (fmt === 'base64') return __lxB64Encode(bytes);
            if (fmt === 'hex') {
              var s = '';
              for (var i = 0; i < bytes.length; i++) {
                var h = bytes[i].toString(16);
                s += h.length < 2 ? '0' + h : h;
              }
              return s;
            }
            if (fmt === 'latin1' || fmt === 'binary') {
              var out = '';
              for (var j = 0; j < bytes.length; j++) out += String.fromCharCode(bytes[j]);
              return out;
            }
            return __lxUtf8Decode(bytes);
          }
        },
        zlib: {
          inflate: function (buf, cb) { return __lxZlibRun(buf, false, cb); },
          deflate: function (buf, cb) { return __lxZlibRun(buf, true, cb); }
        }
      }
    };

    globalThis.__lxInit = function (scriptId, metaJSON, rawCode) {
      var meta = {};
      try { meta = JSON.parse(metaJSON); } catch (e) {}
      var info = {};
      var keys = Object.keys(meta);
      for (var i = 0; i < keys.length; i++) info[keys[i]] = meta[keys[i]];
      info.rawScript = rawCode;
      __lxLx.currentScriptInfo = info;
      globalThis.window = globalThis;
      globalThis.self = globalThis;
      globalThis.global = globalThis;
      globalThis.lx = __lxLx;
    };

    globalThis.__lxBridge = {
      snapshot: function () {
        return JSON.stringify({
          hasHandler: typeof __lxState.handler === 'function',
          sources: __lxState.sources,
          updateAlert: __lxState.updateAlert,
          error: null
        });
      },
      dispatch: function (callId, source, quality, musicInfoJSON) {
        var musicInfo = {};
        try { musicInfo = JSON.parse(musicInfoJSON); } catch (e) {}
        if (typeof __lxState.handler !== 'function') {
          __nativeLxComplete(callId, 'ERROR', '脚本没有注册 request 处理器');
          return;
        }
        var result;
        try {
          result = __lxState.handler({
            source: source,
            action: 'musicUrl',
            info: { type: quality, musicInfo: musicInfo }
          });
        } catch (e) {
          __nativeLxComplete(callId, 'ERROR', String((e && e.message) || e));
          return;
        }
        Promise.resolve(result).then(function (value) {
          var raw = null;
          if (typeof value === 'string') {
            raw = value;
          } else if (value && typeof value === 'object') {
            raw = value.url || (value.data && value.data.url) || value.playUrl || value.music_url;
          }
          __nativeLxComplete(callId, 'OK', typeof raw === 'string' ? raw : '');
        }, function (err) {
          __nativeLxComplete(callId, 'ERROR', String((err && err.message) || err));
        });
      }
    };
    """#
}
