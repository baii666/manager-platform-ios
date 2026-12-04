import Foundation

// MARK: - 文件诊断日志
// 把关键操作耗时 / 异常写到 App 沙盒 Documents/mm_debug.log，
// 从「我的 → 诊断日志」用系统分享面板导出。主要用来定位「随机视频进入慢」。
// ⚠️ 刻意写在本文件、不新建 Swift 文件 —— 新增文件要 xcodegen generate，会冲掉手选 Team。
final class AppFileLogger {
    static let shared = AppFileLogger()

    private let queue = DispatchQueue(label: "mm.applog", qos: .utility)
    private let fileURL: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("mm_debug.log")
    }()
    private static let maxBytes = 512 * 1024
    /// DateFormatter 非线程安全：只在下面的串行 queue 内访问，别在 queue 外用。
    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// 本次启动的会话标记（同一会话的日志靠它串起来）
    let sessionID: String = {
        let f = DateFormatter()
        f.dateFormat = "HHmmss"
        return f.string(from: Date())
    }()

    /// 写一行。level: I=信息 / W=警告 / E=错误。
    func log(_ tag: String, _ message: String, level: String = "I") {
        queue.async {
            let ts = Self.timeFmt.string(from: Date())
            self.buffer.append("[\(ts)] \(level) [\(tag)] \(message)\n")
            if self.buffer.utf8.count >= 4096 { self.flushLocked() }
        }
    }

    /// 耗时打点：传开始时刻（AppFileLogger.now() 取），自动算毫秒。
    func elapsed(_ tag: String, _ start: CFAbsoluteTime, _ detail: String = "", level: String = "I") {
        let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000
        log(tag, String(format: "%.1fms", ms) + (detail.isEmpty ? "" : " \(detail)"), level: level)
    }

    static func now() -> CFAbsoluteTime { CFAbsoluteTimeGetCurrent() }

    /// 启动头：记录系统 / App 版本，方便对照。
    func start() {
        let ver = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        log("APP", "===== 启动 session=\(sessionID) iOS=\(os) App=\(ver) =====")
    }

    private var buffer = ""

    /// 立即落盘（导出前调用，保证拿到最新内容）。
    func flush() {
        queue.sync { self.flushLocked() }
    }

    private func flushLocked() {
        guard !buffer.isEmpty else { return }
        let text = buffer
        buffer.removeAll(keepingCapacity: true)
        guard let data = text.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: fileURL.path),
           let handle = try? FileHandle(forWritingTo: fileURL) {
            try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? text.write(to: fileURL, atomically: true, encoding: .utf8)
        }
        trimLockedIfNeeded()
    }

    /// 日志无限增长没意义：超过上限保留后一半，老的丢掉。
    private func trimLockedIfNeeded() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let size = attrs[.size] as? NSNumber, size.intValue > Self.maxBytes,
              let data = try? Data(contentsOf: fileURL) else { return }
        try? data.suffix(Self.maxBytes / 2).write(to: fileURL, options: .atomic)
    }

    /// 导出用：先落盘再读全文。
    func readText() -> String {
        flush()
        return (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
    }

    var exportFileURL: URL {
        flush()
        return fileURL
    }

    /// 清空日志（诊断页按钮用）。
    func clear() {
        queue.sync {
            buffer.removeAll()
            try? FileManager.default.removeItem(at: fileURL)
        }
    }
}

// MARK: - 真实后端客户端
// 对接 D:/manager-platform 的 Go 网关（默认 http://<host>:19876）。
// 认证走 session cookie（URLSession.shared 自动管理），
// 图片 / 播放地址都是相对路径，这里统一拼成完整 URL。
final class APIClient: DataProviding, @unchecked Sendable {
    let baseURL: URL
    private let session: URLSession
    private let decoder: JSONDecoder

    /// 照片随机浏览用的 photo 库 id（惰性缓存，fetchPhotos 串行调用）
    private var cachedPhotoLibID: Int?

    init(baseURL: URL, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
        self.decoder = JSONDecoder()
    }

    // MARK: - URL 辅助

    /// 拼请求 URL（path 以 / 开头，root-relative）
    func url(_ path: String) -> URL {
        URL(string: path, relativeTo: baseURL) ?? baseURL
    }

    /// 用 URLComponents 构建带 query 的完整 URL（自动正确编码）
    func makeURL(_ path: String, queryItems: [URLQueryItem] = []) -> URL? {
        var comp = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        comp?.path = path
        if !queryItems.isEmpty { comp?.queryItems = queryItems }
        return comp?.url
    }

    /// 🔴 严格 query 编码：URLQueryItem(name:value:) 会把 `+` 原样留在 query 里，
    /// 后端 Gin 的 c.Query 把 `+` 解码成空格 → 路径匹配不上 → /raw 404。
    /// 云端很多目录名带 `+`（如 "204M_14V+82P_1配额"），必须手动把 `+` 编成 %2B。
    /// 用 RFC3986 严格 unreserved 字符集：字母数字 + -._~，其它（含中文/反斜杠/+）全编码。
    private func encodedQueryValue(_ value: String) -> String {
        // 🔴 不能用 CharacterSet.alphanumerics：它含中文汉字等 Unicode 字母，
        // 中文就不会被编码，和后端已验证的 200 URL 不一致。用显式 ASCII unreserved。
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// 用 percentEncodedQuery 直接拼云端 URL（绕过 URLQueryItem 的 `+` 不编码坑）。
    private func cloudURL(_ endpoint: String, path: String, extra: [(String, String)] = []) -> URL? {
        var comp = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        comp?.path = endpoint
        var parts = ["path=" + encodedQueryValue(path)]
        for (k, v) in extra { parts.append(k + "=" + encodedQueryValue(v)) }
        if let tok = AppSession.shared.sessionToken, !tok.isEmpty {
            parts.append("token=" + encodedQueryValue(tok))
        }
        comp?.percentEncodedQuery = parts.joined(separator: "&")
        return comp?.url
    }

    /// /stream 播放地址专用：同样要严格编码 `+`（后端 c.Query 会把 + 解成空格 →
    /// 带 "+" 的目录（如 204M_14V+82P）视频路径匹配不上 → Cannot Open）。
    /// /stream 免认证，不拼 token，保持与原来 makeURL 一致的行为。
    func streamURLStrict(_ path: String) -> URL? {
        var comp = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        comp?.path = "/stream"
        comp?.percentEncodedQuery = "path=" + encodedQueryValue(path)
        return comp?.url
    }

    /// 把后端返回的相对 URL（如 /media-image?id=1）解析成完整 URL
    func resolve(_ url: URL?) -> URL? {
        guard let url, !url.absoluteString.isEmpty else { return nil }
        if url.scheme != nil { return url }
        return URL(string: url.absoluteString, relativeTo: baseURL)
    }

    // MARK: - 播放地址
    //
    // 三档，按「AVPlayer 到底认什么」来分：
    //   1. MP4/M4V/MOV → 直连 /stream。服务端支持 Range（206），随便拖。
    //   2. 其余容器（MKV / AVI / WMV…）→ HLS。
    //      ⚠️ 之前这里走 /stream/remux（chunked fMP4），实测 iPad 上播不了：
    //      它用 -movflags empty_moov 边转边吐，响应是 chunked、没有 Content-Length
    //      也没有 Accept-Ranges，AVPlayer 拿不到时长也 seek 不了，直接
    //      “The operation could not be completed”。HLS 才是 AVPlayer 的原生格式：
    //      每个分片都是独立请求、有确定长度，可 seek。
    //   3. 编码是 iPad 硬解吃不下的时候（VC-1 / MPEG-2 的老 WMV、AVI）→ HLS 重编码。
    //      这一档白烧 CPU，但库里 200 多个 WMV 只有这条路能出画面。

    /// AVPlayer 能直接吃的容器
    private static let directPlayExts: Set<String> = ["mp4", "m4v", "mov"]

    /// iPad 硬解吃得下的视频编码。命中就走 HLS 的 -c:v copy（只换封装，画质无损、CPU 几乎不动）
    private static let nativeVideoCodecs: Set<String> = [
        "h264", "avc1", "avc3", "hevc", "hvc1", "hev1", "av01", "av1c"
    ]

    /// GET /api/playback/info 的返回（服务端用 FFmpeg 探出容器与编码）
    struct PlaybackInfo: Decodable {
        let container: String?
        let videoCodec: String?
        /// 视频轨的 sample entry tag（hvc1 / hev1 / avc1 …）。服务端没升级时这个字段不存在
        let videoTag: String?
        let audioCodec: String?
    }

    func fetchPlaybackInfo(path: String) async throws -> PlaybackInfo {
        // 🔴 严格编码：与 /stream、/hls 同源。URLQueryItem 不编码 + / #，
        // 带特殊字符的路径探测会 404 → 内核误判 → 该走 KS 的走成 AVPlayer 黑屏。
        var comp = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        comp?.path = "/api/playback/info"
        comp?.percentEncodedQuery = "path=" + encodedQueryValue(path)
        guard let u = comp?.url else { throw DataError.server("播放地址拼接失败") }
        let t0 = AppFileLogger.now()
        let (data, resp) = try await session.data(for: URLRequest(url: u))
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        AppFileLogger.shared.log("PROBE", "playback/info \(String(format: "%.1fms", (AppFileLogger.now() - t0) * 1000)) status=\(code) path=\((path as NSString).lastPathComponent)")
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw DataError.http(http.statusCode)
        }
        return try decoder.decode(PlaybackInfo.self, from: data)
    }

    /// 带缓存的探测。
    /// 服务端每次都要跑一遍 `ffmpeg -i` 才能知道编码，在 X: 挂载盘上要 1~3 秒。
    /// 同一部片第二次点进去不该再等一次 —— 缓存 5 分钟，返回播放 / 重进直接秒开。
    /// （文件被替换的极端情况最多错 5 分钟，代价可接受。）
    func playbackInfo(path: String) async throws -> PlaybackInfo {
        if let hit = PlaybackInfoStore.shared.get(path) { return hit }
        let info = try await fetchPlaybackInfo(path: path)
        PlaybackInfoStore.shared.set(path, info)
        return info
    }

    /// 直连地址。⚠️ 只对 MP4/M4V/MOV 有意义 —— 别的容器 AVPlayer 不认，
    /// 这里直接返回 nil，免得谁拿它去播 MKV 又得到一个「能拼出来但播不了」的地址。
    /// 非直连容器一律走 `resolvePlayback(path:startAt:...)`。
    func streamURL(path: String) -> URL? {
        guard !path.isEmpty else { return nil }
        let ext = (path as NSString).pathExtension.lowercased()
        guard Self.directPlayExts.contains(ext) else { return nil }
        return streamURLStrict(path)
    }

    /// KSPlayer 直连原始流地址：不受扩展名过滤，MKV/AVI/TS 等一律放行。
    /// 网关 /stream 支持 Range(206)，KSPlayer(FFmpeg) 自己解容器/编码，不需要服务端开 HLS 会话。
    /// 借鉴 VidHubBridge 的做法（VidHub 自带解码器时也是绕开 streamURL 直接拼 /stream）。
    func ksStreamURL(path: String) -> URL? {
        guard !path.isEmpty else { return nil }
        return streamURLStrict(path)
    }

    /// 该片源是否要走 KSPlayer(FFmpeg) 内核。
    /// 判据（与 VidHub / 现有 HLS 分流同源）：
    ///   - 容器不是 MP4/M4V/MOV → AVPlayer 不认，走 KSPlayer
    ///   - MP4 但视频编码是 hev1 tag / 非硬解编码（VC-1、MPEG-2、VP8…）→ 走 KSPlayer
    /// 探不到编码时按容器判断（宁可让 KSPlayer 兜底，也不退化回烧 CPU 的 HLS）。
    private static func shouldUseKSPlayer(ext: String, codec: String, tag: String) -> Bool {
        if !directPlayExts.contains(ext) { return true }
        if tag == "hev1" { return true }
        if codec.isEmpty { return false }  // 探不到就信容器，MP4 走系统
        // iPad 硬解吃得下的编码保持系统路径；其余交给 FFmpeg 软解
        return !nativeVideoCodecs.contains(codec)
    }

    /// 短视频 MP4 快车道守卫：有随片源下发的 hint 时，先用它判一次内核。
    /// - 判 KS：不能走 AVPlayer 同步直连（hev1 / 非硬解编码会黑屏）→ 交给 resolvePlayback 走 KS。
    /// - 判系统：保持零等待直连（快车道的意义）。
    /// - 无 hint：维持旧行为直接直连（未回填片源回退，不改现状）。
    func canFastPath(path: String, hintCodec: String?, hintTag: String?) -> Bool {
        guard let hintCodec, !hintCodec.isEmpty else { return true }
        let ext = (path as NSString).pathExtension.lowercased()
        return !Self.shouldUseKSPlayer(ext: ext,
                                       codec: hintCodec.lowercased(),
                                       tag: (hintTag ?? "").lowercased())
    }

    /// 开一个 HLS 会话拿 m3u8 地址。
    /// 两步：GET /hls 返回 {"sessionId","m3u8Url":"/hls/<id>/index.m3u8"}，
    /// m3u8Url 是**相对路径**，必须拼到 baseURL 上再交给 AVPlayer。
    private func hlsURL(path: String, startAt: Double?, copyVideo: Bool) async throws -> URL {
        // 🔴 必须用严格编码：URLQueryItem 不编码 `+`（Gin 解成空格→路径匹配不上→
        // 后端 os.Stat 失败返回"文件不存在"），也不编码 `#`（被当 fragment 截断）。
        // 降级片源（hev1 的 MP4 / AVI）若路径带 + 或 #，走这里就会随机"无法播放"。
        var parts = ["path=" + encodedQueryValue(path)]
        if copyVideo { parts.append("copyVideo=1") }
        if let s = startAt, s.isFinite, s > 1 {
            parts.append("startTime=" + encodedQueryValue(String(format: "%.3f", s)))
        }
        var comp = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        comp?.path = "/hls"
        comp?.percentEncodedQuery = parts.joined(separator: "&")
        guard let u = comp?.url else {
            throw DataError.server("HLS 地址拼接失败")
        }
        let t0 = AppFileLogger.now()
        let (data, resp) = try await session.data(for: URLRequest(url: u))
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        AppFileLogger.shared.log("HLS", "开会话 copyVideo=\(copyVideo) \(String(format: "%.1fms", (AppFileLogger.now() - t0) * 1000)) status=\(code) path=\((path as NSString).lastPathComponent)")
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw DataError.http(http.statusCode)
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rel = obj["m3u8Url"] as? String, !rel.isEmpty,
              let url = URL(string: rel, relativeTo: baseURL) else {
            throw DataError.server("服务端没有返回 HLS 播放列表")
        }
        return url
    }

    /// 兜底播放：绕开直接播放，让服务端重新封一遍。
    ///
    /// - `copyVideo = true`：只换封装（`-c:v copy`），CPU 几乎不动。
    ///   修的是**容器层面**的问题 —— 最典型的是 MP4 里的 HEVC 用了 `hev1` 这个
    ///   sample entry tag：AVFoundation 只认 `hvc1`，碰到 `hev1` 会把视频轨禁用，
    ///   表现就是「只有声音没有画面」。转成 HLS 分片后 tag 问题自然消失。
    /// - `copyVideo = false`：转 H.264。修的是**编码本身**解不出（VC-1、MPEG-2，
    ///   或设备不支持的 HEVC 规格）。代价是烧 CPU。
    ///
    /// ⚠️ 所以降级要分两级：先试便宜的换封装，还不行再重编码。
    ///   直接上重编码的话，4K 片源丢给 libx264 会卡成幻灯片。
    func fallbackPlayback(path: String,
                          startAt: Double?,
                          copyVideo: Bool,
                          title: String,
                          assetType: String?,
                          assetID: Int?,
                          knownDuration: Double? = nil) async throws -> PlaybackTarget {
        let url = try await hlsURL(path: path, startAt: startAt, copyVideo: copyVideo)
        let offset = (startAt ?? 0) > 1 ? (startAt ?? 0) : 0
        return PlaybackTarget(url: url, title: title, assetType: assetType, assetID: assetID,
                              startAt: 0, timeOffset: offset,
                              knownDuration: knownDuration, sourcePath: path)
    }

    /// 决定播放方式并给出最终地址。短视频与长视频共用这一套分流，不再有 allowKSPlayer 开关：
    /// 探测结果走统一缓存（客户端 5min + 服务端 playback_info 落库），
    /// AVPlayer 解不了的容器/编码统一交给 KSPlayer 直连，不再为刷流单独开 HLS 会话烧 CPU。
    func resolvePlayback(path: String,
                         startAt: Double?,
                         title: String,
                         assetType: String?,
                         assetID: Int?,
                         knownDuration: Double? = nil,
                         hintCodec: String? = nil,
                         hintTag: String? = nil) async throws -> PlaybackTarget {
        let ext = (path as NSString).pathExtension.lowercased()

        let codec: String
        let tag: String
        if let hintCodec, !hintCodec.isEmpty {
            // 列表/详情接口随片源一起下发的 ffmpeg 口径探测结果（服务端只读缓存，零探测）。
            // 命中就本地判内核，不再请求 /api/playback/info。
            // 同时写进本地缓存，后续 restartHLS / 重进都用同一份结果，全程零请求。
            codec = hintCodec.lowercased()
            tag = (hintTag ?? "").lowercased()
            PlaybackInfoStore.shared.set(path, PlaybackInfo(
                container: nil, videoCodec: hintCodec, videoTag: hintTag, audioCodec: nil))
        } else {
            let info = try? await playbackInfo(path: path)
            codec = info?.videoCodec?.lowercased() ?? ""
            tag = info?.videoTag?.lowercased() ?? ""
        }

        // === 渐进分流 ===
        // AVPlayer 播不了的容器/编码 → KSPlayer(FFmpeg) 直连原始流。
        // 不再开 HLS 会话烧服务端 CPU，也绕开了 hev1 / 开放 GOP seek 黑屏等一堆封装坑。
        // KSPlayer 解不了时引擎会报 failure（界面有错误面板），此版不做 HLS 兜底。
        if Self.shouldUseKSPlayer(ext: ext, codec: codec, tag: tag),
           let url = ksStreamURL(path: path) {
            return PlaybackTarget(url: url, title: title, assetType: assetType, assetID: assetID,
                                  startAt: startAt ?? 0, timeOffset: 0,
                                  knownDuration: knownDuration, sourcePath: path,
                                  usesKSPlayer: true)
        }

        // MP4 里装 HEVC 有两种 sample entry：`hvc1` 才是 Apple 要的那种。
        // ffmpeg / 部分封装工具写出来的是 `hev1`，AVFoundation 碰上会**直接禁用视频轨** ——
        // 不报错、status 照样 readyToPlay，表现就是「只有声音没有画面」。
        // 所以 tag 是 hev1 时不能直连，得先让服务端重新封装一遍。
        // （库里 x265 的 MP4 基本全是 hev1，抽 120 部无一例外。）
        if Self.directPlayExts.contains(ext), tag != "hev1" {
            guard let url = streamURL(path: path) else {
                throw DataError.server("播放地址拼接失败")
            }
            return PlaybackTarget(url: url, title: title, assetType: assetType, assetID: assetID,
                                  startAt: startAt ?? 0, timeOffset: 0,
                                  knownDuration: knownDuration, sourcePath: path)
        }

        // 探不到编码时按「能 copy」乐观处理。反过来的兜底是灾难性的：
        // 猜成「要重编码」会把 4K 片源丢给 libx264，几帧一秒，那才真的播不动。
        let copyVideo = codec.isEmpty || Self.nativeVideoCodecs.contains(codec)
        let url = try await hlsURL(path: path, startAt: startAt, copyVideo: copyVideo)

        // HLS 的时间轴是从 -ss 那个点重新开始的，上报进度要加回基准
        let offset = (startAt ?? 0) > 1 ? (startAt ?? 0) : 0
        return PlaybackTarget(url: url, title: title, assetType: assetType, assetID: assetID,
                              startAt: 0, timeOffset: offset,
                              knownDuration: knownDuration, sourcePath: path)
    }

    // MARK: - 请求辅助

    private func request<T: Decodable>(_ path: String, method: String = "GET", json: [String: Any]? = nil) async throws -> T {
        var req = URLRequest(url: url(path))
        req.httpMethod = method
        if let json {
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let t0 = AppFileLogger.now()
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        AppFileLogger.shared.log("HTTP", "\(method) \(path) \(String(format: "%.1fms", (AppFileLogger.now() - t0) * 1000)) status=\(code) bytes=\(data.count)")
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            if let err = try? decoder.decode(ErrorResponse.self, from: data), !err.error.isEmpty {
                AppFileLogger.shared.log("HTTP", "\(path) 服务端错误: \(err.error)", level: "E")
                throw DataError.server(err.error)
            }
            throw DataError.http(http.statusCode)
        }
        return try decoder.decode(T.self, from: data)
    }

    /// 带 query items 的请求（自动正确编码）
    private func request<T: Decodable>(_ path: String, queryItems: [URLQueryItem]) async throws -> T {
        var comp = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        comp?.path = path
        comp?.queryItems = queryItems
        guard let finalURL = comp?.url else { throw DataError.server("URL 构造失败") }
        var req = URLRequest(url: finalURL)
        req.httpMethod = "GET"
        let t0 = AppFileLogger.now()
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        // 只记 path + 关键 query 名（不记 path 参数值，路径可能很长）
        let keys = queryItems.map { $0.name }.joined(separator: ",")
        AppFileLogger.shared.log("HTTP", "GET \(path) [\(keys)] \(String(format: "%.1fms", (AppFileLogger.now() - t0) * 1000)) status=\(code) bytes=\(data.count)")
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            if let err = try? decoder.decode(ErrorResponse.self, from: data), !err.error.isEmpty {
                AppFileLogger.shared.log("HTTP", "\(path) 服务端错误: \(err.error)", level: "E")
                throw DataError.server(err.error)
            }
            throw DataError.http(http.statusCode)
        }
        return try decoder.decode(T.self, from: data)
    }

    // MARK: - 认证

    /// remember=true → 后端 session cookie 给 30 天（否则 24h）
    func login(username: String, password: String, remember: Bool = true) async throws -> User {
        let resp: LoginResponse = try await request(
            "/api/auth/login", method: "POST",
            json: ["username": username, "password": password, "remember": remember]
        )
        return resp.user
    }

    func fetchCurrentUser() async throws -> User {
        let resp: LoginResponse = try await request("/api/auth/me")
        return resp.user
    }

    // MARK: - DataProviding

    func fetchStats() async throws -> HomeStats {
        async let libsReq: [Library] = request("/api/libraries")
        async let shortsReq: ShortsCountResponse = request("/api/shorts/count")

        let (libs, shorts) = try await (libsReq, shortsReq)

        var stats = HomeStats()
        stats.libraryCount = libs.count
        for lib in libs {
            // ⚠️ 后端 media.type 是 "tv" 不是 "series"（只有搜索接口兼容 "series" 别名）
            switch lib.type {
            case "movie": stats.movieCount += lib.itemCount
            case "tv", "series": stats.seriesCount += lib.itemCount
            case "photo": stats.photoCount += lib.itemCount
            default: break
            }
        }
        stats.shortCount = shorts.total
        return stats
    }

    func fetchResume(limit: Int) async throws -> [UnifiedAsset] {
        let resp: ItemsResponse<UnifiedAsset> = try await request("/api/actions/resume?limit=\(limit)")
        return resp.items.map { resolveAsset($0) }
    }

    func fetchFavorites(limit: Int) async throws -> [UnifiedAsset] {
        let (items, _) = try await fetchActionAssets(action: .favorite, page: 1, size: limit)
        return items
    }

    func fetchHistory(limit: Int) async throws -> [UnifiedAsset] {
        let (items, _) = try await fetchActionAssets(action: .history, page: 1, size: limit)
        return items
    }

    func fetchActionAssets(action: AssetActionKind, page: Int, size: Int) async throws -> (items: [UnifiedAsset], total: Int) {
        let resp: ActionListResponse = try await request("/api/actions/list", queryItems: [
            URLQueryItem(name: "action", value: action.rawValue),
            URLQueryItem(name: "type", value: "all"),
            URLQueryItem(name: "page", value: "\(page)"),
            URLQueryItem(name: "size", value: "\(size)"),
        ])
        return (resp.items.map { resolveAsset($0) }, resp.total)
    }

    func fetchRecent(limit: Int) async throws -> [RecentItem] {
        let resp: ItemsResponse<RecentItem> = try await request("/api/recent?limit=\(limit)")
        return resp.items.map { resolveRecent($0) }
    }

    func fetchPhotos(limit: Int, offset: Int, exclude: [Int] = []) async throws -> [Photo] {
        // ⚠️ 不传 lib：后端会在「当前用户有权限的所有照片库」里随机，
        // 而不是只抽某一个照片库（此前 photoLibraryID() 只取第一个 photo 库）。
        var url = "/api/photos/random?size=\(limit)"
        if !exclude.isEmpty {
            url += "&exclude=\(exclude.map(String.init).joined(separator: ","))"
        }
        let resp: ItemsResponse<Photo> = try await request(url)
        return resp.items.map { resolvePhoto($0) }
    }

    /// 图片详情（看图器信息卡片）。GET /api/photo/:id → {photo:{...}}
    func fetchPhotoDetail(id: Int) async throws -> PhotoDetail {
        let resp: PhotoDetailResponse = try await request("/api/photo/\(id)")
        return resp.photo
    }

    /// 人脸检测结果。GET /api/photos/:id/faces → {faces:[{id,bbox,det_score}]}
    /// 某张照片的人脸。带 threshold=0.40 让后端 LEFT JOIN 聚类映射表，
    /// 每项多返回 person_id / person_name / person_face_count（点头像跳人物页用）。
    func fetchPhotoFaces(photoId: Int, threshold: Double = 0.40) async throws -> [PhotoFace] {
        let resp: PhotoFacesResponse = try await request(
            "/api/photos/\(photoId)/faces",
            queryItems: [URLQueryItem(name: "threshold", value: String(threshold))]
        )
        return resp.faces
    }

    /// 播放中点「检测人脸」：把当前画面的人脸检测后写入 fr_* 统一人脸系统。
    /// POST /api/video-face-probe {media_id,t,medium,frame_base64?} → {ok:true,data:{...}}。
    /// 传 frame_base64（当前帧 JPEG data URI）时后端直接解码检测，绕开挂载盘读 4K 帧
    /// （1~2s vs 约 14s）；截图不可用时省略该字段，后端回退 t±window 抓帧。
    /// medium 按资源来源传 media / album_video / short_video，决定后端去哪张表查文件路径。
    func probeFaceAtTime(mediaID: Int, t: Double, medium: String,
                         frameBase64: String? = nil) async throws -> FaceProbeResult {
        var body: [String: Any] = ["media_id": mediaID, "t": t, "medium": medium]
        if let frameBase64 { body["frame_base64"] = frameBase64 }
        let resp: FaceProbeResponse = try await request(
            "/api/video-face-probe", method: "POST", json: body
        )
        return resp.data
    }

    /// 相似图片。GET /api/photos/:id/similar?method=phash|clip&limit=n → {similar:[...]}
    func fetchSimilarPhotos(photoId: Int, method: String, limit: Int = 50) async throws -> [SimilarPhoto] {
        let resp: SimilarPhotosResponse = try await request(
            "/api/photos/\(photoId)/similar",
            queryItems: [
                URLQueryItem(name: "method", value: method),
                URLQueryItem(name: "limit", value: "\(limit)"),
            ]
        )
        return resp.similar
    }

    /// 人脸头像缩略图
    func faceThumbURL(_ id: Int, size: Int = 600) -> URL? {
        makeURL("/face-thumb", queryItems: [
            URLQueryItem(name: "id", value: "\(id)"),
            URLQueryItem(name: "size", value: "\(size)"),
        ])
    }

    /// 人物封面（上半身标准肖像）。参数是**簇 id**，不是人脸 id。
    ///
    /// 由离线打分流程（portrait 取景 + 站姿/正面判据）按簇产出，只有达标簇才有图，
    /// 其余簇返回 404 → 调用方回退到 `faceThumbURL` 的人脸裁剪图。
    func personCoverURL(_ clusterId: Int) -> URL? {
        makeURL("/person-cover", queryItems: [
            URLQueryItem(name: "id", value: "\(clusterId)"),
        ])
    }

    func search(query: String) async throws -> [UnifiedAsset] {
        // ⚠️ 别再请求 type=all：后端 all 分支返回的是分组 map
        //（{movie:[...], tv:[...], album:[...], library:[...]}），
        // 既没有 items/total 也没有 photo。跨类型统一走客户端并发聚合。
        let page = try await searchGrouped(query: query, types: ["movie", "tv", "album", "photo"],
                                           page: 1, size: 20)
        return page.items.compactMap { resolveSearchItem($0) }
    }

    // MARK: - 媒体详情

    func fetchMediaDetail(id: Int) async throws -> MediaDetail {
        var detail: MediaDetail = try await request("/api/media/\(id)")
        // ⚠️ makeURL 返回 URL?，用 flatMap 而不是 `.map { } ?? nil`
        // （map 会得到 URL??，那种靠 ?? nil 压平的写法会招编译器警告）
        detail.posterURL = detail.posterImageId.flatMap { makeURL("/media-image", queryItems: [
            URLQueryItem(name: "id", value: "\($0)"),
            URLQueryItem(name: "size", value: "600"),
        ]) }
        detail.backdropURL = detail.fanartImageId.flatMap { makeURL("/media-image", queryItems: [
            URLQueryItem(name: "id", value: "\($0)"),
        ]) }
        // 剧照 relative → absolute
        if !detail.stills.isEmpty {
            detail.stills = detail.stills.compactMap { resolve($0) }
        }
        // 🔴 演员头像也要 resolve：/api/media/:id 的 actors[].thumb 是
        // "/raw?path=<Windows 路径>" 相对串（后端 media.go 两处直接拼接、未编码），
        // Actor 解码只做了 URL(string:) → 得到没有 host 的相对 URL。
        // 之前这里只 resolve 了 poster / backdrop / stills，RemoteImage 拿着
        // 相对 URL 必然加载失败 → 电影详情页演员全是占位图，
        // 而演员库 / 演员详情页（走 /api/actors，返回已编码串且显式 resolve）正常。
        if !detail.actors.isEmpty {
            detail.actors = detail.actors.map(resolveActor)
        }
        return detail
    }

    private func resolveActor(_ a: Actor) -> Actor {
        var x = a
        x.thumbURL = resolveActorThumb(a.thumbURL)
        return x
    }

    /// 把 /raw?path= 里的原始 Windows 路径（中文 / 空格 / 反斜杠）规范化编码，再拼上 host。
    /// URLComponents 解析不了时退回普通 resolve，保证不会比修之前更差。
    private func resolveActorThumb(_ raw: URL?) -> URL? {
        guard let raw, raw.scheme == nil else { return resolve(raw) }
        guard var comp = URLComponents(string: raw.absoluteString),
              var items = comp.queryItems,
              let idx = items.firstIndex(where: { $0.name == "path" }),
              let path = items[idx].value else {
            return resolve(raw)
        }
        items[idx] = URLQueryItem(name: "path", value: path)
        comp.queryItems = items
        guard let normalized = comp.string else { return resolve(raw) }
        return URL(string: normalized, relativeTo: baseURL) ?? resolve(raw)
    }

    // MARK: - 人物（人脸聚类）

    /// 人物列表。GET /api/persons?page&size&sort&q
    /// sort：face_count（默认，照片多的在前）/ name
    func fetchPersons(page: Int = 1, size: Int = 60, sort: String = "face_count", q: String? = nil) async throws -> (items: [Person], total: Int) {
        var qi: [URLQueryItem] = [
            URLQueryItem(name: "page", value: "\(page)"),
            URLQueryItem(name: "size", value: "\(size)"),
            URLQueryItem(name: "sort", value: sort),
        ]
        if let q, !q.isEmpty { qi.append(URLQueryItem(name: "q", value: q)) }
        let resp: PersonsPageResponse = try await request("/api/persons", queryItems: qi)
        return (resp.persons, resp.total)
    }

    /// 人物照片。GET /api/persons/:id/photos?page&size
    /// ⚠️ 后端返回的 photos 项字段（id/file_name/library_id/width/height/album_id）
    /// 与 Photo 的 CodingKeys 全对齐，直接解成 [Photo]，复用 resolvePhoto 拼地址
    func fetchPersonPhotos(personId: Int, page: Int = 1, size: Int = 60, libraryId: Int? = nil) async throws -> (items: [Photo], total: Int) {
        var items = [
            URLQueryItem(name: "page", value: "\(page)"),
            URLQueryItem(name: "size", value: "\(size)"),
        ]
        if let libraryId { items.append(URLQueryItem(name: "library_id", value: "\(libraryId)")) }
        let resp: PersonPhotosResponse = try await request(
            "/api/persons/\(personId)/photos", queryItems: items
        )
        return (resp.photos.map { resolvePhoto($0) }, resp.total)
    }

    /// 人物三个 tab 按媒体库分布（只读，逻辑合并整组 + photo_id 去重）
    func fetchPersonLibraryBreakdown(personId: Int) async throws -> PersonLibraryBreakdown {
        try await request("/api/persons/\(personId)/library-breakdown", queryItems: [
            URLQueryItem(name: "threshold", value: "0.40"),
        ])
    }

    /// 人物档案列表。GET /api/person-profiles?page&size
    /// 列表项 JSON 与 /person-profiles/:id 完全同构，直接解成 PersonProfile。
    /// 只有挂了档案的人物会返回（约 976 条）；其余人物走 /persons，没有这些字段。
    func fetchPersonProfiles(page: Int = 1, size: Int = 300) async throws -> (items: [PersonProfile], total: Int) {
        struct Resp: Codable {
            let profiles: [PersonProfile]
            let total: Int
        }
        let resp: Resp = try await request("/api/person-profiles", queryItems: [
            URLQueryItem(name: "page", value: "\(page)"),
            URLQueryItem(name: "size", value: "\(size)"),
        ])
        return (resp.profiles, resp.total)
    }

    /// 人物档案（thenude 匹配结果）。GET /api/person-profiles/:id
    /// ⚠️ 没匹配到档案的人物同样返回 200，只是 meta 为空对象；
    ///    展示前用 PersonProfile.hasDetails 判断，别把空档案当成有资料。
    func fetchPersonProfile(personId: Int, threshold: Double = 0.40) async throws -> PersonProfile {
        try await request("/api/person-profiles/\(personId)", queryItems: [
            URLQueryItem(name: "threshold", value: String(format: "%.2f", threshold)),
        ])
    }

    /// 人物相册（网页版资料页「相册」tab 同源）。GET /api/persons/:id/albums
    /// 只读聚合，不建表不写库；threshold 固定 0.40 与档案页口径一致。
    func fetchPersonAlbums(personId: Int, page: Int = 1, size: Int = 60, libraryId: Int? = nil) async throws
        -> (albums: [PersonAlbum], total: Int, unassigned: Int) {
        struct Resp: Codable {
            let albums: [PersonAlbum]
            let total: Int
            let unassigned: Int
        }
        var items = [
            URLQueryItem(name: "page", value: "\(page)"),
            URLQueryItem(name: "size", value: "\(size)"),
            URLQueryItem(name: "threshold", value: "0.40"),
        ]
        if let libraryId { items.append(URLQueryItem(name: "library_id", value: "\(libraryId)")) }
        let resp: Resp = try await request("/api/persons/\(personId)/albums", queryItems: items)
        return (resp.albums, resp.total, resp.unassigned)
    }

    /// 人物视频关联（网页版资料页「视频」tab 同源）。GET /api/person-media-hub/videos
    /// 只返回经人工复核 verdict='confirmed' 的正式关联，候选不会出现在正式列表里。
    /// 这个插件路由走 /api 前缀、带宿主 AuthMiddleware，与其它人物接口同一鉴权口径。
    func fetchPersonVideos(personId: Int, page: Int = 1, size: Int = 60, libraryId: Int? = nil) async throws
        -> (videos: [PersonVideo], total: Int) {
        struct Resp: Codable {
            let videos: [PersonVideo]
            let total: Int
        }
        var items = [
            URLQueryItem(name: "person_id", value: "\(personId)"),
            URLQueryItem(name: "page", value: "\(page)"),
            URLQueryItem(name: "size", value: "\(size)"),
        ]
        if let libraryId { items.append(URLQueryItem(name: "library_id", value: "\(libraryId)")) }
        let resp: Resp = try await request("/api/person-media-hub/videos", queryItems: items)
        // cover_url / backdrop_url 都是后端返回的相对路径（/media-cover?path=...），
        // resolve 成完整 URL 再交给 RemoteImage（与演员头像 resolve 同一口径）。
        let videos = resp.videos.map { v -> PersonVideo in
            var r = v
            r.coverURL = resolve(v.coverURL)
            r.backdropURL = resolve(v.backdropURL)
            return r
        }
        return (videos, resp.total)
    }

    // MARK: - 演员

    /// 演员库列表。GET /api/actors?page&size&sort&q
    /// sort：count（默认，作品多的在前）/ name
    func fetchActors(page: Int = 1, size: Int = 60, sort: String = "count",
                     descending: Bool = true, q: String? = nil) async throws -> (items: [ActorItem], total: Int, hasMore: Bool) {
        var qi: [URLQueryItem] = [
            URLQueryItem(name: "page", value: "\(page)"),
            URLQueryItem(name: "size", value: "\(size)"),
            URLQueryItem(name: "sort", value: sort),
            // 后端只认 asc；其余（含不传）一律按 DESC 处理
            URLQueryItem(name: "order", value: descending ? "desc" : "asc"),
        ]
        if let q, !q.isEmpty { qi.append(URLQueryItem(name: "q", value: q)) }
        let resp: ActorsPageResponse = try await request("/api/actors", queryItems: qi)
        // thumb 是 /raw?path= 相对地址，resolve 成完整 URL 再交给 RemoteImage
        let items = resp.actors.map { a -> ActorItem in
            var item = a
            item.thumbURL = resolve(a.thumbURL)
            return item
        }
        return (items, resp.total, resp.hasMore)
    }

    /// 演员详情。GET /api/actors/:id → {actor, movies, series}
    func fetchActorDetail(id: Int) async throws -> (profile: ActorProfile, movies: [ActorWork], series: [ActorWork]) {
        let resp: ActorDetailResponse = try await request("/api/actors/\(id)")
        var profile = resp.actor
        profile.thumbURL = resolve(resp.actor.thumbURL)
        return (profile, resp.movies.map(resolveWork), resp.series.map(resolveWork))
    }

    /// 作品海报是 /raw?path= 相对地址，resolve 成完整 URL。
    /// ⚠️ 必须是方法、不能写成局部变量闭包：`let f: (ActorWork) -> ActorWork = { ... }`
    /// 是 escaping 闭包，里面调 resolve 会报「requires explicit use of 'self'」
    ///（map 的闭包参数是非 escaping，所以直接内联写才不报错）。
    private func resolveWork(_ w: ActorWork) -> ActorWork {
        var x = w
        x.posterURL = resolve(w.posterURL)
        return x
    }

    // MARK: - 短视频

    func fetchShortVideos(poolId: Int? = nil, page: Int = 1, size: Int = 60,
                          sort: String = "created", descending: Bool = true,
                          q: String? = nil, cover: String = "all") async throws -> ([ShortVideo], Int) {
        var qi: [URLQueryItem] = [
            URLQueryItem(name: "page", value: "\(page)"),
            URLQueryItem(name: "size", value: "\(size)"),
            URLQueryItem(name: "sort", value: sort),
            // 后端只认 asc；其余（含不传）一律按 DESC 处理
            URLQueryItem(name: "order", value: descending ? "desc" : "asc"),
        ]
        if let poolId, poolId > 0 { qi.append(URLQueryItem(name: "pool", value: "\(poolId)")) }
        if let q, !q.isEmpty { qi.append(URLQueryItem(name: "q", value: q)) }
        if cover != "all" { qi.append(URLQueryItem(name: "cover", value: cover)) }
        let resp: ShortVideosResponse = try await request("/api/shorts/videos", queryItems: qi)
        return (resp.items, resp.total)
    }

    /// 真随机批次：后端 /api/shorts/random 走 `ORDER BY RANDOM()`（n 上限 30）。
    /// 与 fetchShortVideos 的区别是**没有 page/offset**：每次都是全库重新抽，
    /// 所以刷流端要按 id 本地去重，再拼成可持续补充的随机队列。
    /// - Returns: (本批随机视频, 该范围可见总数) —— 响应结构与列表接口一致
    func fetchShortRandomBatch(poolId: Int? = nil, size: Int = 30) async throws -> ([ShortVideo], Int) {
        var qi: [URLQueryItem] = [
            URLQueryItem(name: "n", value: "\(min(max(size, 1), 30))"),
        ]
        if let poolId, poolId > 0 { qi.append(URLQueryItem(name: "pool", value: "\(poolId)")) }
        let t0 = AppFileLogger.now()
        let resp: ShortVideosResponse = try await request("/api/shorts/random", queryItems: qi)
        AppFileLogger.shared.log("RANDOM", "批次 \(String(format: "%.1fms", (AppFileLogger.now() - t0) * 1000)) 返回=\(resp.items.count) 可见池=\(resp.total) pool=\(poolId.map(String.init) ?? "全部")")
        return (resp.items, resp.total)
    }

    /// 同文件夹关联视频（刷流底栏标题入口）。
    /// 后端按 file_path 父目录匹配（/api/shorts/videos/:id/related），
    /// 已排除本条、过滤禁用池/无权限池，返回按文件名排序（上限 200 条）+ 文件夹路径。
    func fetchRelatedShorts(id: Int) async throws -> ([ShortVideo], String) {
        let resp: RelatedShortsResponse = try await request("/api/shorts/videos/\(id)/related")
        return (resp.items, resp.folder)
    }

    func fetchShortPools() async throws -> [ShortPool] {
        let resp: PoolsResponse = try await request("/api/shorts/pools")
        return resp.pools
    }

    // MARK: - 搜索（分类）

    /// 按类型分页搜索。type: movie/tv/album/photo
    /// ⚠️ 不要传 "all"：后端 type=all 走的是 searchAll，返回的是
    /// `{movie:[...], tv:[...], album:[...], library:[...]}` 的**分组 map**，
    /// 既没有 items/total，也不含 photo —— 用 items 解必然空/失败。
    /// 需要「全部 / 影视」这种跨类型的，用 searchGrouped 自己并发聚合。
    func searchItems(query: String, type: String, page: Int = 1, size: Int = 60) async throws -> SearchPage {
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        let resp: SearchResponse = try await request(
            "/api/search", queryItems: [
                URLQueryItem(name: "q", value: encoded),
                URLQueryItem(name: "type", value: type),
                URLQueryItem(name: "page", value: "\(page)"),
                URLQueryItem(name: "size", value: "\(size)"),
            ]
        )
        // 相册 / 拍摄集 / 照片的返回里没有 type 字段，用请求类型回填，
        // 否则 UI 分不清这条该跳详情页还是相册（原先默认 "movie"，点相册会跳到影视详情）
        var items = resp.items
        for i in items.indices { items[i].fillType(type) }
        let hasMore = resp.hasMore ?? (resp.total > 0 ? items.count < resp.total : items.count >= size)
        return SearchPage(items: items, total: resp.total, hasMore: hasMore)
    }

    /// 跨类型聚合搜索（「全部」「影视」用）。后端没有可用的 all 分页接口，
    /// 所以客户端对每种类型各发一次，合并成一个列表。
    /// - 每组各取 size 条；任一组还有下一页 → 整组 hasMore = true
    func searchGrouped(query: String, types: [String], page: Int = 1, size: Int = 30) async throws -> SearchPage {
        var collected: [SearchItem] = []
        var anyMore = false
        var total = 0
        try await withThrowingTaskGroup(of: SearchPage.self) { group in
            for t in types {
                group.addTask { try await self.searchItems(query: query, type: t, page: page, size: size) }
            }
            for try await p in group {
                collected.append(contentsOf: p.items)
                if p.hasMore { anyMore = true }
                if p.total > 0 { total += p.total }
            }
        }
        return SearchPage(items: collected, total: total, hasMore: anyMore)
    }

    /// 分类计数（用于搜索页 Tab 角标），走独立 /totals 端点
    func searchTotals(query: String) async throws -> [String: Int] {
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        let resp: [String: Int] = try await request("/api/search/totals", queryItems: [
            URLQueryItem(name: "q", value: encoded)
        ])
        return resp
    }

    // MARK: - CLIP 语义搜索（以文搜图）

    /// 语义搜索：把查询文本交给 CLIP 编码，再和照片向量做相似度匹配。
    /// 支持任意自然语言描述（"海边的日落"、"穿红衣服的人"），不依赖文件名/标签。
    ///
    /// ⚠️ 三条前提，缺一不可，否则一定没结果：
    /// ① 服务端加载了 CLIP 模型 —— 没加载时后端返回
    ///    503 + {"error":"CLIP 模型未加载，语义搜索不可用"}，request 会把它转成
    ///    DataError.server(这段话)，UI 直接显示原文最清楚；
    /// ② 照片已经跑过 AI 分析（CLIP 向量写进 photo_emb_* 表）—— 没跑过的话
    ///    相似度搜不到任何东西，表现为「零结果」而不是报错；
    /// ③ 只对照片生效，影视/相册/拍摄集没有语义向量。
    func semanticSearch(query: String,
                        libraryId: Int? = nil,
                        limit: Int = 60,
                        offset: Int = 0,
                        threshold: Double = 0.18) async throws -> SemanticSearchPage {
        var items: [URLQueryItem] = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "limit", value: "\(limit)"),
            URLQueryItem(name: "offset", value: "\(offset)"),
            URLQueryItem(name: "threshold", value: "\(threshold)"),
        ]
        if let libraryId { items.append(URLQueryItem(name: "library_id", value: "\(libraryId)")) }
        let resp: SemanticSearchResponse = try await request("/api/photos/semantic-search", queryItems: items)
        return SemanticSearchPage(results: resp.results ?? [], total: resp.total ?? resp.results?.count ?? 0,
                                  model: resp.model, annUsed: resp.annUsed)
    }


    // MARK: - 结果解析（拼完整 URL）

    private func resolveAsset(_ a: UnifiedAsset) -> UnifiedAsset {
        var asset = a
        asset.coverURL = resolve(a.coverURL)
        asset.backdropURL = resolve(a.backdropURL)
        // 播放地址：只有直连容器（MP4/M4V/MOV）能同步拼出来。
        // MKV / AVI / WMV 要先找服务端开 HLS 会话，播的时候再走 resolvePlayback 异步拿。
        // ⚠️ 条件必须写成 (a.type == .media || a.type == .short) 加括号：
        // && 优先级高于 ||，不加括号会被解析成 "(path 非空 && media) || short"，
        // 于是短视频即使 path 为空也会拼出一个 path= 的空地址
        if let path = a.playablePath {
            asset.playbackURL = streamURL(path: path)
        }
        return asset
    }

    private func resolveRecent(_ item: RecentItem) -> RecentItem {
        var r = item
        // 🔴 最近入库卡片必须带 fast=1：缩略图缓存缺失时后端不再同步跑 FFmpeg
        //（排队 2s + 解码最多 20s + 并发闸门），直接降级出原图，避免一屏卡片被
        // 少数没缩略图的拖死。缩略图留给正常浏览详情页的请求按需生成。
        // 其它页面 URL 不带此参数，不受影响（与网页端 HomePageV3 同口径）。
        if let coverPhotoId = r.coverPhotoId {
            r.coverURL = makeURL("/photo", queryItems: [
                URLQueryItem(name: "id", value: "\(coverPhotoId)"),
                URLQueryItem(name: "size", value: "600"),
                URLQueryItem(name: "fast", value: "1"),
            ])
        } else if let posterId = r.posterImageId {
            r.coverURL = makeURL("/media-image", queryItems: [
                URLQueryItem(name: "id", value: "\(posterId)"),
                URLQueryItem(name: "size", value: "600"),
                URLQueryItem(name: "fast", value: "1"),
            ])
        }
        return r
    }

    private func resolvePhoto(_ p: Photo) -> Photo {
        var photo = p
        photo.thumbURL = makeURL("/photo", queryItems: [
            URLQueryItem(name: "id", value: "\(p.id)"),
            URLQueryItem(name: "size", value: "600"),
        ])
        photo.fullURL = makeURL("/photo", queryItems: [
            URLQueryItem(name: "id", value: "\(p.id)"),
            // ⚠️ 必须显式要原图：不传 size 时后端默认给 400 缩略图，看图器会糊
            URLQueryItem(name: "size", value: "original"),
        ])
        return photo
    }

    private func resolveSearchItem(_ item: SearchItem) -> UnifiedAsset? {
        let isPhoto = item.hasThumb != nil || item.albumId != nil || item.folderName != nil
        let type: AssetType = isPhoto ? .photo : .media
        // ⚠️ title 是非可选 String（默认 ""），写 `item.title ?? ...` 会被警告
        // "left side of nil coalescing operator has non-optional type"。
        // 直接用模型自带的 titleText：title → displayName → folderName → ""
        let title = item.titleText
        guard !title.isEmpty else { return nil }

        var cover: URL?
        if let posterId = item.posterImageId {
            cover = makeURL("/media-image", queryItems: [
                URLQueryItem(name: "id", value: "\(posterId)"),
                URLQueryItem(name: "size", value: "600"),
            ])
        } else if isPhoto {
            cover = makeURL("/photo", queryItems: [
                URLQueryItem(name: "id", value: "\(item.id)"),
                URLQueryItem(name: "size", value: "600"),
            ])
        }
        return UnifiedAsset(id: item.id, type: type, title: title, coverURL: cover)
    }

    private func photoLibraryID() async throws -> Int {
        if let id = cachedPhotoLibID { return id }
        let libs: [Library] = try await request("/api/libraries")
        guard let photoLib = libs.first(where: { $0.type == "photo" }) else {
            throw DataError.server("未找到照片媒体库")
        }
        cachedPhotoLibID = photoLib.id
        return photoLib.id
    }

    // MARK: - 相册 / 影视列表

    /// 相册列表。GET /api/photos?lib=x&page=1&size=60（返回 folders 数组）
    /// sort：updated_desc / updated_asc / release_desc / release_asc / name_asc / name_desc / random
    func fetchAlbums(libID: Int, page: Int = 1, size: Int = 60, sort: String = "updated_desc", q: String? = nil) async throws -> (items: [Album], total: Int) {
        var path = "/api/photos?lib=\(libID)&page=\(page)&size=\(size)&sort=\(sort)"
        if let q, !q.isEmpty {
            let encoded = q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? q
            path += "&q=\(encoded)"
        }
        let resp: AlbumListResponse = try await request(path)
        return (resp.folders, resp.total)
    }

    /// 相册内照片。GET /api/photos?lib=x&albumId=y
    /// ⚠️ lib 是必填（缺失直接 400）；用 albumId 比 folder 精确——
    /// 后端只按 folder_path 匹配，同目录可能被多个库共用
    func fetchAlbumPhotos(albumID: Int, libID: Int, page: Int = 1, size: Int = 120) async throws -> [Photo] {
        let resp: ItemsResponse<Photo> = try await request(
            "/api/photos?lib=\(libID)&albumId=\(albumID)&page=\(page)&size=\(size)"
        )
        return resp.items.map { resolvePhoto($0) }
    }

    /// 相册内视频。GET /api/album-videos/:albumId（方案B：视频独立于 photos 表）
    /// ⚠️ 后端按相册的 (library_id, folder_path) 关联，一次性全量返回、没有分页；
    ///   路由必须是独立前缀 —— /albums/:libraryId/*rest 已被相册标签的 catch-all 占用。
    func fetchAlbumVideos(albumID: Int) async throws -> [AlbumVideo] {
        let resp: ItemsResponse<AlbumVideo> = try await request("/api/album-videos/\(albumID)")
        // 封面是 /raw?path=... 相对地址，必须 resolve 成带 host 的绝对 URL，
        // 否则 RemoteImage 拿相对串直接请求会失败。
        return resp.items.map { v in
            var out = v
            out.coverUrl = resolve(v.coverUrl.flatMap(URL.init(string:)))?.absoluteString
            out.motionUrl = resolve(v.motionUrl.flatMap(URL.init(string:)))?.absoluteString
            return out
        }
    }

    /// VidHub 外播用的相册视频地址。
    /// ⚠️ 必须带 ?token=：/api/album-video 不在 AuthMiddleware 白名单里，
    ///    而 VidHub 是自己来拉这个 URL 的，带不上我们的 session cookie —— 不带会 401。
    ///    只传 id 形式的路径，不要把 file_path（服务器本地 X:\...）拼进去。
    func albumVideoExternalURL(_ video: AlbumVideo) -> URL? {
        let path = video.playUrl ?? "/api/album-video/\(video.id)"
        var items: [URLQueryItem] = []
        if let tok = AppSession.shared.sessionToken, !tok.isEmpty {
            items.append(URLQueryItem(name: "token", value: tok))
        }
        return makeURL(path, queryItems: items)
    }

    /// 影视列表。type: movie / tv；libID 为 nil 时后端返回用户可见媒体库的全集
    /// sort：title / title_desc / year_desc / year_asc / rating_desc / updated_desc / premiered_desc 等
    func fetchMedia(type: String, libID: Int? = nil, page: Int = 1, size: Int = 60, sort: String = "updated_desc", q: String? = nil) async throws -> (items: [MediaItem], total: Int) {
        var path = "/api/media?type=\(type)&page=\(page)&size=\(size)&sort=\(sort)"
        if let libID { path += "&lib=\(libID)" }
        if let q, !q.isEmpty {
            let encoded = q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? q
            path += "&q=\(encoded)"
        }
        let resp: MediaListResponse = try await request(path)
        return (resp.items, resp.total)
    }

    /// 指定类型的媒体库（movie / tv / photo），用于列表页的库筛选
    func libraries(ofType type: String) async throws -> [Library] {
        let libs: [Library] = try await request("/api/libraries")
        return libs.filter { $0.type == type }
    }

    func photoLibraries() async throws -> [Library] {
        try await libraries(ofType: "photo")
    }

    /// 影视库筛选。⚠️ 库表的 type 是 movie/series/mixed，而 /api/media 用 movie/tv，
    /// 直接拿 "tv" 去过滤会得到一个空列表，这里做一次映射
    func mediaLibraries(ofMediaType type: String) async throws -> [Library] {
        let wanted: Set<String> = type == "tv" ? ["series", "tv", "mixed"] : ["movie", "mixed"]
        let libs: [Library] = try await request("/api/libraries")
        return libs.filter { wanted.contains($0.type) }
    }

    /// 影视条目的封面 / 播放地址
    func resolveMedia(_ m: MediaItem) -> (cover: URL?, playback: URL?) {
        var cover: URL?
        if let posterId = m.posterImageId {
            cover = makeURL("/media-image", queryItems: [
                URLQueryItem(name: "id", value: "\(posterId)"),
                URLQueryItem(name: "size", value: "600"),
            ])
        }
        var playback: URL?
        if let path = m.filePath, !path.isEmpty {
            playback = streamURL(path: path)
        }
        return (cover, playback)
    }

    /// 影视条目封面，按方向选（竖版海报 poster / 横版 fanart）
    func mediaCoverURL(_ m: MediaItem, landscape: Bool = false) -> URL? {
        let id = landscape ? (m.fanartImageId ?? m.posterImageId) : m.posterImageId
        guard let id else { return nil }
        return makeURL("/media-image", queryItems: [
            URLQueryItem(name: "id", value: "\(id)"),
            URLQueryItem(name: "size", value: "600"),
        ])
    }

    // MARK: - 行为层（收藏）

    /// 查询单个资产的收藏状态。GET /api/actions/status?type=photo&ids=1 → {states:[{id,favorite}]}
    func fetchFavorite(type: String, id: Int) async throws -> Bool {
        let resp: ActionStatusResponse = try await request("/api/actions/status?type=\(type)&ids=\(id)")
        return resp.states.first(where: { $0.id == id })?.favorite ?? false
    }

    /// 设置 / 取消收藏。POST /api/actions/favorite {type,id,on} → {favorite}
    func setFavorite(type: String, id: Int, on: Bool) async throws -> Bool {
        let resp: FavoriteResponse = try await request(
            "/api/actions/favorite", method: "POST",
            json: ["type": type, "id": id, "on": on]
        )
        return resp.favorite
    }

    // MARK: - 封面生成队列（exp.cover-tasks）

    /// 查询单张照片的封面生成队列状态。GET /api/cover-tasks/status?photo_id=123
    func fetchCoverTaskStatus(photoId: Int) async throws -> (inQueue: Bool, generated: Bool) {
        let resp: CoverTaskStatusResponse = try await request("/api/cover-tasks/status", queryItems: [
            URLQueryItem(name: "photo_id", value: "\(photoId)"),
        ])
        return (resp.inQueue, resp.generated)
    }

    /// 加入 / 取消封面生成队列。POST /api/cover-tasks/toggle {photo_id}
    /// 返回 "added" 或 "removed"。
    func toggleCoverTask(photoId: Int) async throws -> String {
        let resp: CoverTaskToggleResponse = try await request(
            "/api/cover-tasks/toggle", method: "POST",
            json: ["photo_id": photoId]
        )
        return resp.action
    }

    /// 按相册统计封面任务数。GET /api/cover-tasks/count?album_id=123
    /// total = 队列中所有记录（取消会删记录，所以剩下的都算）；generated = 其中已出图的。
    func fetchCoverTaskCount(albumId: Int) async throws -> (total: Int, generated: Int) {
        let resp: CoverTaskCountResponse = try await request("/api/cover-tasks/count", queryItems: [
            URLQueryItem(name: "album_id", value: "\(albumId)"),
        ])
        return (resp.total, resp.generated)
    }

    // MARK: - 行为层（播放进度）

    /// 上报播放位置。POST /api/actions/progress {type,id,position,duration}
    /// position <= 0 时后端会清除该资产的进度记录（看完/从头开始）。
    /// 播放器每 15 秒调一次，关闭时再补一次，失败静默忽略。
    func reportProgress(type: String, id: Int, position: Double, duration: Double) async throws {
        let _: ActionAck = try await request(
            "/api/actions/progress", method: "POST",
            json: ["type": type, "id": id, "position": position, "duration": duration]
        )
    }

    /// 查询单个影视的续播进度。GET /api/actions/status?type=media&ids=<id>
    /// → {states:[{id,favorite,rating,position,duration}]}。没有进度时返回 0。
    func fetchMediaProgress(id: Int) async throws -> (position: Double, duration: Double) {
        let resp: ActionStatusResponse = try await request("/api/actions/status", queryItems: [
            URLQueryItem(name: "type", value: "media"),
            URLQueryItem(name: "ids", value: "\(id)"),
        ])
        let st = resp.states.first(where: { $0.id == id })
        return (st?.position ?? 0, st?.duration ?? 0)
    }

    // MARK: - 内嵌字幕（exp.subtitle 模块）

    /// 一条内嵌字幕轨。text_based=false 的是 PGS/VOBSUB 图形轨，抽不出文字。
    struct SubtitleStream: Decodable {
        let index: Int
        let lang: String?
        let title: String?
        let codec: String?
        let textBased: Bool?
        let isDefault: Bool?

        enum CodingKeys: String, CodingKey {
            case index, lang, title, codec
            case textBased = "text_based"
            case isDefault = "default"
        }
    }

    /// 列内嵌字幕轨。GET /api/subtitle/streams?path=<视频>
    func fetchSubtitleStreams(path: String) async throws -> [SubtitleStream] {
        let resp: SubtitleStreamsResponse = try await request("/api/subtitle/streams", queryItems: [
            URLQueryItem(name: "path", value: path)
        ])
        return resp.streams
    }

    /// 字幕抽取地址（给 VidHub 的 sub 参数用）。
    ///
    /// - URL 带 .srt/.ass 后缀：部分播放器按扩展名认字幕格式，后缀决定服务端
    ///   抽取的目标格式（ASS 源要 .ass 才能原样拷贝保留样式）
    /// - ⚠️ token 必须带：这个 URL 是 VidHub 自己来拉的，带不上我们的 cookie，
    ///   后端 AuthMiddleware 认 query token（见 routes/auth_middleware.go）
    func subtitleExtractURL(path: String, index: Int, asASS: Bool) -> URL? {
        var items = [
            URLQueryItem(name: "path", value: path),
            URLQueryItem(name: "index", value: "\(index)"),
        ]
        if let tok = AppSession.shared.sessionToken, !tok.isEmpty {
            items.append(URLQueryItem(name: "token", value: tok))
        }
        return makeURL("/api/subtitle/extract/subtitle.\(asASS ? "ass" : "srt")", queryItems: items)
    }

    // MARK: - 云端浏览器（cloudlib 本地入库轻表）
    // 🔴 /thumb 与 /raw 都免认证；这里仍带 token 以兼容将来收紧认证的情况
    //（外部播放器场景必须带 token，见 albumVideoExternalURL 的注释）。

    /// 云端图片缩略图（后端 /thumb 直接读本地映射文件，零 115）。
    func cloudThumbURL(path: String) -> URL? {
        cloudURL("/thumb", path: path, extra: [("fast", "1")])
    }

    /// 云端原图 / 视频直链（后端 /raw，Range 流式返回）。
    /// 🔴 缓存策略与相册完全一致：ImageCache 对所有 URL 统一 300s 校验间隔
    ///（ETag/304 + 内存 cost + 磁盘缓存），`cloud=1` 仅作客户端标记（后端忽略），
    /// 不再有云端专属的 7 天校验特例。
    ///
    /// 🔴 `v=2`：动图解码修复（ImageIO 逐帧）之前的旧缓存是 `jpegData()` 存的静态第一帧。
    /// 缓存 key = 整个 URL 的 SHA256，旧 URL 会一直命中旧静态图 → 修复永远看不到。
    /// 加版本号让 URL 变化 → 旧缓存全部自然作废、重新下载成可播放动图。后端忽略多余参数。
    func cloudRawURL(path: String) -> URL? {
        cloudURL("/raw", path: path, extra: [("cloud", "1"), ("v", "2")])
    }

    /// 配置的入库目录列表（含每目录 active 条目数），用于云端浏览器首页。
    /// 后端 hStatus 的 roots 没有 active_items，需按 root_net_path 把 per_root 合并进去。
    func fetchCloudStatus() async throws -> CloudStatusResponse {
        var resp: CloudStatusResponse = try await request("/api/cloudlib/status")
        // 🔴 用下标赋值而不是 Dictionary(uniqueKeysWithValues:)：
        // 后者遇到重复 key 会直接 trap（Fatal error: duplicate keys）杀掉整个 App → 启动全白。
        // per_root 里同一 net_path 挂多个 mount 很常见，去重后必然撞车。
        // 🔴 key 口径 = 后端 Trim(netPath, "/")，只去首尾斜杠（DB 实证 root_key 形如 r18/sehuatang，
        // 内部斜杠保留）。之前用 replacingOccurrences 去掉所有斜杠 → per-root 计数永远匹配不上。
        var counts: [String: Int] = [:]
        for p in resp.perRoot {
            let k = p.rootNetPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            counts[k] = (counts[k] ?? 0) + p.activeItems
        }
        resp.roots = resp.roots.map {
            var r = $0
            r.activeItems = counts[$0.netPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))] ?? 0
            return r
        }
        return resp
    }

    /// 分页查云端入库条目。type: nil / "image" / "video"；root: root_key 筛选；只取 active。
    /// 🔴 dir/q 必须严格编码：目录名常带 `+`（如 "19V+34P_1配额"）和 `#`，
    /// 用 URLQueryItem 会把 `+` 原样留下，Gin c.Query 解成空格 → dir_path 匹配不上
    /// → 看图器「打开所在文件夹」进来一片空。这里走和 /raw 同一套 percentEncodedQuery。
    func fetchCloudItems(type: String? = nil, dir: String? = nil, root: String? = nil, q: String? = nil,
                         limit: Int = 200, offset: Int = 0) async throws -> CloudItemsResponse {
        var parts: [String] = [
            "status=" + encodedQueryValue("active"),
            "limit=" + encodedQueryValue(String(limit)),
            "offset=" + encodedQueryValue(String(offset)),
        ]
        var logKeys = ["status", "limit", "offset"]
        if let type, type != "all" { parts.append("type=" + encodedQueryValue(type)); logKeys.append("type") }
        if let dir, !dir.isEmpty { parts.append("dir=" + encodedQueryValue(dir)); logKeys.append("dir") }
        if let root, !root.isEmpty { parts.append("root=" + encodedQueryValue(root)); logKeys.append("root") }
        if let q, !q.isEmpty { parts.append("q=" + encodedQueryValue(q)); logKeys.append("q") }

        var comp = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        comp?.path = "/api/cloudlib/items"
        comp?.percentEncodedQuery = parts.joined(separator: "&")
        guard let finalURL = comp?.url else { throw DataError.server("URL 构造失败") }
        var req = URLRequest(url: finalURL)
        req.httpMethod = "GET"
        let t0 = AppFileLogger.now()
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        AppFileLogger.shared.log("HTTP", "GET /api/cloudlib/items [\(logKeys.joined(separator: ","))] \(String(format: "%.1fms", (AppFileLogger.now() - t0) * 1000)) status=\(code) bytes=\(data.count)")
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            if let err = try? decoder.decode(ErrorResponse.self, from: data), !err.error.isEmpty {
                AppFileLogger.shared.log("HTTP", "cloudlib/items 服务端错误: \(err.error)", level: "E")
                throw DataError.server(err.error)
            }
            throw DataError.http(code)
        }
        return try decoder.decode(CloudItemsResponse.self, from: data)
    }

    /// 目录卡片列表（对齐网页版 fetchSets）：首页封面网格用。
    /// root: root_key 筛选（nil/空 = 全部）；depths 不传=后端按目录自动选层级。
    /// 🔴 与 fetchCloudItems 同一套严格 percentEncodedQuery 编码（目录名带 +/# 的坑）。
    func fetchCloudSets(root: String? = nil, limit: Int = 60, offset: Int = 0) async throws -> CloudSetsResponse {
        var parts: [String] = [
            "limit=" + encodedQueryValue(String(limit)),
            "offset=" + encodedQueryValue(String(offset)),
        ]
        if let root, !root.isEmpty { parts.append("root=" + encodedQueryValue(root)) }
        var comp = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        comp?.path = "/api/cloudlib/sets"
        comp?.percentEncodedQuery = parts.joined(separator: "&")
        guard let finalURL = comp?.url else { throw DataError.server("URL 构造失败") }
        var req = URLRequest(url: finalURL)
        req.httpMethod = "GET"
        let t0 = AppFileLogger.now()
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        AppFileLogger.shared.log("HTTP", "GET /api/cloudlib/sets [root=\(root?.isEmpty == false)] \(String(format: "%.1fms", (AppFileLogger.now() - t0) * 1000)) status=\(code) bytes=\(data.count)")
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            if let err = try? decoder.decode(ErrorResponse.self, from: data), !err.error.isEmpty {
                AppFileLogger.shared.log("HTTP", "cloudlib/sets 服务端错误: \(err.error)", level: "E")
                throw DataError.server(err.error)
            }
            throw DataError.http(code)
        }
        do {
            return try decoder.decode(CloudSetsResponse.self, from: data)
        } catch {
            // 🔴 解码失败必须落日志：曾因纯视频目录 preview_paths:null 让整页解码失败，
            // UI 只显示「还没有入库内容」，看不出真因。
            AppFileLogger.shared.log("HTTP", "cloudlib/sets 解码失败: \(error) bytes=\(data.count)", level: "E")
            throw error
        }
    }

    /// 云端视频首帧封面（/api/cloudlib/video-cover）：item_id 必填，motion=1 动态 WebP。
    /// 🔴 /api/* 需 session；这里拼 ?token=（外部场景兼容，与 subtitleURL 同做法）。
    func cloudVideoCoverURL(itemId: Int64, motion: Bool = false) -> URL? {
        var items: [URLQueryItem] = [URLQueryItem(name: "item_id", value: "\(itemId)")]
        if motion { items.append(URLQueryItem(name: "motion", value: "1")) }
        if let tok = AppSession.shared.sessionToken, !tok.isEmpty {
            items.append(URLQueryItem(name: "token", value: tok))
        }
        return makeURL("/api/cloudlib/video-cover", queryItems: items)
    }
}

/// GET /api/subtitle/streams 的响应
private struct SubtitleStreamsResponse: Decodable {
    let streams: [APIClient.SubtitleStream]
}

// MARK: - 响应 DTO

private struct LoginResponse: Decodable {
    let user: User
}

private struct ErrorResponse: Decodable {
    let error: String
}

/// 行为层写接口的统一回包：{ok:true}
private struct ActionAck: Decodable {
    let ok: Bool?
}

private struct ItemsResponse<T: Decodable>: Decodable {
    let items: [T]
}

/// GET /api/photo/:id 的响应：photo 对象挂在 photo 键下
private struct PhotoDetailResponse: Decodable {
    let photo: PhotoDetail
}

/// GET /api/photos/:id/faces 的响应：faces 数组
private struct PhotoFacesResponse: Decodable {
    let faces: [PhotoFace]
}

/// GET /api/photos/:id/similar 的响应：similar 数组
private struct SimilarPhotosResponse: Decodable {
    let similar: [SimilarPhoto]
}

/// POST /api/video-face-probe 的响应：结果挂在 data 键下
private struct FaceProbeResponse: Decodable {
    let data: FaceProbeResult
}

/// GET /api/cover-tasks/status 的响应：单张照片的封面生成队列状态
private struct CoverTaskStatusResponse: Decodable {
    let inQueue: Bool
    let generated: Bool

    enum CodingKeys: String, CodingKey {
        case inQueue = "in_queue"
        case generated
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        inQueue = (try? c.decode(Bool.self, forKey: .inQueue)) ?? false
        generated = (try? c.decode(Bool.self, forKey: .generated)) ?? false
    }
}

/// POST /api/cover-tasks/toggle 的响应：加入/取消后的动作
private struct CoverTaskToggleResponse: Decodable {
    let action: String
}

/// GET /api/cover-tasks/count 的响应：某相册的封面任务数
private struct CoverTaskCountResponse: Decodable {
    let total: Int
    let generated: Int

    enum CodingKeys: String, CodingKey {
        case total
        case generated
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // 缺字段按 0 处理，不让整包解码失败把顶栏数字打没了
        total = (try? c.decode(Int.self, forKey: .total)) ?? 0
        generated = (try? c.decode(Int.self, forKey: .generated)) ?? 0
    }
}

/// /api/actions/list 的响应：items + total（分页列表要 total 才知道还有没有下一页）
private struct ActionListResponse: Decodable {
    let items: [UnifiedAsset]
    let total: Int
}

private struct ShortsCountResponse: Decodable {
    let total: Int
}

private struct MediaListResponse: Decodable {
    let items: [MediaItem]
    let total: Int
}

/// /api/photos 的相册列表响应（数组挂在 folders 键下）
private struct AlbumListResponse: Decodable {
    let folders: [Album]
    let total: Int
}

/// GET /api/persons 列表响应
private struct PersonsPageResponse: Decodable {
    let persons: [Person]
    let total: Int
}

/// GET /api/persons/:id/photos 响应（photos 字段与 Photo 的 CodingKeys 全对齐）
private struct PersonPhotosResponse: Decodable {
    let photos: [Photo]
    let total: Int
}

/// GET /api/actors 列表响应
private struct ActorsPageResponse: Decodable {
    let actors: [ActorItem]
    let total: Int
    let hasMore: Bool
}

/// GET /api/actors/:id 响应
private struct ActorDetailResponse: Decodable {
    let actor: ActorProfile
    let movies: [ActorWork]
    let series: [ActorWork]
}

private struct SearchResponse: Decodable {
    let items: [SearchItem]
    let total: Int
    /// 照片分支（Meili / LIKE 回退）会带 has_more；其余分支没有
    let hasMore: Bool?

    enum CodingKeys: String, CodingKey {
        case items, total
        case hasMore = "has_more"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // ⚠️ type=all 返回的是分组 map，没有 items —— 返回空而不是让整批解码失败
        items = (try? c.decode([SearchItem].self, forKey: .items)) ?? []
        total = (try? c.decode(Int.self, forKey: .total)) ?? -1
        hasMore = try? c.decodeIfPresent(Bool.self, forKey: .hasMore)
    }
}

/// 一页搜索结果。total 可能是 -1（照片走 LIKE 回退 / Meili 估算不出来），
/// 所以同时给出 hasMore 供翻页判断，别拿 total 直接比大小。
struct SearchPage {
    let items: [SearchItem]
    let total: Int
    let hasMore: Bool
}

/// 语义搜索一页。total 是**全部**匹配数（已翻页前），翻页用它判断是否还有
struct SemanticSearchPage {
    let results: [SemanticPhotoResult]
    let total: Int
    /// 服务端用的 CLIP 模型名（nil = 响应里没带）
    let model: String?
    /// 是否走了 ANN 索引加速（nil = 响应里没带）
    let annUsed: Bool?
}

/// GET /api/photos/semantic-search 的响应。
/// 注意字段是 results 不是 items，且全部可选（出错时后端只给 error）
private struct SemanticSearchResponse: Decodable {
    let results: [SemanticPhotoResult]?
    let total: Int?
    let model: String?
    let annUsed: Bool?

    enum CodingKeys: String, CodingKey {
        case results, total, model
        case annUsed = "ann_used"
    }
}

/// /api/actions/status 的响应：states 里每项含 id / favorite / rating / position / duration。
/// 字段全部可选：一个资产可能同时存在 favorite / rating / progress 多行，每行只填自己那几个。
private struct ActionStatusResponse: Decodable {
    struct State: Decodable {
        let id: Int
        let favorite: Bool?
        let position: Double?
        let duration: Double?
    }
    let states: [State]
}

private struct FavoriteResponse: Decodable {
    let favorite: Bool
}

private struct ShortVideosResponse: Decodable {
    let items: [ShortVideo]
    let total: Int
}

private struct RelatedShortsResponse: Decodable {
    let items: [ShortVideo]
    let folder: String
}

private struct PoolsResponse: Decodable {
    let pools: [ShortPool]
}

// MARK: - 播放探测缓存
// `GET /api/playback/info` 每次都要让服务端跑一遍 ffprobe 才拿得到编码 / 容器 / tag。
// 同一部片连点两次不该重复付这个代价（尤其是挂载盘上的大文件）。
private final class PlaybackInfoStore: @unchecked Sendable {
    static let shared = PlaybackInfoStore()

    private let lock = NSLock()
    private var items: [String: (date: Date, info: APIClient.PlaybackInfo)] = [:]
    private let ttl: TimeInterval = 300

    func get(_ path: String) -> APIClient.PlaybackInfo? {
        lock.lock(); defer { lock.unlock() }
        guard let hit = items[path], Date().timeIntervalSince(hit.date) < ttl else { return nil }
        return hit.info
    }

    func set(_ path: String, _ info: APIClient.PlaybackInfo) {
        lock.lock(); defer { lock.unlock() }
        items[path] = (Date(), info)
    }
}
