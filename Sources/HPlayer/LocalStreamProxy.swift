import Darwin
import Foundation
import Network
import UIKit

/// 本机播放中转。
///
/// mpv 自带的 FFmpeg 用 GnuTLS 连 115 的 HTTPS 时，握手会被对方直接断开（日志里是
/// `tls: Error in the pull function` / `IO error: End of file`），原画和转码地址都打不开。
/// 这里在本机回环地址上开一个很小的 HTTP 服务：mpv 只连本机，真正的网络请求交给系统的 URLSession
/// （苹果自己的 TLS，和 App 里调 115 接口用的是同一套），并带上 115 需要的 User-Agent / Referer / Cookie。
/// 支持 Range（跳转、边播边存），m3u8 播放列表里的分片地址也会改成走这里。
final class LocalStreamProxy: NSObject, @unchecked Sendable {
    static let shared = LocalStreamProxy()

    /// 所有状态只在这个串行队列上读写（监听、连接、URLSession 回调都在这里）
    let queue = DispatchQueue(label: "app.hplayer.stream-proxy", qos: .userInitiated)
    /// 端口自检可能等待 socket，不能占用转发队列或主线程。
    private let probeQueue = DispatchQueue(label: "app.hplayer.stream-proxy.probe", qos: .utility)
    private var listener: NWListener?
    private var port: UInt16 = 0 {
        didSet { updateHealth { $0.port = port } }
    }
    private let healthLock = NSLock()
    private var healthState = HealthState()
    private var checkingListener = false
    private var lastPortCheck: Bool?
    private var usesCustomPortProbe = false
    private var listenerWaiters: [UUID: (UInt16?) -> Void] = [:]
    private var portProbe: (UInt16) -> Bool = LocalStreamProxy.accepts
    private let customProtocolClasses: [AnyClass]?
    private let delegateQueue: OperationQueue
    private var session: URLSession!
    private var lastSessionRotationUptime: TimeInterval = -.infinity
    private var sessionRotationCount = 0
    /// 每组请求头与流标识一个编号，地址里只带编号，Cookie 不出现在 mpv 的日志里
    private var profiles: [String: StreamProfile] = [:]
    private var profileOrder: [String] = []
    private var streamGenerations: [String: Int] = [:]
    private var tasks: [ObjectIdentifier: UpstreamTaskHandler] = [:]
    private var connections: [ObjectIdentifier: ProxyConnection] = [:]
    private var pendingYieldResumes: [String: DispatchWorkItem] = [:]
    private var prewarms: [String: PrewarmTransfer] = [:]
    private var serialCounter = 0
    private var lastProblem = ""
    /// 最近几次上游出错的记录（带时间）。自动重试好几次之后，最初的出错原因不会被后面的覆盖掉。
    private var problemHistory: [String] = []
    /// 上游连不上、或下载到一半断了时，每次重试前等多久；用完了才把错误交给 mpv。
    /// 115 的服务器偶尔会掐掉连接再拒绝紧接着的新连接，隔一小会儿就恢复了。
    fileprivate var retryDelays: [TimeInterval] = [0.3, 0.8, 1.6, 3.0]
    /// 新换的地址也被 115 拒绝（同一个文件的下载连接太多、请求太密）时，等这么久再试
    fileprivate var refusalDelays: [TimeInterval] = [0.4, 1.0, 2.0]
    /// 115 大文件分段拉取大小（16 MiB）：避免单条超长连接被限速，同时大幅降低高码率原画的 Range 请求频次，防止触发 115 QPS 限流。
    fileprivate var chunkSize: Int64 = 16 * 1_048_576
    /// 新连接首个 Range 分段大小（2 MiB）：快速拿到首包出画并降低连续快滑取消大块传输导致 115 边缘节点挂起的概率；后续分段无缝升回 16 MiB。
    fileprivate var initialChunkSize: Int64 = 2 * 1_048_576
    fileprivate var effectiveInitialChunkSize: Int64 {
        guard chunkSize > 0 else { return 0 }
        return initialChunkSize > 0 ? min(chunkSize, initialChunkSize) : chunkSize
    }
    /// 单次上游请求停滞（已收到响应头后的 0 字节停滞）超时时间；比 URLSession 默认 30s 更早恢复，同时留出 115 CDN 偶发抖动余量。
    fileprivate var stallTimeout: TimeInterval = 10.0
    /// 尚未收到上游 HTTP 响应头（0 字节首包黑洞）时的阶梯超时：
    /// 首轮 2.0s 立刻轮换连接池重试，第 2 轮 3.5s 仍 0 字节则立刻换 115 新直链切 CDN 节点，避免长卡。
    fileprivate var responseHeaderTimeouts: [TimeInterval] = [2.0, 3.5]
    fileprivate var usesCustomResponseHeaderTimeouts = false
    /// HLS 播放列表与分片常位于第三方图床/对象存储 CDN，冷启动与边缘回源偶发 2~6s 首包；
    /// 放宽首包阈值避免误杀正常响应与频繁轮换连接池。
    fileprivate var hlsPlaylistHeaderTimeouts: [TimeInterval] = [5.0, 8.0]
    fileprivate var hlsSegmentHeaderTimeouts: [TimeInterval] = [6.0, 9.0]
    /// HLS 密钥与分片并发预取开关（生产环境默认开启；自定义 URLProtocol 的单测默认关闭以免打乱脚本队列，可由测试显式开启）。
    fileprivate var hlsPrefetchEnabled: Bool = true
    fileprivate var hlsPrefetchConcurrency: Int = RuntimeEnvironment.isContainer ? 2 : 4
    fileprivate var hlsPlaylistCacheTTL: TimeInterval = 15.0
    fileprivate var hlsMaxTotalCacheBytes: Int = RuntimeEnvironment.isContainer ? 8 * 1_048_576 : 20 * 1_048_576
    fileprivate var hlsMaxSinglePrefetchBytes: Int = 8 * 1_048_576
    /// profile -> playlistKey（即使 streamID 为 nil 也能稳定识别 HLS 子分片与健康状态）
    private var playlistProfiles: [String: String] = [:]
    /// 短时缓存刚改写好的 m3u8 内容，消解 FFmpeg 探测 + HLS 解复用器连续两次拉取同一列表的网络往返。
    private var cachedPlaylists: [String: CachedPlaylistResponse] = [:]
    private var cachedPlaylistOrder: [String] = []
    /// 当前活跃 HLS 会话的并发预取状态（同时只保留一份，切集/换清晰度立即取消旧任务并释放内存）。
    private var hlsPrefetchState: HLSPrefetchState?
    /// 当前连接断开后延迟多久再唤醒之前让出的旧连接：避开 FFmpeg 关旧连新之间的毫秒空隙，防止僵尸旧连接复活撞车。
    fileprivate var yieldResumeDelay: TimeInterval = 0.3
    /// 从本机中转开始续传算起，给当前请求一个恢复窗口。播放器在此期间保留 mpv 的缓冲。
    fileprivate static let recoveryGrace: TimeInterval = 7.0
    /// 停滞检测最低有效速率门槛（8 KB/s）；低于该速率持续较长时间才判定节点卡死。
    fileprivate var minHealthySpeed: Double = 8 * 1024 {
        didSet { updateHealth { $0.minHealthySpeed = minHealthySpeed } }
    }
    /// 115 的下载地址有时效，过期（或被 115 收回）后上游回 403。登记了换地址办法的视频，
    /// 中转自己去换新地址、从原来的字节位置接着下，mpv 那边不会断，也不用整个重开。
    /// 键优先使用调用方指定的 streamID（同一个 pickCode 换地址后仍共用），否则回退到原始 URL。
    private var renewals: [String: UpstreamRenewal] = [:]
    private var renewalOrder: [String] = []
    private var playlistEntries: [String: PlaylistEntry] = [:]
    fileprivate let blockCache = StreamBlockCache()
    private static let historyClock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    init(protocolClasses: [AnyClass]? = nil) {
        self.customProtocolClasses = protocolClasses
        self.hlsPrefetchEnabled = (protocolClasses == nil)
        let opQueue = OperationQueue()
        opQueue.maxConcurrentOperationCount = 1
        opQueue.underlyingQueue = queue
        self.delegateQueue = opQueue
        super.init()
        session = makeSession()
        // 手机锁屏或切到别的 App 再回来，系统可能已经收走了监听端口，但监听对象还显示「就绪」。
        // 回到前台时失效缓存并检查一次，端口连不上就丢掉，下次播放时重建。
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async {
                self?.lastPortCheck = nil
                self?.checkListenerIfNeeded()
            }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async {
                self?.purgeHLSCachesOnMemoryWarning()
            }
        }
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        // 测试里换成假的上游
        if let customProtocolClasses { configuration.protocolClasses = customProtocolClasses }
        // 30 秒一个字节都没有才算超时；整个请求不限时（一部电影要读很久）
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 7 * 24 * 3600
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpMaximumConnectionsPerHost = 12
        return URLSession(configuration: configuration, delegate: self, delegateQueue: delegateQueue)
    }

    /// 当底层连接池出现首包黑洞或 `-1005 / ENOTCONN` 时轮换全新 `URLSession`，
    /// 强制后续重试走全新 TCP + TLS 握手，彻底隔离卡死/半关的 Keep-Alive 或 HTTP/2 连接；
    /// 旧会话通过 `finishTasksAndInvalidate()` 优雅收尾，不影响其他活跃流。
    fileprivate func rotateSession(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastSessionRotationUptime >= 1.5 else { return }
        lastSessionRotationUptime = now
        sessionRotationCount += 1
        let old = session
        session = makeSession()
        old?.finishTasksAndInvalidate()
    }

    /// 真的往这个端口连一次。监听对象的状态可能过期（显示就绪，实际端口已被系统收走），以连接结果为准。
    static func accepts(port: UInt16) -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        // 连 socket 都建不出来（句柄耗尽）时没法检查，按正常处理，别因此反复重建监听
        guard descriptor >= 0 else { return true }
        defer { close(descriptor) }
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL, 0) | O_NONBLOCK)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var poller = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
        guard poll(&poller, 1, 300) > 0 else { return false }
        var failure: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &failure, &length)
        return failure == 0
    }

    // MARK: 对外

    /// 提前把本机回环监听拉起来，避免首次打开 115 视频时现建监听。
    func warmUp() {
        queue.async {
            self.ensureListener()
        }
    }

    struct RenewedUpstream: Sendable {
        let url: URL
        let headers: [String: String]?

        init(url: URL, headers: [String: String]? = nil) {
            self.url = url
            self.headers = headers
        }
    }

    /// 拿到 115 原画直链后立刻在后台预热：建立到 CDN 的 TLS 连接并预取片头字节（若检测到 MP4 的 moov 在文件尾，
    /// 再接着预取 moov 区间）写入内存块缓存。mpv 稍后发起请求时若预热仍在进行可直接接管同一条连接，不浪费并发。
    func prewarm(
        url upstream: URL,
        headers: [String: String],
        streamID: String? = nil,
        resume: Bool = false,
        renew: (() async throws -> URL)? = nil,
        renewStream: (() async throws -> RenewedUpstream)? = nil
    ) {
        guard !Self.looksLikePlaylistURL(upstream) else { return }
        queue.async {
            self.ensureListener()
            let key = self.renewalKey(streamID: streamID, upstream: upstream)
            if let renewStream {
                self.registerRenewal(forKey: key, renewStream)
            } else if let renew {
                self.registerRenewal(forKey: key) { RenewedUpstream(url: try await renew()) }
            }
            // 取消其他视频残留的预热任务，避免占用带宽和连接
            for (otherKey, other) in self.prewarms where otherKey != key {
                other.cancel()
                self.prewarms.removeValue(forKey: otherKey)
            }
            // 这个视频已经有活跃播放连接时不再发预热请求，避免和 115 并发数冲突
            let hasActive = self.connections.values.contains { $0.matchesStreamKey(key) && $0.isActiveMediaRequest }
            guard !hasActive, self.prewarms[key] == nil else { return }

            let targetURL = self.currentUpstream(forKey: key, fallback: upstream)
            // 如果片头已经在缓存里（刚播过同片），检查是否需要补预热尾部索引（MP4 moov / MKV Cues）
            if let headHit = self.blockCache.lookup(key: key, start: 0, requestedEnd: 65_535) {
                if case .indexAtTail(let tailStart, let tailEnd, _) = ContainerIndexProbe.inspect(prefix: headHit.data, totalSize: headHit.meta.totalSize),
                   let missing = self.missingCacheRange(forKey: key, start: tailStart, end: tailEnd) {
                    self.startPrewarmTransfer(key: key, url: targetURL, headers: headers,
                                              start: missing.start, end: missing.end, resume: resume, followTailMoov: false)
                }
                return
            }

            let headEnd: Int64 = resume ? (256 * 1024 - 1) : (2 * 1_048_576 - 1)
            self.startPrewarmTransfer(key: key, url: targetURL, headers: headers,
                                      start: 0, end: headEnd, resume: resume, followTailMoov: true)
        }
    }

    private func startPrewarmTransfer(
        key: String,
        url: URL,
        headers: [String: String],
        start: Int64,
        end: Int64,
        resume: Bool,
        followTailMoov: Bool
    ) {
        guard end >= start else { return }
        prewarms[key]?.cancel()
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        let transfer = PrewarmTransfer(
            key: key,
            url: url,
            headers: headers,
            rangeStart: start,
            rangeEnd: end,
            resume: resume,
            followTailMoov: followTailMoov,
            proxy: self
        )
        prewarms[key] = transfer
        transfer.start(request: request)
    }

    private func missingCacheRange(forKey key: String, start: Int64, end: Int64) -> (start: Int64, end: Int64)? {
        guard end >= start else { return nil }
        guard let hit = blockCache.lookup(key: key, start: start, requestedEnd: end) else {
            return (start, end)
        }
        let coveredEnd = start + Int64(hit.data.count) - 1
        guard coveredEnd < hit.resolvedEnd else { return nil }
        return (coveredEnd + 1, hit.resolvedEnd)
    }

    fileprivate func prewarmDidFinish(_ transfer: PrewarmTransfer, nextTailRange: (start: Int64, end: Int64)?) {
        guard prewarms[transfer.key] === transfer else { return }
        prewarms.removeValue(forKey: transfer.key)
        guard let tail = nextTailRange else { return }
        let hasActive = connections.values.contains { $0.matchesStreamKey(transfer.key) && $0.isActiveMediaRequest }
        guard !hasActive else { return }
        guard let missing = missingCacheRange(forKey: transfer.key, start: tail.start, end: tail.end) else { return }
        let targetURL = currentUpstream(forKey: transfer.key, fallback: transfer.url)
        startPrewarmTransfer(key: transfer.key, url: targetURL, headers: transfer.headers,
                             start: missing.start, end: missing.end, resume: transfer.resume, followTailMoov: false)
    }

    fileprivate func takeAdoptablePrewarm(forKey key: String, start: Int64, requestedEnd: Int64?) -> PrewarmTransfer? {
        guard let transfer = prewarms[key], transfer.canBeAdopted(forStart: start, requestedEnd: requestedEnd) else {
            return nil
        }
        prewarms.removeValue(forKey: key)
        return transfer
    }

    fileprivate func cancelPrewarm(forKey key: String) {
        guard let transfer = prewarms.removeValue(forKey: key) else { return }
        transfer.cancel()
    }

    fileprivate func reassignTask(_ task: URLSessionDataTask, to handler: UpstreamTaskHandler) {
        tasks[ObjectIdentifier(task)] = handler
    }

    /// 把网络地址换成本机中转地址；中转服务起不来时返回 nil，调用方就直接用原地址
    func localURL(
        for upstream: URL,
        headers: [String: String],
        streamID: String? = nil,
        renew: (() async throws -> URL)? = nil,
        renewStream: (() async throws -> RenewedUpstream)? = nil,
        playlistRenew: (() async throws -> URL)? = nil
    ) async -> URL? {
        let id = UUID()
        let cancellation = ListenerCancellation()
        return await withTaskCancellationHandler {
            guard !Task.isCancelled else { return nil }
            return await withCheckedContinuation { continuation in
                queue.async {
                    guard !cancellation.isCancelled else {
                        continuation.resume(returning: nil)
                        return
                    }
                    self.listenerWaiters[id] = { port in
                        guard let port, !cancellation.isCancelled else {
                            continuation.resume(returning: nil)
                            return
                        }
                        // 只读取调用方登记的本地清单，不对回环请求传入的文件地址做磁盘访问。
                        let localText: String?
                        if upstream.isFileURL {
                            guard playlistRenew != nil, Self.looksLikePlaylistURL(upstream),
                                  let text = try? String(contentsOf: upstream, encoding: .utf8),
                                  text.hasPrefix("#EXTM3U") else {
                                continuation.resume(returning: nil)
                                return
                            }
                            localText = text
                        } else {
                            localText = nil
                        }
                        self.lastProblem = ""
                        let generation = streamID.map { self.advanceGeneration(for: $0) } ?? 0
                        let isPlaylistRoot = playlistRenew != nil || Self.looksLikePlaylistURL(upstream)
                        let profile = self.register(headers, streamID: streamID, generation: generation, forceUnique: isPlaylistRoot)
                        let key = self.renewalKey(streamID: streamID, upstream: upstream)
                        if let renewStream {
                            self.registerRenewal(forKey: key, renewStream)
                        } else if let renew {
                            self.registerRenewal(forKey: key) { RenewedUpstream(url: try await renew()) }
                        }
                        if let playlistFetch = playlistRenew ?? (Self.looksLikePlaylistURL(upstream) ? renew : nil) {
                            self.registerPlaylistEntry(forKey: key, rootURL: upstream, headers: headers, fetchRoot: playlistFetch)
                            self.markProfileAsPlaylist(profile, key: key)
                        } else if isPlaylistRoot {
                            self.ensurePlaylistEntry(forKey: key, rootURL: upstream, headers: headers)
                            self.markProfileAsPlaylist(profile, key: key)
                        }
                        if streamID != nil {
                            self.preemptOlderConnections(forKey: key, activeGeneration: generation)
                            self.cancelHLSPrefetchIfOwnedByOtherProfile(forStreamKey: key, activeProfile: profile)
                        }
                        if isPlaylistRoot {
                            self.cancelHLSPrefetch(exceptProfile: profile)
                        }
                        if let localText {
                            let body = self.rewritePlaylist(localText, base: upstream, profile: profile, streamKey: key, headers: headers)
                            self.profiles[profile]?.localPlaylist = (upstream, Data(body.utf8))
                        }
                        continuation.resume(returning: Self.localURL(for: upstream, port: port, profile: profile))
                    }
                    // A previously ready listener can later enter .waiting without a new startup timer.
                    self.queue.asyncAfter(deadline: .now() + 2.5) {
                        self.listenerWaiters.removeValue(forKey: id)?(nil)
                    }
                    self.ensureListener()
                }
            }
        } onCancel: {
            cancellation.cancel()
            self.queue.async { self.listenerWaiters.removeValue(forKey: id)?(nil) }
        }
    }

    /// 让当前本机代理地址对应的一条活跃连接立刻中断卡死请求，按需刷新 115 地址并从断点接着续传；
    /// mpv 侧响应流保持不断开（第一层静默恢复）。没有可刷新连接时返回 false。
    @discardableResult
    func refreshActiveUpstream(for localURL: URL) -> Bool {
        queue.sync {
            guard let target = resolve(path: localURL.path) else { return false }
            let key = target.streamID ?? target.playlistKey ?? target.url.absoluteString
            if renewals[key]?.refreshing == true || playlistEntries[key]?.refreshing == true {
                return false
            }
            let isPlaylistProfile = playlistProfiles[target.profile] != nil || playlistEntries[key] != nil
            let candidates = connections.values
                .filter {
                    $0.matchesProfile(target.profile)
                        && (isPlaylistProfile || $0.matchesStreamKey(key))
                        && $0.canRefreshUpstream
                }
                .sorted { $0.serial > $1.serial }
            guard let active = candidates.first else { return false }
            return active.forceRefreshUpstream()
        }
    }

    /// 查询当前播放会话的中转请求。原画只看最新的 Range，HLS 则可能有多个分片在读。
    /// 只读取轻量锁保护的健康快照，不经由 `proxy.queue.sync`，避免高码率传输时阻塞主线程看门狗。
    func isRecovering(for localURL: URL, at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard localURL.host == "127.0.0.1", let parsed = Self.parsePath(localURL.path) else { return false }
        return readHealth { state in
            guard localURL.port == Int(state.port) else { return false }
            let streamID = state.profileStreamIDs[parsed.profile] ?? nil
            let key = streamID ?? state.playlistProfileKeys[parsed.profile] ?? parsed.url.absoluteString
            let active = state.connections.values.filter { $0.profile == parsed.profile && $0.isActiveMediaRequest }
            if state.playlistKeys.contains(key) || state.playlistProfileKeys[parsed.profile] != nil {
                return active.contains { $0.isRecovering(at: uptime) }
            }
            return active.filter { $0.matchesStreamKey(key) }.max { $0.serial < $1.serial }?.isRecovering(at: uptime) == true
        }
    }

    /// 代理层是否正在稳定接收上游数据、等待 mpv 消费本地缓存，或已在内部执行重连/换链。
    /// 上层看门狗据此判断无需打断当前流或反复切换节点；纯锁查询，绝不阻塞在串行转发队列上。
    func isStreamHealthyOrRecovering(for localURL: URL) -> Bool {
        guard let parsed = Self.parsePath(localURL.path) else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        return readHealth { state in
            let streamID = state.profileStreamIDs[parsed.profile] ?? nil
            let key = streamID ?? state.playlistProfileKeys[parsed.profile] ?? parsed.url.absoluteString
            if state.refreshingRenewalKeys.contains(key) || state.refreshingPlaylistKeys.contains(key) {
                return true
            }
            let isPlaylistProfile = state.playlistKeys.contains(key) || state.playlistProfileKeys[parsed.profile] != nil
            // 只有实际播放请求的进度才算健康，旁路预取和缓存命中不能掩盖目标分片卡死。
            return state.connections.values.contains {
                $0.profile == parsed.profile
                    && (isPlaylistProfile || $0.matchesStreamKey(key))
                    && ($0.isActivelyReceivingOrRecovering(at: now, minHealthySpeed: state.minHealthySpeed) || $0.isRecovering(at: now))
            }
        }
    }

    private func readHealth<T>(_ body: (HealthState) -> T) -> T {
        healthLock.lock()
        defer { healthLock.unlock() }
        return body(healthState)
    }

    private func updateHealth(_ body: (inout HealthState) -> Void) {
        healthLock.lock()
        body(&healthState)
        healthLock.unlock()
    }

    fileprivate func updateConnectionHealth(_ id: ObjectIdentifier, _ snapshot: ConnectionHealth) {
        healthLock.lock()
        healthState.connections[id] = snapshot
        healthLock.unlock()
    }

    fileprivate func removeConnectionHealth(_ id: ObjectIdentifier) {
        healthLock.lock()
        healthState.connections.removeValue(forKey: id)
        healthLock.unlock()
    }

    private static func localURL(for upstream: URL, port: UInt16, profile: String) -> URL? {
        let encoded = Data(upstream.absoluteString.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        // 末尾保留原文件名，FFmpeg 靠扩展名判断格式（.m3u8 / .mp4 / .ts）
        let rawName = upstream.lastPathComponent.isEmpty || upstream.lastPathComponent == "/" ? "stream" : upstream.lastPathComponent
        let name = rawName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? "stream"
        return URL(string: "http://127.0.0.1:\(port)/v/\(profile)/\(encoded)/\(name)")
    }

    /// 最近一次上游出错的说明，放进诊断信息
    var problem: String {
        queue.sync { lastProblem }
    }

    /// 最近几次上游出错的完整记录（时间、错误码、已转发多少字节、第几次重试），放进诊断信息
    var problemHistoryLines: [String] {
        queue.sync { problemHistory }
    }

    /// 把系统的网络错误写成一行：说明、错误码，以及底层的系统错误号。
    /// 排查「连不上 115」到底是被拒绝、不可达还是超时，要看后面这几个数字。
    static func summary(of error: Error) -> String {
        let nsError = error as NSError
        var text = "\(NetworkErrorFormatter.message(for: error))（\(nsError.domain) \(nsError.code)"
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            text += "，底层 \(underlying.domain) \(underlying.code)"
        }
        if let domain = nsError.userInfo["_kCFStreamErrorDomainKey"] as? Int,
           let code = nsError.userInfo["_kCFStreamErrorCodeKey"] as? Int {
            text += "，流错误 \(domain)/\(code)"
        }
        return text + "）"
    }

    /// 诊断信息里的最近一次自检结果；诊断不能在主线程重新等待 socket。
    var statusText: String {
        queue.sync {
            guard listener != nil, port != 0 else { return "未启动" }
            guard let lastPortCheck else { return "端口 \(port)，监听已就绪" }
            return "端口 \(port)，上次自检\(lastPortCheck ? "可连接" : "被拒绝（监听已失效，下次打开会重建）")"
        }
    }

    #if DEBUG
    /// 测试用：把记录的端口改成一个没人监听的值，模拟监听被系统收走但状态还显示就绪
    func simulateStalePortForTesting() {
        queue.sync { port = port == 1 ? 2 : 1; lastPortCheck = false }
    }

    func setPortProbeForTesting(_ probe: @escaping (UInt16) -> Bool) {
        queue.sync {
            portProbe = probe
            usesCustomPortProbe = true
            lastPortCheck = nil
        }
    }

    func listenerWaiterCountForTesting() -> Int {
        queue.sync { listenerWaiters.count }
    }

    func setRetryDelaysForTesting(_ delays: [TimeInterval]) {
        queue.sync { retryDelays = delays }
    }

    func setRefusalDelaysForTesting(_ delays: [TimeInterval]) {
        queue.sync { refusalDelays = delays }
    }

    func setChunkSizeForTesting(_ bytes: Int64, initial: Int64? = nil) {
        queue.sync {
            chunkSize = bytes
            if let initial { initialChunkSize = initial }
        }
    }

    func setStallTimeoutForTesting(_ seconds: TimeInterval, minSpeed: Double = 0) {
        queue.sync {
            stallTimeout = seconds
            minHealthySpeed = minSpeed
        }
    }

    func setResponseHeaderTimeoutsForTesting(_ timeouts: [TimeInterval]) {
        queue.sync {
            responseHeaderTimeouts = timeouts
            usesCustomResponseHeaderTimeouts = true
        }
    }

    func setHLSPrefetchForTesting(
        enabled: Bool,
        concurrency: Int = 4,
        maxTotalBytes: Int = 20 * 1_048_576,
        playlistCacheTTL: TimeInterval? = nil
    ) {
        queue.sync {
            hlsPrefetchEnabled = enabled
            hlsPrefetchConcurrency = max(1, concurrency)
            hlsMaxTotalCacheBytes = max(1024, maxTotalBytes)
            if let playlistCacheTTL {
                hlsPlaylistCacheTTL = max(0, playlistCacheTTL)
            }
            if !enabled {
                cancelHLSPrefetch(exceptProfile: nil)
            }
        }
    }

    func hlsPrefetchStatsForTesting() -> (cachedSegments: Int, cachedBytes: Int, inFlight: Int) {
        queue.sync {
            guard let state = hlsPrefetchState else { return (0, 0, 0) }
            return (state.completed.count, state.cachedBytes, state.inFlight.count)
        }
    }

    func setYieldResumeDelayForTesting(_ seconds: TimeInterval) {
        queue.sync { yieldResumeDelay = max(0, seconds) }
    }

    func sessionRotationCountForTesting() -> Int {
        queue.sync { sessionRotationCount }
    }

    func cachedByteCountForTesting() -> Int {
        queue.sync { blockCache.totalBytes }
    }
    #endif

    // MARK: 监听

    /// 所有等待者共用一次监听器启动或端口检查。正常已就绪时直接复用（零 socket 探测延迟），
    /// 仅在回到前台或状态失效时重新探测端口。
    private func ensureListener() {
        guard let listener else { startListener(); return }
        switch listener.state {
        case .ready where port != 0:
            if lastPortCheck == true && !usesCustomPortProbe {
                finishListenerWaiters(port)
            } else {
                checkListenerIfNeeded()
            }
        case .waiting where port != 0:
            self.listener = nil
            port = 0
            lastPortCheck = nil
            listener.cancel()
            startListener()
        case .failed, .cancelled:
            self.listener = nil
            port = 0
            lastPortCheck = nil
            startListener()
        default:
            // 启动中，等待 stateUpdateHandler 或超时。
            break
        }
    }

    private func startListener() {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.allowLocalEndpointReuse = true
        guard let created = try? NWListener(using: parameters, on: .any) else {
            finishListenerWaiters(nil)
            return
        }
        created.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        created.stateUpdateHandler = { [weak self, weak created] state in
            guard let self, let created, self.listener === created else { return }
            switch state {
            case .ready:
                self.port = created.port?.rawValue ?? 0
                guard self.port != 0 else {
                    self.lastPortCheck = nil
                    self.listener = nil
                    created.cancel()
                    self.finishListenerWaiters(nil)
                    return
                }
                self.lastPortCheck = true
                self.finishListenerWaiters(self.port)
            case .failed, .cancelled:
                self.listener = nil
                self.port = 0
                self.lastPortCheck = nil
                self.finishListenerWaiters(nil)
            default:
                break
            }
        }
        listener = created
        created.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 2) { [weak self, weak created] in
            guard let self, let created, self.listener === created, self.port == 0 else { return }
            self.listener = nil
            created.cancel()
            self.finishListenerWaiters(nil)
        }
    }

    private func checkListenerIfNeeded() {
        guard !checkingListener, let checked = listener, port != 0 else { return }
        let checkedPort = port
        let probe = portProbe
        checkingListener = true
        probeQueue.async {
            let alive = probe(checkedPort)
            self.queue.async {
                self.checkingListener = false
                guard self.listener === checked, self.port == checkedPort else {
                    if !self.listenerWaiters.isEmpty { self.ensureListener() }
                    return
                }
                self.lastPortCheck = alive
                if alive {
                    self.finishListenerWaiters(checkedPort)
                } else {
                    self.listener = nil
                    self.port = 0
                    checked.cancel()
                    if !self.listenerWaiters.isEmpty { self.startListener() }
                }
            }
        }
    }

    private func finishListenerWaiters(_ port: UInt16?) {
        let waiters = Array(listenerWaiters.values)
        listenerWaiters.removeAll()
        waiters.forEach { $0(port) }
    }

    private func accept(_ connection: NWConnection) {
        let handler = ProxyConnection(connection: connection, proxy: self)
        connections[ObjectIdentifier(handler)] = handler
        handler.start()
    }

    fileprivate func closed(_ handler: ProxyConnection) {
        let id = ObjectIdentifier(handler)
        connections.removeValue(forKey: id)
        removeConnectionHealth(id)
        guard let key = handler.streamKey else { return }
        let activeGen = currentGeneration(forKey: key)
        // 先关闭已经属于旧播放会话或连接已断开的挂起请求，绝不唤醒僵尸连接抢占 115 并发数
        let same = connections.values.filter { $0.streamKey == key }
        for conn in same where conn.isYielding && (!conn.isClientAlive || (conn.hasExplicitStreamID && conn.profileGeneration != activeGen)) {
            conn.forceClosePreempted()
        }
        let aliveSame = connections.values.filter { $0.streamKey == key }
        guard !aliveSame.contains(where: { $0.holdsUpstream }),
              aliveSame.contains(where: { $0.isYielding && $0.isClientAlive }) else { return }

        // 延迟 300ms 再唤醒让出过的旧连接：避开 FFmpeg 关旧连新之间的毫秒空隙，防止僵尸旧连接复活立刻与新重连撞车。
        pendingYieldResumes.removeValue(forKey: key)?.cancel()
        let delay = yieldResumeDelay
        let resumeBlock = { [weak self] in
            guard let self else { return }
            self.pendingYieldResumes.removeValue(forKey: key)
            let currentGen = self.currentGeneration(forKey: key)
            let currentSame = self.connections.values.filter { $0.streamKey == key }
            for conn in currentSame where conn.isYielding && (!conn.isClientAlive || (conn.hasExplicitStreamID && conn.profileGeneration != currentGen)) {
                conn.forceClosePreempted()
            }
            let eligible = self.connections.values.filter { $0.streamKey == key }
            guard !eligible.contains(where: { $0.holdsUpstream }),
                  let waiting = eligible.filter({ $0.isYielding && $0.isClientAlive }).max(by: { $0.serial < $1.serial }) else { return }
            waiting.resumeAfterYield()
        }
        if delay <= 0 {
            resumeBlock()
        } else {
            let work = DispatchWorkItem(block: resumeBlock)
            pendingYieldResumes[key] = work
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    /// 115 同一个文件同时只认一两条下载连接，多了新连接会被 403 拒绝。mpv 跳转时 FFmpeg 先开新连接、
    /// 成功了才关旧的，旧连接的下载还挂着，新连接就被拒。所以同一个视频开新下载前，先把别的连接的下载停掉
    /// （记住下到哪了）；它们之后要么被 mpv 关掉，要么等别的下载都结束了再从原位置接着下。
    fileprivate func claimUpstream(for handler: ProxyConnection) {
        guard let key = handler.streamKey else { return }
        pendingYieldResumes.removeValue(forKey: key)?.cancel()
        cancelPrewarm(forKey: key)
        var yieldedOthers: [ProxyConnection] = []
        for other in Array(connections.values) where other !== handler && other.streamKey == key {
            if handler.hasExplicitStreamID && other.profileGeneration < handler.profileGeneration {
                other.forceClosePreempted()
            } else {
                other.yieldUpstream()
                if other.isYielding { yieldedOthers.append(other) }
            }
        }
        // FFmpeg 至多回退一步到紧邻上一条连接；清理更早堆积的多代僵尸挂起连接，避免残留句柄和误唤醒。
        if yieldedOthers.count > 1 {
            let sorted = yieldedOthers.sorted { $0.serial > $1.serial }
            for stale in sorted.dropFirst() {
                stale.forceClosePreempted()
            }
        }
    }

    fileprivate func nextSerial() -> Int {
        serialCounter += 1
        return serialCounter
    }

    // MARK: 地址

    fileprivate func renewalKey(streamID: String?, upstream: URL) -> String {
        streamID ?? upstream.absoluteString
    }

    fileprivate static func looksLikePlaylistURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "m3u8" || ext == "m3u"
    }

    private func advanceGeneration(for streamID: String) -> Int {
        let next = (streamGenerations[streamID] ?? 0) + 1
        streamGenerations[streamID] = next
        return next
    }

    private func currentGeneration(forKey key: String) -> Int {
        streamGenerations[key] ?? 0
    }

    private func preemptOlderConnections(forKey key: String, activeGeneration: Int) {
        for other in Array(connections.values) where other.matchesStreamKey(key) && other.profileGeneration < activeGeneration {
            other.forceClosePreempted()
        }
    }

    private func register(_ headers: [String: String], streamID: String?, generation: Int, forceUnique: Bool = false) -> String {
        if streamID == nil && !forceUnique,
           let existing = profiles.first(where: { $0.value.streamID == nil && playlistProfiles[$0.key] == nil && $0.value.headers == headers })?.key {
            return existing
        }
        let id = String(UUID().uuidString.prefix(8)).lowercased()
        profiles[id] = StreamProfile(headers: headers, streamID: streamID, generation: generation)
        profileOrder.append(id)
        var evictedProfile: String?
        if profileOrder.count > 32 {
            let evicted = profileOrder.removeFirst()
            profiles.removeValue(forKey: evicted)
            playlistProfiles.removeValue(forKey: evicted)
            invalidateCachedPlaylists(forProfile: evicted)
            if hlsPrefetchState?.profile == evicted {
                cancelHLSPrefetch(exceptProfile: nil)
            }
            evictedProfile = evicted
        }
        updateHealth {
            $0.profileStreamIDs[id] = streamID
            if let evictedProfile {
                $0.profileStreamIDs.removeValue(forKey: evictedProfile)
                $0.playlistProfileKeys.removeValue(forKey: evictedProfile)
            }
        }
        return id
    }

    fileprivate func markProfileAsPlaylist(_ profile: String, key: String) {
        playlistProfiles[profile] = key
        updateHealth { $0.playlistProfileKeys[profile] = key }
    }

    fileprivate func playlistKey(forProfile profile: String) -> String? {
        playlistProfiles[profile]
    }

    private func registerRenewal(forKey key: String, _ renew: @escaping () async throws -> RenewedUpstream) {
        renewals[key] = UpstreamRenewal(renew)
        renewalOrder.removeAll { $0 == key }
        renewalOrder.append(key)
        var evictedKey: String?
        if renewalOrder.count > 16 {
            let evicted = renewalOrder.removeFirst()
            renewals.removeValue(forKey: evicted)
            playlistEntries.removeValue(forKey: evicted)
            evictedKey = evicted
        }
        updateHealth {
            $0.refreshingRenewalKeys.remove(key)
            if let evictedKey {
                $0.refreshingRenewalKeys.remove(evictedKey)
                $0.refreshingPlaylistKeys.remove(evictedKey)
                $0.playlistKeys.remove(evictedKey)
            }
        }
    }

    private func registerPlaylistEntry(forKey key: String, rootURL: URL, headers: [String: String], fetchRoot: @escaping () async throws -> URL) {
        playlistEntries[key] = PlaylistEntry(rootURL: rootURL, headers: headers, fetchRoot: fetchRoot)
        updateHealth {
            $0.playlistKeys.insert(key)
            $0.refreshingPlaylistKeys.remove(key)
        }
    }

    fileprivate func ensurePlaylistEntry(forKey key: String, rootURL: URL, headers: [String: String]) {
        guard playlistEntries[key] == nil else { return }
        let fetchRoot: (() async throws -> URL)? = renewals[key].map { renewal in
            let fetch = renewal.fetch
            return { try await fetch().url }
        }
        playlistEntries[key] = PlaylistEntry(rootURL: rootURL, headers: headers, fetchRoot: fetchRoot)
        updateHealth { $0.playlistKeys.insert(key) }
    }

    fileprivate func isPlaylistChild(url: URL, forProfile profile: String, streamKey: String?) -> Bool {
        let resolvedKey = streamKey ?? playlistProfiles[profile]
        guard let resolvedKey, let entry = playlistEntries[resolvedKey] else { return false }
        if url == entry.rootURL || Self.looksLikePlaylistURL(url) { return false }
        return entry.originalByChildURL[url.absoluteString] != nil
            || !entry.latestByOriginalURL.isEmpty
            || playlistProfiles[profile] != nil
    }

    /// 原始地址现在该用哪个地址去连（换过新地址就用新的）
    fileprivate func currentUpstream(forKey key: String, fallback: URL) -> URL {
        if let entry = playlistEntries[key],
           fallback != entry.rootURL,
           let mapped = entry.latestByOriginalURL[fallback.absoluteString] {
            return mapped
        }
        return renewals[key]?.current ?? fallback
    }

    /// 换新直链时若服务端同步颁发了新 Cookie / UA，叠加到后续请求头上。
    fileprivate func currentUpstreamHeaders(forKey key: String, fallback: [String: String]) -> [String: String] {
        guard let refreshed = renewals[key]?.currentHeaders, !refreshed.isEmpty else { return fallback }
        var merged = fallback
        for (name, value) in refreshed {
            merged[name] = value
        }
        return merged
    }

    fileprivate func canRenew(forKey key: String) -> Bool {
        renewals[key] != nil || playlistEntries[key]?.fetchRoot != nil
    }

    /// 地址 `failed` 被拒绝了，值不值得换新地址：正在换、或者别的连接已经换好了 → 值得（直接用）；
    /// 拒绝的就是刚换来的地址 → 不是过期的问题（多半是连接太多或 115 限流），换了也没用，等一会儿再试。
    fileprivate func needsNewAddress(forKey key: String, failed: URL, ignoreCooldown: Bool = false) -> Bool {
        guard let renewal = renewals[key] else { return false }
        if renewal.refreshing { return true }
        if let current = renewal.current, current != failed { return true }
        let cooldown: TimeInterval = ignoreCooldown ? 20 : 30
        if let last = renewal.renewedAt, renewal.current == failed, Date().timeIntervalSince(last) < cooldown { return false }
        return true
    }

    fileprivate func needsNewPlaylistAddress(forKey key: String, originalSegment: URL, failed: URL) -> Bool {
        guard let entry = playlistEntries[key] else { return false }
        if entry.refreshing { return true }
        if let current = entry.latestByOriginalURL[originalSegment.absoluteString], current != failed { return true }
        if let last = entry.renewedAt, Date().timeIntervalSince(last) < 15 { return false }
        return true
    }

    /// 地址 `failed` 被上游拒绝或节点持续无响应：换一个新地址（连同最新 Set-Cookie/UA）。
    /// 好几条连接同时被拒时只换一次，大家共用结果；别的连接已经换好了就直接用。换不到回调 nil。
    fileprivate func renew(forKey key: String, failed: URL, completion: @escaping (RenewedUpstream?) -> Void) {
        guard let renewal = renewals[key] else {
            completion(nil)
            return
        }
        if let current = renewal.current, current != failed {
            completion(RenewedUpstream(url: current, headers: renewal.currentHeaders))
            return
        }
        renewal.waiters.append(completion)
        guard !renewal.refreshing else { return }
        renewal.refreshing = true
        updateHealth { $0.refreshingRenewalKeys.insert(key) }
        let fetch = renewal.fetch
        Task {
            var fresh: RenewedUpstream?
            var failure = ""
            do { fresh = try await fetch() } catch { failure = LocalStreamProxy.summary(of: error) }
            self.queue.async {
                renewal.refreshing = false
                self.updateHealth {
                    if self.renewals[key]?.refreshing == true {
                        $0.refreshingRenewalKeys.insert(key)
                    } else {
                        $0.refreshingRenewalKeys.remove(key)
                    }
                }
                if let fresh {
                    renewal.current = fresh.url
                    if let headers = fresh.headers, !headers.isEmpty {
                        renewal.currentHeaders = headers
                    }
                    renewal.renewedAt = Date()
                    self.note("已换新地址（\(fresh.url.host ?? "")）")
                } else {
                    self.note("换新地址失败：\(failure)")
                }
                let waiters = renewal.waiters
                renewal.waiters = []
                waiters.forEach { $0(fresh) }
            }
        }
    }

    /// m3u8 分片（.ts / init / key）403 过期时：重新拉取最新的 m3u8 播放列表并定位到同一个分片的新签名地址。
    fileprivate func renewPlaylistSegment(forKey key: String, originalSegment: URL, failed: URL, completion: @escaping (URL?) -> Void) {
        guard let entry = playlistEntries[key], let fetchRoot = entry.fetchRoot else {
            completion(nil)
            return
        }
        if let latest = entry.latestByOriginalURL[originalSegment.absoluteString], latest != failed {
            completion(latest)
            return
        }
        entry.waiters.append { ok in
            completion(ok ? entry.resolveUpdatedSegment(forOriginal: originalSegment, avoiding: failed) : nil)
        }
        guard !entry.refreshing else { return }
        entry.refreshing = true
        updateHealth { $0.refreshingPlaylistKeys.insert(key) }
        let headers = entry.headers
        let session = self.session!
        Task {
            var updatedSegments: [URL] = []
            var playlistBase: URL?
            var failure = ""
            do {
                let freshPlaylistURL = try await fetchRoot()
                if freshPlaylistURL.isFileURL {
                    let text = try String(contentsOf: freshPlaylistURL, encoding: .utf8)
                    updatedSegments = Self.extractPlaylistSegmentURLs(from: text, base: freshPlaylistURL)
                } else {
                    var req = URLRequest(url: freshPlaylistURL)
                    for (name, value) in headers { req.setValue(value, forHTTPHeaderField: name) }
                    req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                    let (data, response) = try await session.data(for: req)
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        throw URLError(.badServerResponse)
                    }
                    let finalBase = response.url ?? freshPlaylistURL
                    playlistBase = finalBase
                    updatedSegments = Self.extractPlaylistSegmentURLs(from: String(decoding: data, as: UTF8.self), base: finalBase)
                }
            } catch {
                failure = LocalStreamProxy.summary(of: error)
            }
            self.queue.async {
                entry.refreshing = false
                self.updateHealth {
                    if self.playlistEntries[key]?.refreshing == true {
                        $0.refreshingPlaylistKeys.insert(key)
                    } else {
                        $0.refreshingPlaylistKeys.remove(key)
                    }
                }
                let success = !updatedSegments.isEmpty
                if success {
                    entry.renewedAt = Date()
                    if let renewal = self.renewals[key], let playlistBase {
                        renewal.current = playlistBase
                        renewal.renewedAt = Date()
                    }
                    entry.applyRefreshedSegments(updatedSegments)
                    self.invalidateCachedPlaylists(forStreamKey: key)
                    if self.hlsPrefetchState?.streamKey == key {
                        self.cancelHLSPrefetch(exceptProfile: nil)
                    }
                    self.note("已刷新 m3u8 分片地址（共 \(updatedSegments.count) 段）")
                } else {
                    self.note("刷新 m3u8 分片失败：\(failure.isEmpty ? "空列表" : failure)")
                }
                let waiters = entry.waiters
                entry.waiters = []
                waiters.forEach { $0(success) }
            }
        }
    }

    private static func parsePath(_ path: String) -> (url: URL, profile: String, byteRange: ByteRangeSpan?)? {
        let components = path.split(separator: "?", maxSplits: 1)
        let pathOnly = components.first.map(String.init) ?? path
        var byteRange: ByteRangeSpan?
        if components.count == 2 {
            for pair in components[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.count == 2, kv[0] == "br" {
                    let bounds = kv[1].split(separator: "-")
                    if bounds.count == 2, let start = Int64(bounds[0]), let end = Int64(bounds[1]), start >= 0, end >= start {
                        byteRange = ByteRangeSpan(start: start, end: end)
                    }
                }
            }
        }
        let parts = pathOnly.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 3, parts[0] == "v" else { return nil }
        var encoded = parts[2].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while encoded.count % 4 != 0 { encoded += "=" }
        guard let data = Data(base64Encoded: encoded), let text = String(data: data, encoding: .utf8),
              let url = URL(string: text) else { return nil }
        return (url, parts[1], byteRange)
    }

    fileprivate func resolve(path: String) -> (url: URL, headers: [String: String], profile: String, streamID: String?, playlistKey: String?, generation: Int, byteRange: ByteRangeSpan?)? {
        guard let parsed = Self.parsePath(path) else { return nil }
        let profile = profiles[parsed.profile]
        return (parsed.url, profile?.headers ?? [:], parsed.profile, profile?.streamID, playlistProfiles[parsed.profile], profile?.generation ?? 0, parsed.byteRange)
    }

    private static func parseHlsByteRangeSpec(_ spec: String) -> (length: Int64, offset: Int64?)? {
        let cleaned = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let parts = cleaned.split(separator: "@", maxSplits: 1)
        guard let length = Int64(parts[0]), length > 0 else { return nil }
        if parts.count == 2 {
            guard let offset = Int64(parts[1]), offset >= 0 else { return nil }
            return (length, offset)
        }
        return (length, nil)
    }

    /// m3u8 里的一行：分片地址、以及 URI="…"（密钥、字幕、初始化分片）都换成本机中转地址；
    /// 同时将 `#EXT-X-BYTERANGE` 虚拟化进本机代理 URL 的 `?br=start-end` 查询参数中并移除该标签，
    /// 避免伪装 PNG/图片尾字节导致 FFmpeg `http.c` 在 `reconnect=1` 下把分片结束误判为提前 EOF 陷入循环重连。
    fileprivate func rewritePlaylist(_ text: String, base: URL, profile: String, streamKey: String?, headers: [String: String]) -> String {
        var recorded: [URL] = []
        var prefetchKeys: [HLSSegmentSpec] = []
        var prefetchMedia: [HLSSegmentSpec] = []
        var isMasterPlaylist = false
        var pendingByteRange: (length: Int64, offset: Int64?)?
        var lastByteRangeEndByURI: [String: Int64] = [:]
        var outLines: [String] = []
        let rawLines = text.components(separatedBy: "\n")
        outLines.reserveCapacity(rawLines.count)

        for line in rawLines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                outLines.append(line)
                continue
            }
            if trimmed.hasPrefix("#") {
                if trimmed.hasPrefix("#EXT-X-STREAM-INF:") {
                    isMasterPlaylist = true
                }
                if trimmed.hasPrefix("#EXT-X-BYTERANGE:") {
                    let spec = String(trimmed.dropFirst("#EXT-X-BYTERANGE:".count))
                    if let parsed = Self.parseHlsByteRangeSpec(spec) {
                        pendingByteRange = parsed
                        // 剥离 EXT-X-BYTERANGE，改由本机代理 URL `?br=start-end` 提供等长虚拟分片
                        continue
                    }
                    outLines.append(line)
                    continue
                }
                guard trimmed.contains("URI=\"") else {
                    outLines.append(line)
                    continue
                }
                let isKeyTag = trimmed.hasPrefix("#EXT-X-KEY:")
                let isMapTag = trimmed.hasPrefix("#EXT-X-MAP:")
                var mapByteRange: ByteRangeSpan?
                var workingLine = trimmed
                if isMapTag, let brRange = workingLine.range(of: #",?\s*BYTERANGE="([^"]+)""#, options: .regularExpression) {
                    let matched = String(workingLine[brRange])
                    if let q1 = matched.firstIndex(of: "\""),
                       let q2 = matched[matched.index(after: q1)...].firstIndex(of: "\"") {
                        let spec = String(matched[matched.index(after: q1)..<q2])
                        if let parsed = Self.parseHlsByteRangeSpec(spec) {
                            let start = parsed.offset ?? 0
                            mapByteRange = ByteRangeSpan(start: start, end: start + parsed.length - 1)
                            workingLine.removeSubrange(brRange)
                        }
                    }
                }
                var result = ""
                var rest = Substring(workingLine)
                while let start = rest.range(of: "URI=\"") {
                    result += rest[..<start.upperBound]
                    rest = rest[start.upperBound...]
                    guard let end = rest.firstIndex(of: "\"") else { break }
                    let ref = String(rest[..<end])
                    if let abs = URL(string: ref, relativeTo: base)?.absoluteURL,
                       let scheme = abs.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                        recorded.append(abs)
                        if isKeyTag || isMapTag {
                            prefetchKeys.append(HLSSegmentSpec(url: abs, byteRange: mapByteRange, isKey: true))
                        }
                    }
                    result += proxied(ref, base: base, profile: profile, byteRange: mapByteRange)
                    rest = rest[end...]
                }
                outLines.append(result + rest)
                continue
            }

            var resolvedByteRange: ByteRangeSpan?
            if let abs = URL(string: trimmed, relativeTo: base)?.absoluteURL,
               let scheme = abs.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                recorded.append(abs)
                if let pending = pendingByteRange {
                    let start = pending.offset ?? (lastByteRangeEndByURI[abs.absoluteString].map { $0 + 1 } ?? 0)
                    let end = start + pending.length - 1
                    lastByteRangeEndByURI[abs.absoluteString] = end
                    resolvedByteRange = ByteRangeSpan(start: start, end: end)
                }
                pendingByteRange = nil
                prefetchMedia.append(HLSSegmentSpec(url: abs, byteRange: resolvedByteRange, isKey: false))
            } else {
                pendingByteRange = nil
            }
            outLines.append(proxied(trimmed, base: base, profile: profile, byteRange: resolvedByteRange))
        }

        if let streamKey, !recorded.isEmpty, let entry = playlistEntries[streamKey] {
            entry.recordInitialSegments(recorded)
        }
        if hlsPrefetchEnabled, !isMasterPlaylist, (!prefetchKeys.isEmpty || !prefetchMedia.isEmpty) {
            configureHLSPrefetch(
                profile: profile,
                streamKey: streamKey ?? playlistProfiles[profile],
                headers: headers,
                keys: prefetchKeys,
                media: prefetchMedia
            )
        }
        return outLines.joined(separator: "\n")
    }

    private static func extractPlaylistSegmentURLs(from text: String, base: URL) -> [URL] {
        var urls: [URL] = []
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.hasPrefix("#") {
                var rest = Substring(trimmed)
                while let start = rest.range(of: "URI=\"") {
                    rest = rest[start.upperBound...]
                    guard let end = rest.firstIndex(of: "\"") else { break }
                    let ref = String(rest[..<end])
                    if let abs = URL(string: ref, relativeTo: base)?.absoluteURL,
                       let scheme = abs.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                        urls.append(abs)
                    }
                    rest = rest[end...]
                }
            } else if let abs = URL(string: trimmed, relativeTo: base)?.absoluteURL,
                      let scheme = abs.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                urls.append(abs)
            }
        }
        return urls
    }

    private func proxied(_ reference: String, base: URL, profile: String, byteRange: ByteRangeSpan? = nil) -> String {
        guard let absolute = URL(string: reference, relativeTo: base)?.absoluteURL,
              let scheme = absolute.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return reference }
        let encoded = Data(absolute.absoluteString.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let name = absolute.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? "segment"
        let baseStr = "http://127.0.0.1:\(port)/v/\(profile)/\(encoded)/\(name.isEmpty ? "segment" : name)"
        if let byteRange {
            return "\(baseStr)?br=\(byteRange.start)-\(byteRange.end)"
        }
        return baseStr
    }

    // MARK: HLS 播放列表缓存与并发预取

    fileprivate func cachedPlaylistResponse(profile: String, originalURL: URL) -> Data? {
        if let local = profiles[profile]?.localPlaylist, local.url == originalURL { return local.body }
        guard hlsPlaylistCacheTTL > 0 else { return nil }
        let cacheKey = "\(profile)|\(originalURL.absoluteString)"
        guard let cached = cachedPlaylists[cacheKey] else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - cached.cachedAt < hlsPlaylistCacheTTL else {
            cachedPlaylists.removeValue(forKey: cacheKey)
            cachedPlaylistOrder.removeAll { $0 == cacheKey }
            return nil
        }
        return cached.body
    }

    fileprivate func cachePlaylistResponse(profile: String, streamKey: String?, originalURL: URL, body: Data) {
        guard hlsPlaylistCacheTTL > 0, !body.isEmpty, body.count <= 2 * 1_048_576 else { return }
        let cacheKey = "\(profile)|\(originalURL.absoluteString)"
        cachedPlaylists[cacheKey] = CachedPlaylistResponse(
            profile: profile,
            streamKey: streamKey,
            body: body,
            cachedAt: ProcessInfo.processInfo.systemUptime
        )
        cachedPlaylistOrder.removeAll { $0 == cacheKey }
        cachedPlaylistOrder.append(cacheKey)
        while cachedPlaylistOrder.count > 8 {
            let evicted = cachedPlaylistOrder.removeFirst()
            cachedPlaylists.removeValue(forKey: evicted)
        }
    }

    private func invalidateCachedPlaylists(forProfile profile: String) {
        let keys = cachedPlaylists.filter { $0.value.profile == profile }.map(\.key)
        for key in keys {
            cachedPlaylists.removeValue(forKey: key)
            cachedPlaylistOrder.removeAll { $0 == key }
        }
    }

    private func invalidateCachedPlaylists(forStreamKey streamKey: String) {
        let keys = cachedPlaylists.filter { $0.value.streamKey == streamKey }.map(\.key)
        for key in keys {
            cachedPlaylists.removeValue(forKey: key)
            cachedPlaylistOrder.removeAll { $0 == key }
        }
    }

    private func configureHLSPrefetch(
        profile: String,
        streamKey: String?,
        headers: [String: String],
        keys: [HLSSegmentSpec],
        media: [HLSSegmentSpec]
    ) {
        if let existing = hlsPrefetchState, existing.profile == profile, existing.media == media, existing.keys == keys {
            return
        }
        cancelHLSPrefetch(exceptProfile: nil)
        let state = HLSPrefetchState(
            profile: profile,
            streamKey: streamKey,
            headers: headers,
            keys: keys,
            media: media
        )
        hlsPrefetchState = state
        // 立即并行预取加密密钥（如 key.bin）及片头前 N 个分片，让 mpv 解析完清单后几乎零等待开播
        for spec in keys {
            launchHLSPrefetch(spec: spec, in: state)
        }
        scheduleHLSMediaPrefetches(from: 0, in: state)
    }

    fileprivate func noteHLSSegmentRequested(profile: String, key: HLSPrefetchKey) {
        guard hlsPrefetchEnabled, let state = hlsPrefetchState, state.profile == profile else { return }
        guard let index = state.mediaIndexByKey[key] else { return }
        let keepLo = max(0, index - 1)
        let keepHi = min(state.media.count - 1, index + hlsPrefetchConcurrency)

        state.attemptedIndices = state.attemptedIndices.filter { $0 >= index && $0 <= keepHi }
        // 淘汰已经播放过去的旧分片（保留加密密钥与前 1 个分片以应对回读）
        let obsoleteCompleted = state.completed.keys.filter { cachedKey in
            guard let cachedIdx = state.mediaIndexByKey[cachedKey] else { return false }
            return cachedIdx < keepLo || cachedIdx > keepHi
        }
        for obsolete in obsoleteCompleted {
            if let removed = state.completed.removeValue(forKey: obsolete) {
                state.cachedBytes = max(0, state.cachedBytes - removed.data.count)
                state.completedOrder.removeAll { $0 == obsolete }
            }
        }

        // 拖动跳转时立刻取消旧窗口外的在途预取，把全部带宽让给新目标位置
        let staleInFlight = state.inFlight.keys.filter { inFlightKey in
            guard let segIdx = state.mediaIndexByKey[inFlightKey] else { return false }
            return segIdx < index || segIdx > keepHi
        }
        for stale in staleInFlight {
            state.inFlight.removeValue(forKey: stale)?.cancel()
        }

        scheduleHLSMediaPrefetches(from: index + 1, in: state)
    }

    fileprivate func takeCompletedHLSSegment(for key: HLSPrefetchKey) -> CachedHLSSegment? {
        guard let state = hlsPrefetchState, state.profile == key.profile else { return nil }
        return state.completed[key]
    }

    fileprivate func takeAdoptableHLSPrefetch(for key: HLSPrefetchKey) -> HLSPrefetchTransfer? {
        guard let state = hlsPrefetchState, state.profile == key.profile,
              let transfer = state.inFlight[key], transfer.canBeAdopted else { return nil }
        state.inFlight.removeValue(forKey: key)
        return transfer
    }

    fileprivate func hlsPrefetchDidFinish(_ transfer: HLSPrefetchTransfer, cached: CachedHLSSegment?) {
        guard let state = hlsPrefetchState, state.profile == transfer.key.profile else { return }
        if state.inFlight[transfer.key] === transfer {
            state.inFlight.removeValue(forKey: transfer.key)
        }
        if let cached, cached.data.count <= hlsMaxSinglePrefetchBytes {
            if let existing = state.completed.removeValue(forKey: transfer.key) {
                state.cachedBytes = max(0, state.cachedBytes - existing.data.count)
                state.completedOrder.removeAll { $0 == transfer.key }
            }
            state.completed[transfer.key] = cached
            state.cachedBytes += cached.data.count
            if !transfer.isKey {
                state.completedOrder.append(transfer.key)
            }
            evictHLSPrefetchCacheIfNeeded(in: state)
        }
    }

    private func scheduleHLSMediaPrefetches(from startIndex: Int, in state: HLSPrefetchState) {
        guard hlsPrefetchEnabled, !state.media.isEmpty else { return }
        let limit = min(state.media.count, startIndex + hlsPrefetchConcurrency)
        guard startIndex < limit else { return }
        for idx in startIndex..<limit {
            let activeMediaInFlight = state.inFlight.values.reduce(0) { $0 + ($1.isKey ? 0 : 1) }
            if activeMediaInFlight >= hlsPrefetchConcurrency { break }
            if state.cachedBytes >= hlsMaxTotalCacheBytes { break }
            // 4K 大分片可能超过单片限制，或因总量限制被淘汰。窗口不动时禁止循环重下。
            guard state.attemptedIndices.insert(idx).inserted else { continue }
            let spec = state.media[idx]
            let key = HLSPrefetchKey(profile: state.profile, url: spec.url.absoluteString, byteRange: spec.byteRange)
            if state.completed[key] != nil || state.inFlight[key] != nil { continue }
            launchHLSPrefetch(spec: spec, in: state)
        }
    }

    private func launchHLSPrefetch(spec: HLSSegmentSpec, in state: HLSPrefetchState) {
        let effectiveURL: URL
        if let sk = state.streamKey {
            effectiveURL = currentUpstream(forKey: sk, fallback: spec.url)
        } else {
            effectiveURL = spec.url
        }
        let key = HLSPrefetchKey(profile: state.profile, url: effectiveURL.absoluteString, byteRange: spec.byteRange)
        guard state.completed[key] == nil, state.inFlight[key] == nil else { return }
        var request = URLRequest(url: effectiveURL)
        request.httpMethod = "GET"
        let effectiveHeaders = state.streamKey.map { currentUpstreamHeaders(forKey: $0, fallback: state.headers) } ?? state.headers
        for (name, value) in effectiveHeaders {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let br = spec.byteRange {
            request.setValue("bytes=\(br.start)-\(br.end)", forHTTPHeaderField: "Range")
        }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let transfer = HLSPrefetchTransfer(
            key: key,
            url: effectiveURL,
            byteRange: spec.byteRange,
            isKey: spec.isKey,
            maxBytes: hlsMaxSinglePrefetchBytes,
            proxy: self
        )
        state.inFlight[key] = transfer
        transfer.start(request: request)
    }

    private func evictHLSPrefetchCacheIfNeeded(in state: HLSPrefetchState) {
        while state.cachedBytes > hlsMaxTotalCacheBytes, !state.completedOrder.isEmpty {
            let victim = state.completedOrder.removeFirst()
            if let removed = state.completed.removeValue(forKey: victim) {
                state.cachedBytes = max(0, state.cachedBytes - removed.data.count)
            }
        }
    }

    private func cancelHLSPrefetch(exceptProfile keepProfile: String?) {
        guard let state = hlsPrefetchState else { return }
        if let keepProfile, state.profile == keepProfile { return }
        for transfer in state.inFlight.values {
            transfer.cancel()
        }
        state.inFlight.removeAll()
        state.completed.removeAll()
        state.completedOrder.removeAll()
        state.cachedBytes = 0
        hlsPrefetchState = nil
    }

    private func cancelHLSPrefetchIfOwnedByOtherProfile(forStreamKey streamKey: String, activeProfile: String) {
        guard let state = hlsPrefetchState, state.streamKey == streamKey, state.profile != activeProfile else { return }
        cancelHLSPrefetch(exceptProfile: activeProfile)
    }

    private func cancelAllPrewarms(keepingKey keepKey: String? = nil) {
        let keys = prewarms.keys.filter { $0 != keepKey }
        for key in keys {
            if let transfer = prewarms.removeValue(forKey: key) {
                transfer.cancel()
            }
        }
    }

    private func purgeHLSCachesOnMemoryWarning() {
        cachedPlaylists.removeAll()
        cachedPlaylistOrder.removeAll()
        if let state = hlsPrefetchState {
            for key in state.completedOrder {
                if let removed = state.completed.removeValue(forKey: key) {
                    state.cachedBytes = max(0, state.cachedBytes - removed.data.count)
                }
            }
            state.completedOrder.removeAll()
        }
        cancelAllPrewarms()
        blockCache.purgeAll()
    }

    /// 播放停止或切集时释放内存块缓存、预热任务与 HLS 缓存（可选择保留指定 streamID）。
    func releasePlaybackCaches(keepingStreamID: String? = nil) {
        queue.async {
            let trimmed = keepingStreamID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let keepKey = (trimmed?.isEmpty == false) ? trimmed : nil
            self.cachedPlaylists.removeAll()
            self.cachedPlaylistOrder.removeAll()
            if keepKey == nil {
                self.cancelHLSPrefetch(exceptProfile: nil)
            } else if let state = self.hlsPrefetchState, state.streamKey != keepKey {
                self.cancelHLSPrefetch(exceptProfile: nil)
            }
            self.cancelAllPrewarms(keepingKey: keepKey)
            self.blockCache.purgeAll(keepingKey: keepKey)
        }
    }

    // MARK: 上游请求

    fileprivate func startTask(_ request: URLRequest, for handler: UpstreamTaskHandler) -> URLSessionDataTask {
        var normalized = request
        // 国内 CDN 边缘节点常丢弃 UDP/QUIC 443，显式关闭 HTTP/3 探测避免首包挂起
        normalized.assumesHTTP3Capable = false
        let task = session.dataTask(with: normalized)
        tasks[ObjectIdentifier(task)] = handler
        task.resume()
        return task
    }

    fileprivate func note(_ text: String) {
        lastProblem = text
        problemHistory.append("\(Self.historyClock.string(from: Date())) \(text)")
        if problemHistory.count > 12 { problemHistory.removeFirst(problemHistory.count - 12) }
    }

    /// 这个下载任务要重试了：它之后的回调（包括被取消的通知）都直接丢掉，不要再找到原来的连接
    fileprivate func detach(_ task: URLSessionDataTask) {
        tasks.removeValue(forKey: ObjectIdentifier(task))
    }
}

fileprivate struct ConnectionHealth {
    let serial: Int
    let profile: String
    let explicitStreamID: String?
    let originalURLString: String?
    let isActiveMediaRequest: Bool
    let recoveryDeadline: TimeInterval?
    let backpressuredOrRetrying: Bool
    let hasTask: Bool
    let lastReceivedBytesUptime: TimeInterval
    let recentSampleStartUptime: TimeInterval
    let recentSampleBytes: Int64

    func matchesStreamKey(_ key: String) -> Bool {
        explicitStreamID == key || originalURLString == key
    }

    func isRecovering(at uptime: TimeInterval) -> Bool {
        guard let recoveryDeadline else { return false }
        return uptime < recoveryDeadline
    }

    func isActivelyReceivingOrRecovering(at now: TimeInterval, minHealthySpeed: Double) -> Bool {
        if backpressuredOrRetrying { return true }
        guard hasTask, lastReceivedBytesUptime > 0 else { return false }
        guard now - lastReceivedBytesUptime <= 4.0 else { return false }
        let elapsed = max(1.0, now - recentSampleStartUptime)
        let rate = Double(recentSampleBytes) / elapsed
        return rate >= max(minHealthySpeed, 16 * 1024)
    }
}

private struct HealthState {
    var port: UInt16 = 0
    var minHealthySpeed: Double = 8 * 1024
    var profileStreamIDs: [String: String?] = [:]
    var playlistProfileKeys: [String: String] = [:]
    var playlistKeys: Set<String> = []
    var refreshingRenewalKeys: Set<String> = []
    var refreshingPlaylistKeys: Set<String> = []
    var connections: [ObjectIdentifier: ConnectionHealth] = [:]
}

fileprivate struct ByteRangeSpan: Hashable {
    let start: Int64
    let end: Int64
    var length: Int64 { end - start + 1 }
}

private struct CachedPlaylistResponse {
    let profile: String
    let streamKey: String?
    let body: Data
    let cachedAt: TimeInterval
}

fileprivate struct HLSPrefetchKey: Hashable {
    let profile: String
    let url: String
    let byteRange: ByteRangeSpan?
}

fileprivate struct HLSSegmentSpec: Equatable {
    let url: URL
    let byteRange: ByteRangeSpan?
    let isKey: Bool
}

fileprivate struct CachedHLSSegment {
    let data: Data
    let contentType: String?
    let isKey: Bool
}

private final class HLSPrefetchState {
    let profile: String
    let streamKey: String?
    let headers: [String: String]
    let keys: [HLSSegmentSpec]
    let media: [HLSSegmentSpec]
    let mediaIndexByKey: [HLSPrefetchKey: Int]
    var attemptedIndices = Set<Int>()
    var inFlight: [HLSPrefetchKey: HLSPrefetchTransfer] = [:]
    var completed: [HLSPrefetchKey: CachedHLSSegment] = [:]
    var completedOrder: [HLSPrefetchKey] = []
    var cachedBytes: Int = 0

    init(profile: String, streamKey: String?, headers: [String: String], keys: [HLSSegmentSpec], media: [HLSSegmentSpec]) {
        self.profile = profile
        self.streamKey = streamKey
        self.headers = headers
        self.keys = keys
        self.media = media
        var map: [HLSPrefetchKey: Int] = [:]
        map.reserveCapacity(media.count)
        for (idx, spec) in media.enumerated() {
            let k = HLSPrefetchKey(profile: profile, url: spec.url.absoluteString, byteRange: spec.byteRange)
            if map[k] == nil { map[k] = idx }
        }
        self.mediaIndexByKey = map
    }
}

private struct StreamProfile {
    let headers: [String: String]
    let streamID: String?
    let generation: Int
    var localPlaylist: (url: URL, body: Data)?
}

/// 一个视频的换地址办法和换来的最新地址（只在中转队列上读写）
private final class UpstreamRenewal: @unchecked Sendable {
    let fetch: () async throws -> LocalStreamProxy.RenewedUpstream
    var current: URL?
    var currentHeaders: [String: String]?
    var renewedAt: Date?
    var refreshing = false
    var waiters: [(LocalStreamProxy.RenewedUpstream?) -> Void] = []

    init(_ fetch: @escaping () async throws -> LocalStreamProxy.RenewedUpstream) {
        self.fetch = fetch
    }
}

/// m3u8 播放列表的分片索引映射（只在中转队列上读写）
private final class PlaylistEntry: @unchecked Sendable {
    let rootURL: URL
    let headers: [String: String]
    let fetchRoot: (() async throws -> URL)?
    var renewedAt: Date?
    var refreshing = false
    var waiters: [(Bool) -> Void] = []
    var originalByChildURL: [String: (index: Int, lastPath: String)] = [:]
    var latestByOriginalURL: [String: URL] = [:]
    var latestByIndex: [Int: URL] = [:]
    var latestByLastPath: [String: URL] = [:]

    init(rootURL: URL, headers: [String: String], fetchRoot: (() async throws -> URL)?) {
        self.rootURL = rootURL
        self.headers = headers
        self.fetchRoot = fetchRoot
    }

    func recordInitialSegments(_ segments: [URL]) {
        for (idx, url) in segments.enumerated() {
            let key = url.absoluteString
            if originalByChildURL[key] == nil {
                originalByChildURL[key] = (idx, url.lastPathComponent)
            }
            latestByIndex[idx] = url
            latestByLastPath[url.lastPathComponent] = url
        }
    }

    func applyRefreshedSegments(_ segments: [URL]) {
        for (idx, url) in segments.enumerated() {
            latestByIndex[idx] = url
            latestByLastPath[url.lastPathComponent] = url
        }
        for (origString, meta) in originalByChildURL {
            if meta.index < segments.count {
                latestByOriginalURL[origString] = segments[meta.index]
            } else if let byName = latestByLastPath[meta.lastPath] {
                latestByOriginalURL[origString] = byName
            }
        }
    }

    func resolveUpdatedSegment(forOriginal original: URL, avoiding failed: URL) -> URL? {
        if let mapped = latestByOriginalURL[original.absoluteString], mapped != failed {
            return mapped
        }
        if let meta = originalByChildURL[original.absoluteString] {
            if let byIdx = latestByIndex[meta.index], byIdx != failed {
                latestByOriginalURL[original.absoluteString] = byIdx
                return byIdx
            }
            if let byName = latestByLastPath[meta.lastPath], byName != failed {
                latestByOriginalURL[original.absoluteString] = byName
                return byName
            }
        }
        if let byName = latestByLastPath[original.lastPathComponent], byName != failed {
            latestByOriginalURL[original.absoluteString] = byName
            return byName
        }
        return nil
    }
}

/// 视频头尾和热点字节块内存 LRU 缓存（48 MiB 上限，只在中转串行队列上访问）。
/// 常规顺序播放的中段大流量字节默认不写入此缓存，避免对整片进行无意义的内存拷贝与淘汰抖动。
private final class StreamBlockCache {
    struct Metadata {
        let totalSize: Int64
        let supportsRanges: Bool
        let contentType: String?
        let etag: String?
        let lastModified: String?
        let acceptRanges: String?
    }

    private struct Block {
        let start: Int64
        var data: Data
        var lastUsed: UInt64
        var pinned: Bool
        var end: Int64 { start + Int64(data.count) - 1 }
    }

    private struct Entry {
        var meta: Metadata
        var blocks: [Block] = []
    }

    private static let headPinBytes: Int64 = RuntimeEnvironment.isContainer ? 2 * 1_048_576 : 4 * 1_048_576
    private static let tailPinBytes: Int64 = RuntimeEnvironment.isContainer ? 2 * 1_048_576 : 4 * 1_048_576
    private static let maxSingleBlockBytes = 2 * 1_048_576
    private let maxTotalBytes = RuntimeEnvironment.isContainer ? 16 * 1_048_576 : 24 * 1_048_576
    private var entries: [String: Entry] = [:]
    private var clock: UInt64 = 0
    private(set) var totalBytes = 0

    /// 仅记录头尾索引区、热点小请求或显式预热字节；大文件中段顺序播放流跳过缓存写入，省去无意义拷贝与淘汰开销。
    func record(key: String, meta: Metadata, offset: Int64, data: Data, onlyPinRegion: Bool = false) {
        guard meta.totalSize > 0, offset >= 0, !data.isEmpty else { return }
        if onlyPinRegion {
            let tailFloor = max(0, meta.totalSize - Self.tailPinBytes)
            let endOffset = offset + Int64(data.count) - 1
            if offset >= Self.headPinBytes && endOffset < tailFloor {
                return
            }
        }
        if var existing = entries[key] {
            let sameTotal = existing.meta.totalSize == meta.totalSize
            let sameETag = existing.meta.etag == nil || meta.etag == nil || existing.meta.etag == meta.etag
            if !sameTotal || !sameETag {
                removeEntry(key: key)
                existing = Entry(meta: meta, blocks: [])
            } else {
                existing.meta = meta
            }
            entries[key] = existing
        } else {
            entries[key] = Entry(meta: meta, blocks: [])
        }

        // 按不超过 2 MiB 的块切分写入，方便局部淘汰
        var cursor = 0
        while cursor < data.count {
            let endCursor = min(data.count, cursor + Self.maxSingleBlockBytes)
            let slice = Data(data[cursor..<endCursor])
            let sliceStart = offset + Int64(cursor)
            insertSlice(key: key, totalSize: meta.totalSize, start: sliceStart, slice: slice)
            cursor = endCursor
        }
        evictIfNeeded()
    }

    func lookup(key: String, start: Int64, requestedEnd: Int64?, maxReturnBytes: Int = 4 * 1_048_576) -> (meta: Metadata, data: Data, resolvedEnd: Int64)? {
        guard var entry = entries[key], entry.meta.supportsRanges, entry.meta.totalSize > 0 else { return nil }
        let resolvedEnd = min(requestedEnd ?? (entry.meta.totalSize - 1), entry.meta.totalSize - 1)
        guard start >= 0, start <= resolvedEnd, !entry.blocks.isEmpty else { return nil }

        // 二分查找第一个 block.end >= start 的块
        var lo = 0
        var hi = entry.blocks.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if entry.blocks[mid].end < start {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        guard lo < entry.blocks.count, entry.blocks[lo].start <= start else { return nil }

        var output = Data()
        var needOffset = start
        clock += 1
        var i = lo
        while i < entry.blocks.count {
            let block = entry.blocks[i]
            if block.start > needOffset { break }
            let takeStart = Int(needOffset - block.start)
            let remainingInRequest = Int(min(Int64(maxReturnBytes - output.count), resolvedEnd - needOffset + 1))
            guard remainingInRequest > 0 else { break }
            let takeLimit = min(block.data.count, takeStart + remainingInRequest)
            guard takeLimit > takeStart else { break }
            let piece = block.data[takeStart..<takeLimit]
            output.append(piece)
            entry.blocks[i].lastUsed = clock
            needOffset += Int64(piece.count)
            if output.count >= maxReturnBytes || needOffset > resolvedEnd { break }
            i += 1
        }
        entries[key] = entry
        guard !output.isEmpty else { return nil }
        return (entry.meta, output, resolvedEnd)
    }

    private func insertSlice(key: String, totalSize: Int64, start: Int64, slice: Data) {
        guard var entry = entries[key] else { return }
        let end = start + Int64(slice.count) - 1
        let tailFloor = max(0, totalSize - Self.tailPinBytes)
        let pinned = start < Self.headPinBytes || end >= tailFloor
        clock += 1

        // 常见热路径：单调追加在最后一个块之后且无重叠，O(1) 完成
        if let last = entry.blocks.last, last.end < start {
            if last.end + 1 == start && last.data.count + slice.count <= Self.maxSingleBlockBytes {
                let lastIdx = entry.blocks.count - 1
                entry.blocks[lastIdx].data.append(slice)
                entry.blocks[lastIdx].lastUsed = clock
                entry.blocks[lastIdx].pinned = entry.blocks[lastIdx].pinned || pinned
                totalBytes += slice.count
            } else {
                entry.blocks.append(Block(start: start, data: slice, lastUsed: clock, pinned: pinned))
                totalBytes += slice.count
            }
            entries[key] = entry
            return
        }

        // 丢弃完全被覆盖的旧块或与新块区间重叠的旧块（简单清晰，不留碎片）
        var removedBytes = 0
        entry.blocks.removeAll { block in
            let overlaps = !(block.end < start || block.start > end)
            if overlaps { removedBytes += block.data.count }
            return overlaps
        }
        totalBytes -= removedBytes

        // 尽量与相邻且未超限的前一个块合并，减少数组碎片
        if let prevIdx = entry.blocks.lastIndex(where: { $0.end + 1 == start && $0.data.count + slice.count <= Self.maxSingleBlockBytes }) {
            entry.blocks[prevIdx].data.append(slice)
            entry.blocks[prevIdx].lastUsed = clock
            entry.blocks[prevIdx].pinned = entry.blocks[prevIdx].pinned || pinned
            totalBytes += slice.count
        } else {
            let block = Block(start: start, data: slice, lastUsed: clock, pinned: pinned)
            let insertIdx = entry.blocks.firstIndex(where: { $0.start > start }) ?? entry.blocks.count
            entry.blocks.insert(block, at: insertIdx)
            totalBytes += slice.count
        }
        entries[key] = entry
    }

    func invalidate(key: String) {
        removeEntry(key: key)
    }

    func purgeAll(keepingKey keepKey: String? = nil) {
        guard let keepKey else {
            entries.removeAll()
            totalBytes = 0
            return
        }
        if let kept = entries[keepKey] {
            entries = [keepKey: kept]
            totalBytes = kept.blocks.reduce(0) { $0 + $1.data.count }
        } else {
            entries.removeAll()
            totalBytes = 0
        }
    }

    private func removeEntry(key: String) {
        guard let existing = entries.removeValue(forKey: key) else { return }
        for b in existing.blocks { totalBytes -= b.data.count }
    }

    private func evictIfNeeded() {
        while totalBytes > maxTotalBytes {
            var bestKey: String?
            var bestIdx: Int?
            var bestScore: UInt64 = .max
            var bestPinned = true

            for (key, entry) in entries {
                for (idx, block) in entry.blocks.enumerated() {
                    if !block.pinned {
                        if bestPinned || block.lastUsed < bestScore {
                            bestPinned = false
                            bestScore = block.lastUsed
                            bestKey = key
                            bestIdx = idx
                        }
                    } else if bestPinned && block.lastUsed < bestScore {
                        bestScore = block.lastUsed
                        bestKey = key
                        bestIdx = idx
                    }
                }
            }
            guard let victimKey = bestKey, let victimIdx = bestIdx, var entry = entries[victimKey] else { break }
            let evicted = entry.blocks.remove(at: victimIdx)
            totalBytes -= evicted.data.count
            if entry.blocks.isEmpty { entries.removeValue(forKey: victimKey) } else { entries[victimKey] = entry }
        }
    }
}

/// Cancellation can race with registering a continuation on the proxy queue.
private final class ListenerCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
    }
}

extension LocalStreamProxy: URLSessionDataDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased() else {
            completionHandler(nil)
            return
        }
        let originalScheme = task.originalRequest?.url?.scheme?.lowercased()
        let schemeOK = scheme == "https" || (scheme == "http" && originalScheme == "http")
        guard schemeOK else {
            completionHandler(nil)
            return
        }
        var next = request
        if !Direct115Client.is115CookieHost(host) {
            next.setValue(nil, forHTTPHeaderField: "Cookie")
        }
        if let dataTask = task as? URLSessionDataTask {
            tasks[ObjectIdentifier(dataTask)]?.didRedirect(to: url)
        }
        completionHandler(next)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let handler = tasks[ObjectIdentifier(dataTask)] else {
            completionHandler(.cancel)
            return
        }
        completionHandler(handler.didReceive(response, from: dataTask) ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        tasks[ObjectIdentifier(dataTask)]?.didReceive(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        tasks.removeValue(forKey: ObjectIdentifier(task))?.didComplete(error)
    }
}

/// 探测 MP4 文件开头若干字节，判断 `moov` 索引是否在文件尾部。
/// 若先见到 `mdat` 再到文件尾，可直接算出尾部 `moov` 的精确字节区间供中转提前预取。
enum MP4MoovProbe: Equatable {
    case undetermined
    case moovAtHead
    case moovAtTail(start: Int64, end: Int64)

    static func inspect(prefix: Data, totalSize: Int64, maxTailBytes: Int64 = 4 * 1_048_576) -> MP4MoovProbe {
        guard totalSize > 16, prefix.count >= 12 else { return .undetermined }
        let firstType = boxType(in: prefix, at: 4)
        guard firstType == "ftyp" || firstType == "wide" || firstType == "free" || firstType == "moov" || firstType == "mdat" else {
            return .undetermined
        }
        var offset: Int64 = 0
        var iterations = 0
        while iterations < 32, offset + 8 <= Int64(prefix.count) {
            iterations += 1
            let pos = Int(offset)
            let size32 = readUInt32BE(prefix, at: pos)
            let type = boxType(in: prefix, at: pos + 4)
            let boxSize: Int64
            if size32 == 1 {
                guard pos + 16 <= prefix.count else { return .undetermined }
                let size64 = readUInt64BE(prefix, at: pos + 8)
                guard size64 >= 16, size64 <= UInt64(Int64.max) else { return .undetermined }
                boxSize = Int64(size64)
            } else if size32 == 0 {
                boxSize = totalSize - offset
            } else {
                guard size32 >= 8 else { return .undetermined }
                boxSize = Int64(size32)
            }
            if type == "moov" {
                return .moovAtHead
            }
            if type == "mdat" {
                let afterMdat = offset + boxSize
                guard afterMdat > offset, afterMdat < totalSize else { return .undetermined }
                let end = min(totalSize - 1, afterMdat + maxTailBytes - 1)
                return .moovAtTail(start: afterMdat, end: end)
            }
            guard boxSize > 0, offset <= Int64.max - boxSize else { return .undetermined }
            offset += boxSize
            if offset >= totalSize { return .undetermined }
        }
        return .undetermined
    }

    private static func boxType(in data: Data, at index: Int) -> String {
        guard index >= 0, index + 4 <= data.count else { return "" }
        let start = data.index(data.startIndex, offsetBy: index)
        let end = data.index(start, offsetBy: 4)
        return String(decoding: data[start..<end], as: UTF8.self)
    }

    private static func readUInt32BE(_ data: Data, at index: Int) -> UInt32 {
        let base = data.startIndex + index
        return (UInt32(data[base]) << 24)
            | (UInt32(data[base + 1]) << 16)
            | (UInt32(data[base + 2]) << 8)
            | UInt32(data[base + 3])
    }

    private static func readUInt64BE(_ data: Data, at index: Int) -> UInt64 {
        let hi = UInt64(readUInt32BE(data, at: index))
        let lo = UInt64(readUInt32BE(data, at: index + 4))
        return (hi << 32) | lo
    }
}

/// 探测 MKV / WebM（EBML）文件开头若干字节，定位 `SeekHead → Cues` 索引偏移（或回退到文件尾部 1.5 MiB）。
enum MKVCuesProbe: Equatable {
    case undetermined
    case cuesAtHead
    case cuesAtTail(start: Int64, end: Int64)

    private static let ebmlHeaderID: UInt32 = 0x1A45_DFA3
    private static let segmentID: UInt32 = 0x1853_8067
    private static let seekHeadID: UInt32 = 0x114D_9B74
    private static let seekEntryID: UInt32 = 0x4DBB
    private static let seekIDElement: UInt32 = 0x53AB
    private static let seekPositionElement: UInt32 = 0x53AC
    private static let cuesID: UInt32 = 0x1C53_BB6B
    private static let clusterID: UInt32 = 0x1F43_B675
    private static let fallbackTailBytes: Int64 = 1_572_864

    static func inspect(prefix: Data, totalSize: Int64, maxTailBytes: Int64 = 2 * 1_048_576) -> MKVCuesProbe {
        guard totalSize > 64, prefix.count >= 16 else { return .undetermined }
        let bytes = [UInt8](prefix)
        guard bytes[0] == 0x1A, bytes[1] == 0x45, bytes[2] == 0xDF, bytes[3] == 0xA3 else {
            return .undetermined
        }

        var cursor = 0
        guard let (ebmlID, afterEBMLID) = readElementID(bytes, at: cursor),
              ebmlID == ebmlHeaderID,
              let (ebmlSize, afterEBMLSize) = readVintSize(bytes, at: afterEBMLID),
              let ebmlBodySize = ebmlSize else {
            return .undetermined
        }
        guard ebmlBodySize <= UInt64(bytes.count), afterEBMLSize + Int(ebmlBodySize) <= bytes.count else {
            return .undetermined
        }
        cursor = afterEBMLSize + Int(ebmlBodySize)

        var segmentDataStart: Int64?
        var topIterations = 0
        while topIterations < 16, cursor < bytes.count {
            topIterations += 1
            guard let (elID, afterID) = readElementID(bytes, at: cursor),
                  let (elSize, afterSize) = readVintSize(bytes, at: afterID) else {
                break
            }
            if elID == segmentID {
                segmentDataStart = Int64(afterSize)
                cursor = afterSize
                break
            }
            guard let bodySize = elSize, bodySize <= UInt64(bytes.count - afterSize) else {
                break
            }
            cursor = afterSize + Int(bodySize)
        }

        guard let segStart = segmentDataStart else {
            return .undetermined
        }

        let fallbackStart = max(0, totalSize - min(maxTailBytes, fallbackTailBytes))
        var childIterations = 0
        while childIterations < 64, cursor < bytes.count {
            childIterations += 1
            guard let (childID, afterID) = readElementID(bytes, at: cursor),
                  let (childSize, afterSize) = readVintSize(bytes, at: afterID) else {
                break
            }
            if childID == cuesID {
                return .cuesAtHead
            }
            if childID == clusterID {
                return fallbackStart < totalSize ? .cuesAtTail(start: fallbackStart, end: totalSize - 1) : .undetermined
            }
            if childID == seekHeadID, let bodySize = childSize {
                let end = min(bytes.count, afterSize + Int(min(bodySize, UInt64(bytes.count))))
                if let relCuesPos = findCuesPosition(in: bytes, range: afterSize..<end) {
                    if relCuesPos <= Int64.max - segStart {
                        let absPos = segStart + relCuesPos
                        if absPos < 2 * 1_048_576 {
                            return .cuesAtHead
                        }
                        if absPos < totalSize {
                            let tailEnd = min(totalSize - 1, absPos + maxTailBytes - 1)
                            return .cuesAtTail(start: absPos, end: tailEnd)
                        }
                    }
                }
            }
            guard let bodySize = childSize, bodySize <= UInt64(bytes.count - afterSize) else {
                break
            }
            cursor = afterSize + Int(bodySize)
        }

        if bytes.count >= 16_384, fallbackStart < totalSize {
            return .cuesAtTail(start: fallbackStart, end: totalSize - 1)
        }
        return .undetermined
    }

    private static func findCuesPosition(in bytes: [UInt8], range: Range<Int>) -> Int64? {
        var cursor = range.lowerBound
        var iterations = 0
        while iterations < 128, cursor < range.upperBound {
            iterations += 1
            guard let (elID, afterID) = readElementID(bytes, at: cursor),
                  let (elSize, afterSize) = readVintSize(bytes, at: afterID),
                  let bodySize = elSize else {
                break
            }
            let bodyEnd = afterSize + Int(min(bodySize, UInt64(range.upperBound - afterSize)))
            if elID == seekEntryID, bodyEnd <= range.upperBound {
                var sub = afterSize
                var isCues = false
                var position: Int64?
                while sub < bodyEnd {
                    guard let (subID, afterSubID) = readElementID(bytes, at: sub),
                          let (subSize, afterSubSize) = readVintSize(bytes, at: afterSubID),
                          let subLen = subSize,
                          subLen <= UInt64(bodyEnd - afterSubSize) else {
                        break
                    }
                    let len = Int(subLen)
                    if subID == seekIDElement, len == 4 {
                        let targetID = (UInt32(bytes[afterSubSize]) << 24)
                            | (UInt32(bytes[afterSubSize + 1]) << 16)
                            | (UInt32(bytes[afterSubSize + 2]) << 8)
                            | UInt32(bytes[afterSubSize + 3])
                        if targetID == cuesID { isCues = true }
                    } else if subID == seekPositionElement, (1...8).contains(len) {
                        var value: UInt64 = 0
                        for i in 0..<len {
                            value = (value << 8) | UInt64(bytes[afterSubSize + i])
                        }
                        if value <= UInt64(Int64.max) { position = Int64(value) }
                    }
                    sub = afterSubSize + len
                }
                if isCues, let position { return position }
            }
            guard bodySize <= UInt64(range.upperBound - afterSize) else { break }
            cursor = afterSize + Int(bodySize)
        }
        return nil
    }

    private static func readElementID(_ bytes: [UInt8], at offset: Int) -> (id: UInt32, nextOffset: Int)? {
        guard offset < bytes.count else { return nil }
        let first = bytes[offset]
        guard first != 0 else { return nil }
        let length = first.leadingZeroBitCount + 1
        guard length <= 4, offset + length <= bytes.count else { return nil }
        var id: UInt32 = 0
        for i in 0..<length {
            id = (id << 8) | UInt32(bytes[offset + i])
        }
        return (id, offset + length)
    }

    /// 返回 `(size, nextOffset)`；`size == nil` 表示 EBML 未知长度（全 1 编码，如流式 Segment）。
    private static func readVintSize(_ bytes: [UInt8], at offset: Int) -> (size: UInt64?, nextOffset: Int)? {
        guard offset < bytes.count else { return nil }
        let first = bytes[offset]
        guard first != 0 else { return nil }
        let length = first.leadingZeroBitCount + 1
        guard length <= 8, offset + length <= bytes.count else { return nil }
        let mask: UInt8 = length == 8 ? 0 : UInt8((1 << (8 - length)) - 1)
        var value = UInt64(first & mask)
        var allOnes = (first & mask) == mask
        for i in 1..<length {
            let b = bytes[offset + i]
            value = (value << 8) | UInt64(b)
            if b != 0xFF { allOnes = false }
        }
        return (allOnes ? nil : value, offset + length)
    }
}

/// 统一容器索引探测：同时支持 MP4（`moov`）与 MKV/WebM（`SeekHead → Cues` / 尾部回退）。
enum ContainerIndexProbe: Equatable {
    case undetermined
    case indexAtHead
    /// `headBytesBeforeTailSwitch`：预热阶段读满这么多片头字节后立刻切去拉尾部索引
    case indexAtTail(start: Int64, end: Int64, headBytesBeforeTailSwitch: Int)

    static func inspect(prefix: Data, totalSize: Int64, maxTailBytes: Int64 = 4 * 1_048_576) -> ContainerIndexProbe {
        switch MP4MoovProbe.inspect(prefix: prefix, totalSize: totalSize, maxTailBytes: maxTailBytes) {
        case .moovAtHead:
            return .indexAtHead
        case .moovAtTail(let start, let end):
            return .indexAtTail(start: start, end: end, headBytesBeforeTailSwitch: 65_536)
        case .undetermined:
            break
        }
        switch MKVCuesProbe.inspect(prefix: prefix, totalSize: totalSize, maxTailBytes: min(maxTailBytes, 2 * 1_048_576)) {
        case .cuesAtHead:
            return .indexAtHead
        case .cuesAtTail(let start, let end):
            return .indexAtTail(start: start, end: end, headBytesBeforeTailSwitch: 262_144)
        case .undetermined:
            return .undetermined
        }
    }
}

private protocol UpstreamTaskHandler: AnyObject {
    func didRedirect(to url: URL)
    func didReceive(_ response: URLResponse, from dataTask: URLSessionDataTask) -> Bool
    func didReceive(_ data: Data)
    func didComplete(_ error: Error?)
}

/// 后台预热传输：拿到 115 直链后立刻开始拉取片头（或尾部 moov）写入 `StreamBlockCache`。
/// mpv 稍后打开同一偏移时可直接接管这条仍在进行的 URLSessionDataTask，零重复建连、零浪费首包。
private final class PrewarmTransfer: UpstreamTaskHandler {
    let key: String
    var url: URL
    let headers: [String: String]
    let rangeStart: Int64
    let rangeEnd: Int64
    let resume: Bool
    let followTailMoov: Bool
    private weak var proxy: LocalStreamProxy?

    private(set) var task: URLSessionDataTask?
    private(set) var responseReceived = false
    private(set) var meta: StreamBlockCache.Metadata?
    private(set) var actualStart: Int64 = 0
    private(set) var actualEnd: Int64 = 0
    private(set) var bufferedData = Data()
    private var probedMoov = false
    private var detectedTailRange: (start: Int64, end: Int64)?
    private var tailSwitchThreshold = 65_536
    private var finished = false

    init(
        key: String,
        url: URL,
        headers: [String: String],
        rangeStart: Int64,
        rangeEnd: Int64,
        resume: Bool,
        followTailMoov: Bool,
        proxy: LocalStreamProxy
    ) {
        self.key = key
        self.url = url
        self.headers = headers
        self.rangeStart = rangeStart
        self.rangeEnd = rangeEnd
        self.resume = resume
        self.followTailMoov = followTailMoov
        self.proxy = proxy
    }

    func start(request: URLRequest) {
        guard let proxy, !finished else { return }
        task = proxy.startTask(request, for: self)
    }

    func canBeAdopted(forStart start: Int64, requestedEnd: Int64?) -> Bool {
        guard !finished, task != nil, start == rangeStart else { return false }
        if responseReceived {
            guard meta != nil, actualStart == start else { return false }
            if let requestedEnd, requestedEnd < actualEnd { return false }
            return true
        }
        if let requestedEnd, requestedEnd < rangeEnd { return false }
        return true
    }

    /// 把正在进行的上游任务直接移交给 `ProxyConnection`，不再重复建连。
    func detachTaskForAdoption() -> URLSessionDataTask? {
        finished = true
        let running = task
        task = nil
        return running
    }

    func cancel() {
        guard !finished else { return }
        finished = true
        if let task {
            proxy?.detach(task)
            task.cancel()
        }
        task = nil
    }

    func didRedirect(to url: URL) {
        self.url = url
    }

    func didReceive(_ response: URLResponse, from dataTask: URLSessionDataTask) -> Bool {
        guard !finished, let http = response as? HTTPURLResponse,
              http.statusCode == 206,
              let range = Self.contentRange(of: http),
              range.start == rangeStart,
              let total = Self.totalLength(of: http), total > 0 else {
            finish(nextTail: nil)
            return false
        }
        responseReceived = true
        actualStart = range.start
        actualEnd = range.end
        meta = StreamBlockCache.Metadata(
            totalSize: total,
            supportsRanges: true,
            contentType: http.value(forHTTPHeaderField: "Content-Type"),
            etag: http.value(forHTTPHeaderField: "ETag"),
            lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
            acceptRanges: http.value(forHTTPHeaderField: "Accept-Ranges") ?? "bytes"
        )
        return true
    }

    func didReceive(_ data: Data) {
        guard !finished, let meta, let proxy, !data.isEmpty else { return }
        let offset = actualStart + Int64(bufferedData.count)
        bufferedData.append(data)
        proxy.blockCache.record(key: key, meta: meta, offset: offset, data: data)

        if followTailMoov && !probedMoov && actualStart == 0 && bufferedData.count >= 64 {
            let probe = ContainerIndexProbe.inspect(prefix: bufferedData, totalSize: meta.totalSize)
            switch probe {
            case .indexAtHead:
                probedMoov = true
            case .indexAtTail(let tailStart, let tailEnd, let threshold):
                probedMoov = true
                detectedTailRange = (tailStart, tailEnd)
                tailSwitchThreshold = threshold
            case .undetermined:
                if bufferedData.count >= 32_768 { probedMoov = true }
            }
        }
        // 检测到索引在文件尾部（MP4 moov / MKV Cues）后，读够头部基础字节即刻切去预取尾部索引，
        // 避免把预热时间浪费在尚未解析索引前无用的中段 mdat/Cluster 上（仍保持严格单连接串行）。
        if followTailMoov && detectedTailRange != nil && bufferedData.count >= tailSwitchThreshold {
            if let running = task {
                proxy.detach(running)
                running.cancel()
                task = nil
            }
            finish(nextTail: detectedTailRange)
        }
    }

    func didComplete(_ error: Error?) {
        task = nil
        guard !finished else { return }
        if error != nil {
            finish(nextTail: nil)
        } else {
            finish(nextTail: detectedTailRange)
        }
    }

    private func finish(nextTail: (start: Int64, end: Int64)?) {
        guard !finished else { return }
        finished = true
        if let task {
            proxy?.detach(task)
            task.cancel()
            self.task = nil
        }
        proxy?.prewarmDidFinish(self, nextTailRange: nextTail)
    }

    private static func totalLength(of response: HTTPURLResponse) -> Int64? {
        guard let value = response.value(forHTTPHeaderField: "Content-Range"),
              let total = value.split(separator: "/").last else { return nil }
        return Int64(total.trimmingCharacters(in: .whitespaces))
    }

    private static func contentRange(of response: HTTPURLResponse) -> (start: Int64, end: Int64)? {
        guard let value = response.value(forHTTPHeaderField: "Content-Range") else { return nil }
        let parts = value.split(separator: " ")
        guard parts.count == 2, parts[0].lowercased() == "bytes" else { return nil }
        guard let span = parts[1].split(separator: "/", maxSplits: 1).first else { return nil }
        let bounds = span.split(separator: "-")
        guard bounds.count == 2, let start = Int64(bounds[0]), let end = Int64(bounds[1]), end >= start else { return nil }
        return (start, end)
    }
}

/// HLS 密钥/分片后台并发预取传输：在 `LocalStreamProxy.queue` 上提前拉取未来若干分片进内存，
/// 若 mpv 请求到达时仍在下载，可直接无缝接管同一条 `URLSessionDataTask`，零重复建连。
private final class HLSPrefetchTransfer: UpstreamTaskHandler {
    let key: HLSPrefetchKey
    var url: URL
    let byteRange: ByteRangeSpan?
    let isKey: Bool
    let maxBytes: Int
    private weak var proxy: LocalStreamProxy?

    private(set) var task: URLSessionDataTask?
    private(set) var responseReceived = false
    private(set) var statusCode = 0
    private(set) var contentType: String?
    private(set) var expectedLength: Int64?
    private(set) var upstreamTotal: Int64?
    private(set) var discardRemaining: Int64 = 0
    private(set) var bufferedData = Data()
    private var finished = false

    init(key: HLSPrefetchKey, url: URL, byteRange: ByteRangeSpan?, isKey: Bool, maxBytes: Int, proxy: LocalStreamProxy) {
        self.key = key
        self.url = url
        self.byteRange = byteRange
        self.isKey = isKey
        self.maxBytes = maxBytes
        self.proxy = proxy
    }

    func start(request: URLRequest) {
        guard let proxy, !finished else { return }
        task = proxy.startTask(request, for: self)
    }

    var canBeAdopted: Bool {
        guard !finished, task != nil else { return false }
        if responseReceived {
            guard let expectedLength, expectedLength > 0 else { return false }
            return true
        }
        return true
    }

    func detachTaskForAdoption() -> URLSessionDataTask? {
        finished = true
        let running = task
        task = nil
        return running
    }

    func cancel() {
        guard !finished else { return }
        finished = true
        if let task {
            proxy?.detach(task)
            task.cancel()
        }
        task = nil
    }

    func didRedirect(to url: URL) {
        self.url = url
    }

    func didReceive(_ response: URLResponse, from dataTask: URLSessionDataTask) -> Bool {
        guard !finished, let http = response as? HTTPURLResponse else {
            finish(cached: nil)
            return false
        }
        statusCode = http.statusCode
        contentType = http.value(forHTTPHeaderField: "Content-Type")

        if let br = byteRange {
            if http.statusCode == 206, let range = Self.contentRange(of: http), range.start == br.start {
                let effectiveEnd = min(range.end, br.end)
                let len = effectiveEnd - range.start + 1
                guard len > 0, len <= Int64(maxBytes) else {
                    finish(cached: nil)
                    return false
                }
                expectedLength = len
                upstreamTotal = Self.totalLength(of: http)
                discardRemaining = 0
                responseReceived = true
                return true
            } else if http.statusCode == 200 {
                guard br.length <= Int64(maxBytes) else {
                    finish(cached: nil)
                    return false
                }
                expectedLength = br.length
                upstreamTotal = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
                discardRemaining = br.start
                responseReceived = true
                return true
            } else {
                finish(cached: nil)
                return false
            }
        }

        guard (200..<300).contains(http.statusCode) else {
            finish(cached: nil)
            return false
        }
        if let cl = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init) {
            guard cl > 0, cl <= Int64(maxBytes) else {
                finish(cached: nil)
                return false
            }
            expectedLength = cl
            upstreamTotal = cl
        } else {
            expectedLength = nil
            upstreamTotal = nil
        }
        discardRemaining = 0
        responseReceived = true
        return true
    }

    func didReceive(_ data: Data) {
        guard !finished, !data.isEmpty else { return }
        var slice = data
        if discardRemaining > 0 {
            let skip = Int(min(discardRemaining, Int64(slice.count)))
            discardRemaining -= Int64(skip)
            if skip >= slice.count { return }
            slice = slice.subdata(in: skip..<slice.count)
        }
        if let expectedLength {
            let remain = expectedLength - Int64(bufferedData.count)
            if remain <= 0 {
                completeEarlyWithFullSlice()
                return
            }
            if Int64(slice.count) > remain {
                slice = slice.prefix(Int(remain))
            }
        }
        guard bufferedData.count + slice.count <= maxBytes else {
            finish(cached: nil)
            return
        }
        bufferedData.append(slice)
        if let expectedLength, Int64(bufferedData.count) >= expectedLength, byteRange != nil, statusCode == 200 {
            completeEarlyWithFullSlice()
        }
    }

    private func completeEarlyWithFullSlice() {
        let cached = CachedHLSSegment(data: bufferedData, contentType: contentType, isKey: isKey)
        finish(cached: cached)
    }

    func didComplete(_ error: Error?) {
        task = nil
        guard !finished else { return }
        guard error == nil, responseReceived else {
            finish(cached: nil)
            return
        }
        if let expectedLength, Int64(bufferedData.count) < expectedLength {
            finish(cached: nil)
            return
        }
        guard !bufferedData.isEmpty else {
            finish(cached: nil)
            return
        }
        let cached = CachedHLSSegment(data: bufferedData, contentType: contentType, isKey: isKey)
        finish(cached: cached)
    }

    private func finish(cached: CachedHLSSegment?) {
        guard !finished else { return }
        finished = true
        if let task {
            proxy?.detach(task)
            task.cancel()
            self.task = nil
        }
        proxy?.hlsPrefetchDidFinish(self, cached: cached)
    }

    private static func totalLength(of response: HTTPURLResponse) -> Int64? {
        guard let value = response.value(forHTTPHeaderField: "Content-Range"),
              let total = value.split(separator: "/").last else { return nil }
        return Int64(total.trimmingCharacters(in: .whitespaces))
    }

    private static func contentRange(of response: HTTPURLResponse) -> (start: Int64, end: Int64)? {
        guard let value = response.value(forHTTPHeaderField: "Content-Range") else { return nil }
        let parts = value.split(separator: " ")
        guard parts.count == 2, parts[0].lowercased() == "bytes" else { return nil }
        guard let span = parts[1].split(separator: "/", maxSplits: 1).first else { return nil }
        let bounds = span.split(separator: "-")
        guard bounds.count == 2, let start = Int64(bounds[0]), let end = Int64(bounds[1]), end >= start else { return nil }
        return (start, end)
    }
}

/// mpv 发来的一个请求：读请求头，转成 URLSession 请求，再把响应原样写回去。一个连接只服务一个请求。
private final class ProxyConnection: UpstreamTaskHandler {
    /// 写给 mpv 的数据积压超过阈值就暂停下载，降到低水位再继续，减少快速 seek 取消时的下行队列积压
    private static let pauseBytes = RuntimeEnvironment.isContainer ? 2 * 1_048_576 : 4 * 1_048_576
    private static let resumeBytes = RuntimeEnvironment.isContainer ? 512 * 1024 : 1 * 1_048_576

    private let connection: NWConnection
    private let proxy: LocalStreamProxy
    private var requestData = Data()
    private var task: URLSessionDataTask?
    private var isHead = false
    private var headersSent = false
    private var isPlaylist = false
    private var playlistStatus = 200
    private var playlistData = Data()
    private var responseURL: URL?
    /// 当前实际连接的地址（可能经过 302 重定向到具体 CDN 节点，用于日志显示）
    private var upstreamURL: URL?
    /// 发起请求前使用的直链地址（未重定向，用于与 `renewal.current` 比对冷却，避免 302 导致冷却失效）
    private var requestUpstreamURL: URL?
    /// 播放器请求的原始地址（换地址时按它找）
    private var originalURL: URL?
    private var requestHeaders: [String: String] = [:]
    private var explicitStreamID: String?
    private var playlistKey: String?
    private var virtualByteRange: ByteRangeSpan?
    private var virtualClientStart: Int64 = 0
    private var virtualClientEnd: Int64 = 0
    private var virtualClientUsedRange = false
    private var upstreamDiscardRemaining: Int64 = 0
    private var trimUpstreamAtBodyEnd = false
    fileprivate var profileGeneration = 0
    private var connectionReady = true
    /// 这条连接已经因为地址被拒换过几次地址、等过几次再试
    private var renewCount = 0
    private var refusalWaits = 0
    /// 为了让同一个视频的新连接能连上，这条连接的下载先停了（mpv 还连着），之后从断开的位置接着下
    private var yielded = false
    /// 连接建立的先后（让出的连接里优先恢复最近的那条）
    fileprivate let serial: Int
    /// 文件总长度（Content-Range 里的 /总长），换地址续传时用它确认还是同一个文件
    private var bodyTotal: Int64?
    private var profile = ""
    private var pending = 0
    private var suspended = false
    private var closed = false

    // 上游连不上或下载到一半断了：自己等一会儿重试，下载到一半的就从断开的位置接着下，
    // mpv 那边看到的仍是一条不间断的响应。
    private var baseRequest: URLRequest?
    /// 已经交给 mpv 的响应内容有多少字节（不含响应头）
    private var deliveredBody: Int64 = 0
    /// 这条响应的内容在文件里从第几个字节开始、到第几个字节结束（206 或带长度的 200 才知道，续传靠这个）
    private var bodyStart: Int64 = 0
    private var bodyEnd: Int64?
    private var validator: String?
    private var cachedContentType: String?
    private var cachedAcceptRanges: String?
    private var cachedLastModified: String?
    private var cachedSupportsRanges = false
    /// 正在进行的这次请求是续传（或下一分段），要求上游从这个位置接上
    private var resumeFrom: Int64?
    private var retryCount = 0
    private var retryProgressMark: Int64 = 0
    private var renewProgressMark: Int64 = 0
    private var retryWork: DispatchWorkItem?
    private var renewalID: UUID?
    private var recoveryWindow: (deadline: TimeInterval, bytes: Int64)?

    // 分段滑动窗口与停滞检测
    private var clientRangeStart: Int64?
    private var clientRangeEnd: Int64?
    private var chunkingActive = false
    private var currentChunkActualEnd: Int64?
    private var deferredChunkOffset: Int64?
    private var fellBackFromBoundedRange = false
    private var awaitingResponseHeader = false
    /// 首包超时或 `-1005` 轮换连接池后，给下一次重试显式加 `Connection: close`，确保走全新底层 TCP+TLS。
    private var forceFreshConnectionOnNextLaunch = false
    private var stallTimer: DispatchSourceTimer?
    private var lastProgressUptime: TimeInterval = 0
    private var lastReceivedBytesUptime: TimeInterval = 0
    private var recentSampleStartUptime: TimeInterval = 0
    private var recentSampleBytes: Int64 = 0
    private var windowStartUptime: TimeInterval = 0
    private var windowBytes: Int64 = 0

    init(connection: NWConnection, proxy: LocalStreamProxy) {
        self.connection = connection
        self.proxy = proxy
        self.serial = proxy.nextSerial()
    }

    private var renewalKey: String? {
        if let explicitStreamID { return explicitStreamID }
        if let playlistKey { return playlistKey }
        return originalURL?.absoluteString
    }

    fileprivate var hasExplicitStreamID: Bool { explicitStreamID != nil }

    fileprivate func matchesStreamKey(_ key: String) -> Bool {
        explicitStreamID == key || playlistKey == key || originalURL?.absoluteString == key
    }

    fileprivate func matchesProfile(_ id: String) -> Bool { profile == id }

    private var isPlaylistChildStream: Bool {
        if virtualByteRange != nil { return true }
        guard let originalURL else { return false }
        return proxy.isPlaylistChild(url: originalURL, forProfile: profile, streamKey: explicitStreamID ?? playlistKey)
    }

    /// 同一个 115 视频的连接用同一个键（m3u8 子分片可并发，不参与单流抢占）
    fileprivate var streamKey: String? {
        if isPlaylistChildStream { return nil }
        if let explicitStreamID { return explicitStreamID }
        guard let originalURL, proxy.canRenew(forKey: originalURL.absoluteString) else { return nil }
        return originalURL.absoluteString
    }

    /// 这条连接的下载正在进行（或者马上要重发）
    fileprivate var holdsUpstream: Bool {
        !closed && (task != nil || retryWork != nil || renewalID != nil || deferredChunkOffset != nil)
    }

    fileprivate var isYielding: Bool { !closed && yielded }

    fileprivate var isClientAlive: Bool { !closed && connectionReady }

    fileprivate var isActiveMediaRequest: Bool { isClientAlive && !isHead && !yielded && !bodyComplete && holdsUpstream }

    fileprivate func isRecovering(at uptime: TimeInterval) -> Bool {
        guard let recoveryWindow else { return false }
        return uptime < recoveryWindow.deadline
    }

    private func beginRecovery() {
        // 多次重试共用一次期限。只有实际收到足量文件数据，下一次断流才重新计时。
        if let recoveryWindow, deliveredBody - recoveryWindow.bytes < 65_536 { return }
        recoveryWindow = (ProcessInfo.processInfo.systemUptime + LocalStreamProxy.recoveryGrace, deliveredBody)
        publishHealth()
    }

    private func publishHealth() {
        let id = ObjectIdentifier(self)
        if closed {
            proxy.removeConnectionHealth(id)
            return
        }
        let snapshot = ConnectionHealth(
            serial: serial,
            profile: profile,
            explicitStreamID: explicitStreamID,
            originalURLString: originalURL?.absoluteString,
            isActiveMediaRequest: isActiveMediaRequest,
            recoveryDeadline: recoveryWindow?.deadline,
            backpressuredOrRetrying: suspended || deferredChunkOffset != nil || pending >= Self.resumeBytes || retryWork != nil,
            hasTask: task != nil,
            lastReceivedBytesUptime: lastReceivedBytesUptime,
            recentSampleStartUptime: recentSampleStartUptime,
            recentSampleBytes: recentSampleBytes
        )
        proxy.updateConnectionHealth(id, snapshot)
    }

    fileprivate var canRefreshUpstream: Bool {
        guard !closed, !isHead, !isPlaylist, renewalID == nil, !suspended, deferredChunkOffset == nil else { return false }
        if !headersSent { return task != nil || retryWork != nil }
        return bodyEnd != nil && !bodyComplete && (task != nil || retryWork != nil || yielded)
    }

    fileprivate var isActivelyReceivingOrRecovering: Bool {
        guard !closed else { return false }
        if suspended || deferredChunkOffset != nil || pending >= Self.resumeBytes {
            return true
        }
        if retryWork != nil {
            return true
        }
        guard task != nil, lastReceivedBytesUptime > 0 else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastReceivedBytesUptime <= 4.0 else { return false }
        let elapsed = max(1.0, now - recentSampleStartUptime)
        let rate = Double(recentSampleBytes) / elapsed
        return rate >= max(proxy.minHealthySpeed, 16 * 1024)
    }

    fileprivate func didRedirect(to url: URL) {
        upstreamURL = url
    }

    fileprivate func forceClosePreempted() {
        close()
    }

    private func applyHeaders(_ headers: [String: String]?) {
        guard let headers, !headers.isEmpty else { return }
        for (name, value) in headers {
            requestHeaders[name] = value
            baseRequest?.setValue(value, forHTTPHeaderField: name)
        }
    }

    @discardableResult
    fileprivate func forceRefreshUpstream() -> Bool {
        guard canRefreshUpstream else { return false }
        beginRecovery()
        let resumeAt: Int64? = headersSent ? (bodyStart + deliveredBody) : nil
        retryWork?.cancel()
        retryWork = nil
        deferredChunkOffset = nil
        awaitingResponseHeader = false
        stopStallTimer()
        if let task {
            proxy.detach(task)
            task.cancel()
            self.task = nil
        }
        yielded = false
        suspended = false
        retryCount = 0
        refusalWaits = 0
        forceFreshConnectionOnNextLaunch = true
        proxy.rotateSession(force: true)
        publishHealth()

        if let key = renewalKey, let orig = originalURL, let failed = requestUpstreamURL ?? upstreamURL, proxy.canRenew(forKey: key) {
            if isPlaylistChildStream {
                proxy.renewPlaylistSegment(forKey: key, originalSegment: orig, failed: failed,
                                           completion: resumeAfterPlaylistRenewal(at: resumeAt, allowSameURL: true))
                return true
            }
            if proxy.needsNewAddress(forKey: key, failed: failed, ignoreCooldown: true) {
                proxy.note("主动切换 115 下载线路" + (resumeAt.map { "（从 \($0) 字节续传）" } ?? ""))
                proxy.renew(forKey: key, failed: failed, completion: resumeAfterRenewal(at: resumeAt, allowSameURL: true))
                return true
            }
            let current = proxy.currentUpstream(forKey: key, fallback: orig)
            requestUpstreamURL = current
            upstreamURL = current
            baseRequest?.url = current
            applyHeaders(proxy.currentUpstreamHeaders(forKey: key, fallback: requestHeaders))
        }
        proxy.note("重连上游下载节点" + (resumeAt.map { "（从 \($0) 字节续传）" } ?? ""))
        relaunch(resumingAt: resumeAt)
        return true
    }

    /// 把能续传的下载、尚未收到响应头的在途请求或正在换地址的请求挂起，给同一个视频的新连接腾位置。
    fileprivate func yieldUpstream() {
        guard isActiveMediaRequest, !isPlaylist,
              !(originalURL.map(LocalStreamProxy.looksLikePlaylistURL) ?? false) else { return }
        guard !headersSent || bodyEnd != nil else { return }
        retryWork?.cancel()
        retryWork = nil
        renewalID = nil
        deferredChunkOffset = nil
        awaitingResponseHeader = false
        stopStallTimer()
        if let task {
            proxy.detach(task)
            task.cancel()
        }
        task = nil
        resumeFrom = nil
        suspended = false
        yielded = true
        publishHealth()
        if headersSent {
            proxy.note("同一个视频开了新连接，旧连接先停在 \(bodyStart + deliveredBody) 字节")
        } else {
            proxy.note("同一个视频开了新连接，旧连接尚未收到响应头，已主动让出通道")
        }
    }

    /// 同一个视频别的下载都结束了，mpv 还连着这条：从停下的位置接着下
    fileprivate func resumeAfterYield() {
        guard yielded, isClientAlive else { return }
        yielded = false
        publishHealth()
        if bodyComplete {
            finish()
            return
        }
        if let key = renewalKey, let original = originalURL {
            let current = proxy.currentUpstream(forKey: key, fallback: original)
            upstreamURL = current
            baseRequest?.url = current
            applyHeaders(proxy.currentUpstreamHeaders(forKey: key, fallback: requestHeaders))
        }
        let offset = headersSent ? bodyStart + deliveredBody : nil
        proxy.note("接着下旧连接" + (offset.map { "，从 \($0) 字节开始" } ?? ""))
        relaunch(resumingAt: offset)
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.connectionReady = true
                self?.publishHealth()
            case .failed, .cancelled:
                self?.connectionReady = false
                self?.close()
            default:
                break
            }
        }
        connection.start(queue: proxy.queue)
        receiveRequest()
    }

    private func receiveRequest() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data { self.requestData.append(data) }
            if let end = self.requestData.range(of: Data("\r\n\r\n".utf8)) {
                self.handleRequest(String(decoding: self.requestData[..<end.lowerBound], as: UTF8.self))
                self.watchForClose()
            } else if isComplete || error != nil || self.requestData.count > 65536 {
                self.close()
            } else {
                self.receiveRequest()
            }
        }
    }

    /// mpv 跳转或关闭视频时会断开连接，这时把对应的下载也停掉
    private func watchForClose() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] _, _, isComplete, error in
            guard let self, !self.closed else { return }
            if isComplete || error != nil {
                self.connectionReady = false
                self.close()
            } else {
                self.watchForClose()
            }
        }
    }

    private func handleRequest(_ head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2, let target = proxy.resolve(path: String(parts[1])) else {
            respond(status: 404, text: "Not Found")
            return
        }
        isHead = parts[0] == "HEAD"
        originalURL = target.url
        explicitStreamID = target.streamID
        playlistKey = target.playlistKey
        virtualByteRange = target.byteRange
        profileGeneration = target.generation
        profile = target.profile
        let key = renewalKey ?? target.url.absoluteString
        let effectiveHeaders = proxy.currentUpstreamHeaders(forKey: key, fallback: target.headers)
        requestHeaders = effectiveHeaders
        let upstream = proxy.currentUpstream(forKey: key, fallback: target.url)
        requestUpstreamURL = upstream
        upstreamURL = upstream

        var rawRange: String?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            if name.caseInsensitiveCompare("Range") == .orderedSame {
                rawRange = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        let parsedRange = Self.parseBytesRange(rawRange)
        clientRangeStart = parsedRange?.start
        clientRangeEnd = parsedRange?.end

        let isLikelyPlaylistRoot = LocalStreamProxy.looksLikePlaylistURL(target.url) && !isPlaylistChildStream
        // 命中短时 m3u8 改写缓存：直接回环返回，省去 FFmpeg 探测与 HLS 解复用器连续两次拉取同一列表的往返延迟
        if isLikelyPlaylistRoot, let cachedPlaylist = proxy.cachedPlaylistResponse(profile: profile, originalURL: target.url) {
            let head = "HTTP/1.1 200 OK\r\n"
                + "Content-Type: application/vnd.apple.mpegurl\r\n"
                + "Content-Length: \(cachedPlaylist.count)\r\n"
                + "Connection: close\r\n\r\n"
            headersSent = true
            write(Data(head.utf8))
            if !isHead { write(cachedPlaylist) }
            finish()
            return
        }

        if target.url.isFileURL {
            respond(status: 404, text: "Not Found")
            return
        }

        // HLS 子分片（含 key.bin 与虚拟化 BYTERANGE 分片）先通知预取器滑动窗口，再尝试零延迟内存命中或在途接管
        if !isHead, isPlaylistChildStream {
            let prefetchKey = HLSPrefetchKey(profile: profile, url: upstream.absoluteString, byteRange: virtualByteRange)
            proxy.noteHLSSegmentRequested(profile: profile, key: prefetchKey)
            if let cached = proxy.takeCompletedHLSSegment(for: prefetchKey) {
                serveMemorySegment(cached.data, contentType: cached.contentType, parsedRange: parsedRange)
                return
            }
            let canAdoptStartZero: Bool
            if let parsed = parsedRange {
                if parsed.start == 0 {
                    if let reqEnd = parsed.end {
                        canAdoptStartZero = virtualByteRange.map { reqEnd >= $0.length - 1 } ?? false
                    } else {
                        canAdoptStartZero = true
                    }
                } else {
                    canAdoptStartZero = false
                }
            } else {
                canAdoptStartZero = true
            }
            if canAdoptStartZero,
               let transfer = proxy.takeAdoptableHLSPrefetch(for: prefetchKey),
               let runningTask = transfer.detachTaskForAdoption() {
                adoptHLSPrefetch(transfer, task: runningTask, parsedRange: parsedRange, effectiveHeaders: effectiveHeaders)
                return
            }
        }

        var request = URLRequest(url: upstream)
        request.httpMethod = isHead ? "HEAD" : "GET"
        for (name, value) in effectiveHeaders {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let vbr = virtualByteRange {
            let virtualTotal = vbr.length
            let cStart: Int64
            let cEnd: Int64
            if let parsed = parsedRange {
                guard parsed.start < virtualTotal else {
                    let head = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(virtualTotal)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    headersSent = true
                    write(Data(head.utf8))
                    finish()
                    return
                }
                cStart = parsed.start
                cEnd = min(parsed.end ?? (virtualTotal - 1), virtualTotal - 1)
                virtualClientUsedRange = true
            } else {
                cStart = 0
                cEnd = virtualTotal - 1
                virtualClientUsedRange = false
            }
            virtualClientStart = cStart
            virtualClientEnd = cEnd
            request.setValue("bytes=\(vbr.start + cStart)-\(vbr.start + cEnd)", forHTTPHeaderField: "Range")
        } else if !isLikelyPlaylistRoot, let rawRange {
            request.setValue(rawRange, forHTTPHeaderField: "Range")
        }
        // 不要压缩：视频的字节位置要和 Range 对得上
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        baseRequest = request

        let playlistCandidate = LocalStreamProxy.looksLikePlaylistURL(target.url) || isPlaylistChildStream
        let canChunk = !isHead && !playlistCandidate && proxy.chunkSize > 0 && parsedRange != nil

        // 若后台预热正在拉取相同起始偏移，直接接管这条在途连接，免去重复建连或等待重开
        if !isHead, !playlistCandidate, let parsed = parsedRange,
           let prewarm = proxy.takeAdoptablePrewarm(forKey: key, start: parsed.start, requestedEnd: parsed.end),
           let runningTask = prewarm.detachTaskForAdoption() {
            proxy.claimUpstream(for: self)
            upstreamURL = prewarm.url
            if prewarm.responseReceived, let meta = prewarm.meta {
                let total = meta.totalSize
                let resolvedEnd = min(parsed.end ?? (total - 1), total - 1)
                let expectedTotal = resolvedEnd - parsed.start + 1
                var head = "HTTP/1.1 206 Partial Content\r\n"
                if let ct = meta.contentType { head += "Content-Type: \(ct)\r\n" }
                head += "Content-Length: \(expectedTotal)\r\n"
                head += "Content-Range: bytes \(parsed.start)-\(resolvedEnd)/\(total)\r\n"
                if let ar = meta.acceptRanges { head += "Accept-Ranges: \(ar)\r\n" }
                if let lm = meta.lastModified { head += "Last-Modified: \(lm)\r\n" }
                if let et = meta.etag { head += "ETag: \(et)\r\n" }
                head += "Connection: close\r\n\r\n"

                headersSent = true
                bodyStart = parsed.start
                bodyEnd = resolvedEnd
                bodyTotal = total
                currentChunkActualEnd = prewarm.actualEnd
                validator = meta.etag
                cachedContentType = meta.contentType
                cachedAcceptRanges = meta.acceptRanges
                cachedLastModified = meta.lastModified
                cachedSupportsRanges = meta.supportsRanges
                chunkingActive = prewarm.actualEnd < resolvedEnd
                deliveredBody = Int64(prewarm.bufferedData.count)

                write(Data(head.utf8))
                write(prewarm.bufferedData)
                if bodyComplete {
                    proxy.detach(runningTask)
                    runningTask.cancel()
                    finish()
                    return
                }
                let now = ProcessInfo.processInfo.systemUptime
                lastProgressUptime = now
                windowStartUptime = now
                windowBytes = 0
                awaitingResponseHeader = false
                task = runningTask
                proxy.reassignTask(runningTask, to: self)
                publishHealth()
                startStallTimer()
                return
            } else {
                chunkingActive = canChunk || parsed.end == nil || (parsed.end ?? Int64.max) > prewarm.rangeEnd
                let now = ProcessInfo.processInfo.systemUptime
                lastProgressUptime = now
                windowStartUptime = now
                windowBytes = 0
                awaitingResponseHeader = true
                task = runningTask
                proxy.reassignTask(runningTask, to: self)
                publishHealth()
                startStallTimer()
                return
            }
        }

        // 先查内存头尾与热点缓存：命中的话可直接返回（或仅向 115 拉取剩余部分）
        if !isHead, !playlistCandidate, let parsed = parsedRange,
           let hit = proxy.blockCache.lookup(key: key, start: parsed.start, requestedEnd: parsed.end) {
            let meta = hit.meta
            let resolvedEnd = hit.resolvedEnd
            let total = meta.totalSize
            let expectedTotal = resolvedEnd - parsed.start + 1
            var head = "HTTP/1.1 206 Partial Content\r\n"
            if let ct = meta.contentType { head += "Content-Type: \(ct)\r\n" }
            head += "Content-Length: \(expectedTotal)\r\n"
            head += "Content-Range: bytes \(parsed.start)-\(resolvedEnd)/\(total)\r\n"
            if let ar = meta.acceptRanges { head += "Accept-Ranges: \(ar)\r\n" }
            if let lm = meta.lastModified { head += "Last-Modified: \(lm)\r\n" }
            if let et = meta.etag { head += "ETag: \(et)\r\n" }
            head += "Connection: close\r\n\r\n"

            headersSent = true
            bodyStart = parsed.start
            bodyEnd = resolvedEnd
            bodyTotal = total
            validator = meta.etag
            cachedContentType = meta.contentType
            cachedAcceptRanges = meta.acceptRanges
            cachedLastModified = meta.lastModified
            cachedSupportsRanges = meta.supportsRanges
            chunkingActive = canChunk && ((resolvedEnd - (parsed.start + Int64(hit.data.count)) + 1) > proxy.chunkSize)
            deliveredBody = Int64(hit.data.count)

            write(Data(head.utf8))
            write(hit.data)
            if bodyComplete {
                finish()
                return
            }
            if !isHead { proxy.claimUpstream(for: self) }
            relaunch(resumingAt: parsed.start + Int64(hit.data.count))
            return
        }

        if canChunk, let parsed = parsedRange {
            let firstChunk = proxy.effectiveInitialChunkSize
            let maxEnd = parsed.start + firstChunk - 1
            if let cEnd = parsed.end {
                if cEnd > maxEnd {
                    request.setValue("bytes=\(parsed.start)-\(maxEnd)", forHTTPHeaderField: "Range")
                    chunkingActive = true
                }
            } else {
                request.setValue("bytes=\(parsed.start)-\(maxEnd)", forHTTPHeaderField: "Range")
                chunkingActive = true
            }
        }

        if !isHead { proxy.claimUpstream(for: self) }
        startUpstreamTask(request)
    }

    private func serveMemorySegment(_ data: Data, contentType: String?, parsedRange: (start: Int64, end: Int64?)?) {
        let total = Int64(data.count)
        let ct = contentType ?? "application/octet-stream"
        if let parsed = parsedRange {
            guard parsed.start < total else {
                let head = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(total)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                headersSent = true
                write(Data(head.utf8))
                finish()
                return
            }
            let resolvedEnd = min(parsed.end ?? (total - 1), total - 1)
            let slice = data.subdata(in: Int(parsed.start)..<Int(resolvedEnd + 1))
            let head = "HTTP/1.1 206 Partial Content\r\n"
                + "Content-Type: \(ct)\r\n"
                + "Content-Length: \(slice.count)\r\n"
                + "Content-Range: bytes \(parsed.start)-\(resolvedEnd)/\(total)\r\n"
                + "Accept-Ranges: bytes\r\n"
                + "Connection: close\r\n\r\n"
            headersSent = true
            bodyStart = parsed.start
            bodyEnd = resolvedEnd
            bodyTotal = total
            deliveredBody = Int64(slice.count)
            write(Data(head.utf8))
            if !slice.isEmpty { write(slice) }
            finish()
        } else {
            let head = "HTTP/1.1 200 OK\r\n"
                + "Content-Type: \(ct)\r\n"
                + "Content-Length: \(data.count)\r\n"
                + "Accept-Ranges: bytes\r\n"
                + "Connection: close\r\n\r\n"
            headersSent = true
            bodyStart = 0
            bodyEnd = total - 1
            bodyTotal = total
            deliveredBody = total
            write(Data(head.utf8))
            if !data.isEmpty { write(data) }
            finish()
        }
    }

    private func adoptHLSPrefetch(
        _ transfer: HLSPrefetchTransfer,
        task runningTask: URLSessionDataTask,
        parsedRange: (start: Int64, end: Int64?)?,
        effectiveHeaders: [String: String]
    ) {
        upstreamURL = transfer.url
        var fallbackRequest = URLRequest(url: transfer.url)
        fallbackRequest.httpMethod = "GET"
        for (name, value) in effectiveHeaders {
            fallbackRequest.setValue(value, forHTTPHeaderField: name)
        }
        if let vbr = virtualByteRange {
            virtualClientStart = 0
            virtualClientEnd = vbr.length - 1
            virtualClientUsedRange = (parsedRange != nil)
            fallbackRequest.setValue("bytes=\(vbr.start)-\(vbr.end)", forHTTPHeaderField: "Range")
        }
        fallbackRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        baseRequest = fallbackRequest

        let now = ProcessInfo.processInfo.systemUptime
        lastProgressUptime = now
        windowStartUptime = now
        windowBytes = 0

        if transfer.responseReceived, let expectedLength = transfer.expectedLength, expectedLength > 0 {
            let ct = transfer.contentType ?? "application/octet-stream"
            let head: String
            if parsedRange != nil {
                head = "HTTP/1.1 206 Partial Content\r\n"
                    + "Content-Type: \(ct)\r\n"
                    + "Content-Length: \(expectedLength)\r\n"
                    + "Content-Range: bytes 0-\(expectedLength - 1)/\(expectedLength)\r\n"
                    + "Accept-Ranges: bytes\r\n"
                    + "Connection: close\r\n\r\n"
            } else {
                head = "HTTP/1.1 200 OK\r\n"
                    + "Content-Type: \(ct)\r\n"
                    + "Content-Length: \(expectedLength)\r\n"
                    + "Accept-Ranges: bytes\r\n"
                    + "Connection: close\r\n\r\n"
            }
            headersSent = true
            cachedContentType = ct
            if let vbr = virtualByteRange {
                bodyStart = vbr.start
                bodyEnd = vbr.start + expectedLength - 1
                bodyTotal = transfer.upstreamTotal
                upstreamDiscardRemaining = transfer.discardRemaining
                trimUpstreamAtBodyEnd = (transfer.statusCode == 200)
            } else {
                bodyStart = 0
                bodyEnd = expectedLength - 1
                bodyTotal = expectedLength
                upstreamDiscardRemaining = 0
                trimUpstreamAtBodyEnd = false
            }
            deliveredBody = Int64(transfer.bufferedData.count)
            write(Data(head.utf8))
            if !transfer.bufferedData.isEmpty {
                lastReceivedBytesUptime = now
                recentSampleStartUptime = now
                recentSampleBytes = Int64(transfer.bufferedData.count)
                write(transfer.bufferedData)
            }
            if bodyComplete {
                proxy.detach(runningTask)
                runningTask.cancel()
                finish()
                return
            }
            awaitingResponseHeader = false
            task = runningTask
            proxy.reassignTask(runningTask, to: self)
            publishHealth()
            startStallTimer()
        } else {
            awaitingResponseHeader = true
            task = runningTask
            proxy.reassignTask(runningTask, to: self)
            publishHealth()
            startStallTimer()
        }
    }

    private var effectiveStallTimeout: TimeInterval {
        let base = proxy.stallTimeout
        guard base > 0 else { return 0 }
        guard awaitingResponseHeader else { return base }
        let headerTimeouts: [TimeInterval]
        if proxy.usesCustomResponseHeaderTimeouts {
            headerTimeouts = proxy.responseHeaderTimeouts
        } else if isPlaylistChildStream {
            headerTimeouts = proxy.hlsSegmentHeaderTimeouts
        } else if originalURL.map(LocalStreamProxy.looksLikePlaylistURL) == true {
            headerTimeouts = proxy.hlsPlaylistHeaderTimeouts
        } else {
            headerTimeouts = proxy.responseHeaderTimeouts
        }
        guard !headerTimeouts.isEmpty, retryCount < headerTimeouts.count else { return base }
        return min(base, headerTimeouts[retryCount])
    }

    private func startUpstreamTask(_ request: URLRequest) {
        let now = ProcessInfo.processInfo.systemUptime
        lastProgressUptime = now
        windowStartUptime = now
        windowBytes = 0
        awaitingResponseHeader = true
        task = proxy.startTask(request, for: self)
        publishHealth()
        startStallTimer()
    }

    private func startStallTimer() {
        stopStallTimer()
        let timeout = effectiveStallTimeout
        guard timeout > 0 else { return }
        let interval = max(0.05, min(0.5, timeout / 4.0))
        let timer = DispatchSource.makeTimerSource(queue: proxy.queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in self?.checkStall() }
        stallTimer = timer
        timer.resume()
    }

    private func stopStallTimer() {
        stallTimer?.cancel()
        stallTimer = nil
    }

    private func checkStall() {
        guard !closed, !yielded, !suspended, let running = task else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // 本地写队列积压超过恢复水位时，说明播放端尚未消费完已有数据（如暂停或缓存已满），不判上游停滞
        if pending >= Self.resumeBytes {
            lastProgressUptime = now
            windowStartUptime = now
            windowBytes = 0
            return
        }
        let silentFor = now - lastProgressUptime
        let headerWait = awaitingResponseHeader
        let timeout = effectiveStallTimeout
        var stalledReason: String?
        if timeout > 0, silentFor >= timeout {
            let phase = headerWait ? "首包" : ""
            stalledReason = "上游节点\(phase) \(String(format: "%.1f", silentFor)) 秒无响应（\(upstreamURL?.host ?? "")），已转发 \(deliveredBody) 字节"
        } else if proxy.minHealthySpeed > 0, headersSent, windowBytes > 0 {
            let windowElapsed = now - windowStartUptime
            let slowWindow = max(proxy.stallTimeout + 4.0, 16.0)
            if windowElapsed >= slowWindow {
                let speed = Double(windowBytes) / windowElapsed
                if speed < proxy.minHealthySpeed {
                    stalledReason = "上游节点过慢（\(Int(speed / 1024)) KB/s），已转发 \(deliveredBody) 字节"
                } else {
                    windowStartUptime = now
                    windowBytes = 0
                }
            }
        }
        guard let reason = stalledReason else { return }
        stopStallTimer()
        awaitingResponseHeader = false
        proxy.detach(running)
        running.cancel()
        task = nil
        if headerWait {
            // 非 HLS 子分片首包无响应往往源于 115 连接池半关/黑洞，立刻轮换连接池；
            // HLS 子分片为多片并发拉取，首轮超时不全局轮换以免误伤同域其他分片的 HTTP/2 复用，第 2 轮起再轮换。
            if !isPlaylistChildStream || retryCount >= 1 {
                proxy.rotateSession()
                forceFreshConnectionOnNextLaunch = true
            }
        }
        publishHealth()

        // 首包连续 2 次超时（第 2 次已在全新连接池重试仍 0 字节，此时 retryCount == 1）立刻换 115 新直链切 CDN 节点；
        // 传输中途停滞则保持连续 2 次重试后再换链，防止偶发抖动频繁请求接口。
        let renewThreshold = headerWait ? 1 : 2
        if retryCount >= renewThreshold, !isPlaylistChildStream, let key = renewalKey, let failed = requestUpstreamURL ?? upstreamURL,
           proxy.canRenew(forKey: key), proxy.needsNewAddress(forKey: key, failed: failed, ignoreCooldown: true),
           renewUpstream(reason, cancelling: nil, resumeAt: headersSent ? (bodyStart + deliveredBody) : nil, ignoreCooldown: true) {
            return
        }
        if scheduleRetry(reason, cancelling: nil, immediateFirstRetry: headerWait) { return }
        if headersSent { close() } else { respond(status: 502, text: "Bad Gateway") }
    }

    /// 返回 false：这次响应不要了（已经安排好重试，或者连接已经关了），系统会取消这个下载
    func didReceive(_ response: URLResponse, from dataTask: URLSessionDataTask) -> Bool {
        guard !closed else { return false }
        guard let http = response as? HTTPURLResponse else {
            awaitingResponseHeader = false
            respond(status: 502, text: "Bad Gateway")
            return false
        }
        awaitingResponseHeader = false
        lastProgressUptime = ProcessInfo.processInfo.systemUptime
        if let start = resumeFrom {
            // 续传或下一分段：响应头早就发给 mpv 了，这里只确认上游真的从断开的位置接上，而且还是同一个文件
            resumeFrom = nil
            if Self.isRefused(status: http.statusCode),
               renewUpstream("续传时上游返回 HTTP \(http.statusCode)", cancelling: dataTask, resumeAt: start) {
                return false
            }
            if Self.isTransient(status: http.statusCode),
               scheduleRetry("续传时上游返回 HTTP \(http.statusCode)", cancelling: dataTask) {
                return false
            }
            let newValidator = http.value(forHTTPHeaderField: "ETag")
            let newTotal = Self.totalLength(of: http)
            let sameSize = bodyTotal != nil && newTotal == bodyTotal
            let sameFile = validator == nil || newValidator == nil || validator == newValidator || sameSize
            guard http.statusCode == 206, let chunkRange = Self.contentRange(of: http), chunkRange.start == start, sameFile else {
                if let key = renewalKey, !sameFile {
                    proxy.blockCache.invalidate(key: key)
                }
                proxy.note("续传失败：上游返回 HTTP \(http.statusCode)，没能从 \(start) 字节接上")
                close()
                return false
            }
            currentChunkActualEnd = chunkRange.end
            return true
        }
        responseURL = http.url
        if http.statusCode == 416, chunkingActive, clientRangeEnd == nil, !fellBackFromBoundedRange,
           let start = clientRangeStart {
            // 万一某个非 115 服务器不接受有界的分段 Range，退回开放式 bytes=start- 重发一次
            fellBackFromBoundedRange = true
            chunkingActive = false
            proxy.detach(dataTask)
            task = nil
            stopStallTimer()
            baseRequest?.setValue("bytes=\(start)-", forHTTPHeaderField: "Range")
            relaunch(resumingAt: nil)
            return false
        }
        if Self.isRefused(status: http.statusCode),
           renewUpstream("上游返回 HTTP \(http.statusCode)（\(http.url?.host ?? "")）", cancelling: dataTask, resumeAt: nil) {
            return false
        }
        if Self.isTransient(status: http.statusCode),
           scheduleRetry("上游返回 HTTP \(http.statusCode)（\(http.url?.host ?? "")）", cancelling: dataTask) {
            return false
        }
        if http.statusCode >= 400 {
            proxy.note("上游返回 HTTP \(http.statusCode)：\(http.url?.host ?? "")")
        }
        let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        let path = (http.url?.path ?? upstreamURL?.path ?? "").lowercased()
        if (200..<300).contains(http.statusCode), type.contains("mpegurl") || path.hasSuffix(".m3u8") || path.hasSuffix(".m3u") {
            // 播放列表整份收完，改好地址再发
            isPlaylist = true
            chunkingActive = false
            playlistStatus = http.statusCode
            publishHealth()
            return true
        }

        let arHeader = http.value(forHTTPHeaderField: "Accept-Ranges")
        let lmHeader = http.value(forHTTPHeaderField: "Last-Modified")
        let etagHeader = http.value(forHTTPHeaderField: "ETag")
        let ctHeader = http.value(forHTTPHeaderField: "Content-Type")
        validator = etagHeader
        cachedContentType = ctHeader
        cachedAcceptRanges = arHeader
        cachedLastModified = lmHeader

        var forwardStatus = http.statusCode
        var forwardContentRange = http.value(forHTTPHeaderField: "Content-Range")
        var forwardContentLength = http.value(forHTTPHeaderField: "Content-Length")
        var forwardAcceptRanges = arHeader

        if let vbr = virtualByteRange, (200..<300).contains(http.statusCode) {
            chunkingActive = false
            let expectedUpstreamStart = vbr.start + virtualClientStart
            let expectedUpstreamEnd = vbr.start + virtualClientEnd
            if http.statusCode == 206, let range = Self.contentRange(of: http), range.start == expectedUpstreamStart {
                bodyStart = range.start
                let effectiveEnd = min(range.end, expectedUpstreamEnd)
                bodyEnd = effectiveEnd
                currentChunkActualEnd = effectiveEnd
                bodyTotal = Self.totalLength(of: http)
                upstreamDiscardRemaining = 0
                trimUpstreamAtBodyEnd = range.end > expectedUpstreamEnd
                cachedSupportsRanges = true
            } else if http.statusCode == 200 {
                bodyStart = expectedUpstreamStart
                bodyEnd = expectedUpstreamEnd
                currentChunkActualEnd = expectedUpstreamEnd
                bodyTotal = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
                upstreamDiscardRemaining = expectedUpstreamStart
                trimUpstreamAtBodyEnd = true
                cachedSupportsRanges = false
            } else {
                proxy.note("虚拟分片 Range 响应不匹配：HTTP \(http.statusCode)")
                respond(status: 502, text: "Bad Gateway")
                return false
            }
            let outLen = max(0, (bodyEnd! - bodyStart) + 1)
            let virtualTotal = vbr.length
            forwardContentLength = String(outLen)
            forwardAcceptRanges = "bytes"
            if virtualClientUsedRange {
                forwardStatus = 206
                forwardContentRange = "bytes \(virtualClientStart)-\(virtualClientStart + outLen - 1)/\(virtualTotal)"
            } else {
                forwardStatus = 200
                forwardContentRange = nil
            }
        } else if http.statusCode == 206, let range = Self.contentRange(of: http) {
            bodyStart = range.start
            currentChunkActualEnd = range.end
            let total = Self.totalLength(of: http)
            bodyTotal = total
            cachedSupportsRanges = true
            if chunkingActive, let total, total > 0 {
                let targetEnd = max(range.start, min(clientRangeEnd ?? (total - 1), total - 1))
                bodyEnd = targetEnd
                forwardContentRange = "bytes \(range.start)-\(targetEnd)/\(total)"
                forwardContentLength = String(targetEnd - range.start + 1)
            } else {
                chunkingActive = false
                bodyEnd = range.end
            }
        } else if http.statusCode == 200, let length = http.value(forHTTPHeaderField: "Content-Length").flatMap({ Int64($0) }), length > 0 {
            chunkingActive = false
            bodyStart = 0
            bodyEnd = length - 1
            bodyTotal = length
            cachedSupportsRanges = (arHeader ?? "").lowercased().contains("bytes")
        } else {
            chunkingActive = false
            bodyTotal = Self.totalLength(of: http) ?? bodyEnd.map { $0 + 1 }
            cachedSupportsRanges = http.statusCode == 206 || (arHeader ?? "").lowercased().contains("bytes")
        }

        var head = "HTTP/1.1 \(forwardStatus) \(Self.reason(forwardStatus))\r\n"
        if let ctHeader { head += "Content-Type: \(ctHeader)\r\n" }
        if let forwardContentLength { head += "Content-Length: \(forwardContentLength)\r\n" }
        if let forwardContentRange { head += "Content-Range: \(forwardContentRange)\r\n" }
        if let forwardAcceptRanges { head += "Accept-Ranges: \(forwardAcceptRanges)\r\n" }
        if let lmHeader { head += "Last-Modified: \(lmHeader)\r\n" }
        if let etagHeader { head += "ETag: \(etagHeader)\r\n" }
        head += "Connection: close\r\n\r\n"
        headersSent = true
        publishHealth()
        write(Data(head.utf8))
        return true
    }

    func didReceive(_ data: Data) {
        guard !closed else { return }
        let now = ProcessInfo.processInfo.systemUptime
        lastProgressUptime = now
        windowBytes += Int64(data.count)
        if !data.isEmpty, !isHead {
            lastReceivedBytesUptime = now
            if recentSampleStartUptime == 0 || now - recentSampleStartUptime >= 4.0 {
                recentSampleStartUptime = now
                recentSampleBytes = Int64(data.count)
            } else {
                recentSampleBytes += Int64(data.count)
            }
        }
        if isPlaylist {
            playlistData.append(data)
        } else if !isHead {
            var payload = data
            if upstreamDiscardRemaining > 0 {
                let skip = Int(min(upstreamDiscardRemaining, Int64(payload.count)))
                upstreamDiscardRemaining -= Int64(skip)
                if skip >= payload.count { return }
                payload = payload.subdata(in: skip..<payload.count)
            }
            if trimUpstreamAtBodyEnd, let end = bodyEnd {
                let remaining = end - (bodyStart + deliveredBody) + 1
                if remaining <= 0 {
                    if let running = task {
                        proxy.detach(running)
                        running.cancel()
                        task = nil
                    }
                    stopStallTimer()
                    finish()
                    return
                }
                if Int64(payload.count) > remaining {
                    payload = payload.prefix(Int(remaining))
                }
            }
            guard !payload.isEmpty else { return }
            let offset = bodyStart + deliveredBody
            if !isPlaylistChildStream, let key = renewalKey, let total = bodyTotal, total > 0 {
                let isSmallRequest = bodyEnd.map { $0 - bodyStart + 1 <= 2 * 1_048_576 } ?? false
                let meta = StreamBlockCache.Metadata(
                    totalSize: total,
                    supportsRanges: cachedSupportsRanges,
                    contentType: cachedContentType,
                    etag: validator,
                    lastModified: cachedLastModified,
                    acceptRanges: cachedAcceptRanges
                )
                proxy.blockCache.record(key: key, meta: meta, offset: offset, data: payload, onlyPinRegion: !isSmallRequest)
            }
            deliveredBody += Int64(payload.count)
            // 换地址/重试后已经稳定收到至少 64 KiB 实质视频数据，清零本次故障计数以支持多小时长片续命
            if renewCount > 0, deliveredBody - renewProgressMark >= 65_536 {
                renewCount = 0
                refusalWaits = 0
            }
            // 在把数据写入回环 socket 之前先发布健康快照，确保消费方读到字节后立刻能看到最新健康状态
            publishHealth()
            write(payload)
            if trimUpstreamAtBodyEnd && bodyComplete {
                if let running = task {
                    proxy.detach(running)
                    running.cancel()
                    task = nil
                }
                stopStallTimer()
                finish()
            }
        }
    }

    func didComplete(_ error: Error?) {
        task = nil
        awaitingResponseHeader = false
        stopStallTimer()
        publishHealth()
        guard !closed else { return }
        if let error {
            let detail = "上游连接失败：\(LocalStreamProxy.summary(of: error))（\(upstreamURL?.host ?? "")），已转发 \(deliveredBody) 字节"
            // 数据其实已经全部交给 mpv 了，只是收尾时断开：当作正常结束
            if bodyComplete {
                finish()
                return
            }
            if Self.isTransient(error) {
                let isConnectionLost = (error as? URLError)?.code == .networkConnectionLost
                let isTimedOut = (error as? URLError)?.code == .timedOut
                if isConnectionLost || isTimedOut {
                    proxy.rotateSession()
                    forceFreshConnectionOnNextLaunch = true
                }
                // `-1005 / ENOTCONN` 且已经重试过仍失败：当前节点/直链大概率已异常，直接切 115 新直链
                if isConnectionLost, retryCount >= 1, !isPlaylistChildStream,
                   let key = renewalKey, let failed = requestUpstreamURL ?? upstreamURL,
                   proxy.canRenew(forKey: key), proxy.needsNewAddress(forKey: key, failed: failed, ignoreCooldown: true),
                   renewUpstream(detail, cancelling: nil, resumeAt: headersSent ? (bodyStart + deliveredBody) : nil, ignoreCooldown: true) {
                    return
                }
                if scheduleRetry(detail, cancelling: nil, immediateFirstRetry: !headersSent && isConnectionLost) { return }
            } else {
                proxy.note("\(detail)；这种错误重试没有用")
            }
            // 重试也没用：已经开始传数据了就直接断开，FFmpeg 会带着 Range 自己重新请求
            if headersSent { close() } else { respond(status: 502, text: "Bad Gateway") }
            return
        }
        if isPlaylist {
            sendPlaylist()
        } else if bodyComplete {
            finish()
        } else if chunkingActive, headersSent, let targetEnd = bodyEnd, let chunkEnd = currentChunkActualEnd,
                  bodyStart + deliveredBody == chunkEnd + 1, chunkEnd < targetEnd {
            // 当前分段完整收完且未到文件请求终点：若本地缓冲区还有较多数据等待 mpv 消费，先暂缓下一段，
            // 等 mpv 消费降到水位线后再平滑发起请求，避免暂停或缓存满时挂起多余 115 连接。
            retryCount = 0
            refusalWaits = 0
            retryProgressMark = deliveredBody
            let nextOffset = chunkEnd + 1
            if pending >= Self.resumeBytes {
                deferredChunkOffset = nextOffset
                publishHealth()
            } else {
                relaunch(resumingAt: nextOffset)
            }
        } else if headersSent, !isHead, bodyEnd != nil, !bodyComplete {
            // 上游未报错却提前断开：按断点续传处理，不直接截断给 mpv 的流
            if scheduleRetry("上游提前结束传输（已转发 \(deliveredBody) 字节）", cancelling: nil) { return }
            close()
        } else {
            finish()
        }
    }

    // MARK: 上游出错时重试、续传

    /// 响应内容已经全部交给 mpv
    private var bodyComplete: Bool {
        guard headersSent, !isHead, !isPlaylist, let end = bodyEnd else { return false }
        return bodyStart + deliveredBody > end
    }

    /// 等一会儿再向上游发一次请求。响应头已经发给 mpv 的，从断开的位置接着下；还没发的，原样重发。
    /// 返回 false：不能重试，或者重试的次数用完了，由调用方把错误交给 mpv。
    private func scheduleRetry(_ detail: String, cancelling running: URLSessionDataTask?, immediateFirstRetry: Bool = false) -> Bool {
        // 上次重试之后又传了实质数据，说明中间连上过：重新计数，长时间播放偶尔断一次不会把次数用光
        if deliveredBody > retryProgressMark {
            retryCount = 0
            retryProgressMark = deliveredBody
        }
        var resume: Int64?
        if headersSent {
            // 响应头已经发出去了：只有知道文件范围的普通下载才能接上
            guard !isHead, !isPlaylist, let end = bodyEnd, bodyStart + deliveredBody <= end else {
                proxy.note("\(detail)；这种响应没法续传")
                return false
            }
            resume = bodyStart + deliveredBody
        }
        let delays = proxy.retryDelays
        guard retryCount < delays.count else {
            proxy.note("\(detail)；重试 \(delays.count) 次都没成功")
            return false
        }
        let delay = (immediateFirstRetry && retryCount == 0) ? min(0.05, delays[0]) : delays[retryCount]
        retryCount += 1
        beginRecovery()
        proxy.note("\(detail)；\(delay) 秒后第 \(retryCount) 次重试" + (resume.map { "，从 \($0) 字节接着下" } ?? ""))
        if let running { proxy.detach(running) }
        task = nil
        stopStallTimer()
        if !headersSent {
            // 播放列表只收了一半：丢掉重来
            playlistData = Data()
            isPlaylist = false
        }
        let resumePoint = resume
        let work = DispatchWorkItem { [weak self] in self?.relaunch(resumingAt: resumePoint) }
        retryWork = work
        publishHealth()
        proxy.queue.asyncAfter(deadline: .now() + delay, execute: work)
        return true
    }

    /// 上游拒绝了这个地址（115 回 403）：地址过期就换新地址重发；刚换来的地址也被拒（同一个文件的连接太多、
    /// 请求太密），就停掉同一个视频别的下载，等一会儿再试。响应头已经发给 mpv 的，从断开的位置接着下。
    /// 返回 false：这个视频没有登记换地址的办法，或者换地址、等待重试都用完了，由调用方照常处理。
    private func renewUpstream(_ detail: String, cancelling running: URLSessionDataTask?, resumeAt: Int64?, ignoreCooldown: Bool = false) -> Bool {
        guard let original = originalURL, let failed = requestUpstreamURL ?? upstreamURL, let key = renewalKey, proxy.canRenew(forKey: key) else { return false }
        if headersSent && resumeAt == nil { return false }

        if isPlaylistChildStream {
            let needRefresh = renewCount < 2 && proxy.needsNewPlaylistAddress(forKey: key, originalSegment: original, failed: failed)
            let waits = proxy.refusalDelays
            guard needRefresh || refusalWaits < waits.count else {
                proxy.note("\(detail)；m3u8 分片刷新和等待均未成功")
                return false
            }
            beginRecovery()
            if let running { proxy.detach(running) }
            task = nil
            deferredChunkOffset = nil
            stopStallTimer()
            let tail = resumeAt.map { "后从 \($0) 字节接着下" } ?? "后重发"
            if needRefresh {
                renewCount += 1
                proxy.note("\(detail)，m3u8 分片可能过期，刷新列表\(tail)")
                proxy.renewPlaylistSegment(forKey: key, originalSegment: original, failed: failed,
                                           completion: resumeAfterPlaylistRenewal(at: resumeAt))
            } else {
                let delay = waits[refusalWaits]
                refusalWaits += 1
                proxy.note("\(detail)；新分片仍被拒，\(delay) 秒后再试\(tail)")
                let work = DispatchWorkItem { [weak self] in
                    guard let self, !self.closed else { return }
                    let current = self.proxy.currentUpstream(forKey: key, fallback: original)
                    self.requestUpstreamURL = current
                    self.upstreamURL = current
                    self.baseRequest?.url = current
                    self.relaunch(resumingAt: resumeAt)
                }
                retryWork = work
                publishHealth()
                proxy.queue.asyncAfter(deadline: .now() + delay, execute: work)
            }
            return true
        }

        let renew = renewCount < 2 && proxy.needsNewAddress(forKey: key, failed: failed, ignoreCooldown: ignoreCooldown)
        let waits = proxy.refusalDelays
        guard renew || refusalWaits < waits.count else {
            proxy.note("\(detail)；换地址、等待重试都没成功")
            return false
        }
        beginRecovery()
        if let running { proxy.detach(running) }
        task = nil
        deferredChunkOffset = nil
        stopStallTimer()
        if !headersSent {
            playlistData = Data()
            isPlaylist = false
        }
        // 先把同一个视频别的下载停掉，免得新请求又因为连接太多被拒
        proxy.claimUpstream(for: self)
        let tail = resumeAt.map { "后从 \($0) 字节接着下" } ?? "后重发"
        if renew {
            renewCount += 1
            renewProgressMark = deliveredBody
            proxy.note("\(detail)，地址可能过期了，换新地址\(tail)")
            proxy.renew(forKey: key, failed: failed, completion: resumeAfterRenewal(at: resumeAt))
        } else {
            let delay = waits[refusalWaits]
            refusalWaits += 1
            proxy.note("\(detail)；新地址也被拒，多半是同一个文件的连接太多，\(delay) 秒后再试\(tail)")
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.closed else { return }
                let current = self.proxy.currentUpstream(forKey: key, fallback: original)
                self.requestUpstreamURL = current
                self.upstreamURL = current
                self.baseRequest?.url = current
                self.applyHeaders(self.proxy.currentUpstreamHeaders(forKey: key, fallback: self.requestHeaders))
                self.relaunch(resumingAt: resumeAt)
            }
            retryWork = work
            publishHealth()
            proxy.queue.asyncAfter(deadline: .now() + delay, execute: work)
        }
        return true
    }

    private func resumeAfterPlaylistRenewal(at offset: Int64?, allowSameURL: Bool = false) -> (URL?) -> Void {
        let handler = resumeAfterRenewal(at: offset, allowSameURL: allowSameURL)
        return { freshURL in
            handler(freshURL.map { LocalStreamProxy.RenewedUpstream(url: $0) })
        }
    }

    private func resumeAfterRenewal(at offset: Int64?, allowSameURL: Bool = false) -> (LocalStreamProxy.RenewedUpstream?) -> Void {
        let id = UUID()
        renewalID = id
        publishHealth()
        return { [weak self] fresh in
            // A newer Range can take over while the address API is in flight.
            guard let self, !self.closed, self.renewalID == id else { return }
            self.renewalID = nil
            self.publishHealth()
            if let fresh {
                self.requestUpstreamURL = fresh.url
                self.upstreamURL = fresh.url
                self.baseRequest?.url = fresh.url
                self.applyHeaders(fresh.headers)
            } else if !allowSameURL {
                if self.headersSent { self.close() } else { self.respond(status: 403, text: "Forbidden") }
                return
            }
            self.forceFreshConnectionOnNextLaunch = true
            self.proxy.rotateSession()
            self.relaunch(resumingAt: offset)
        }
    }

    private func relaunch(resumingAt start: Int64?) {
        retryWork = nil
        deferredChunkOffset = nil
        guard !closed, !yielded, var request = baseRequest else { return }
        if forceFreshConnectionOnNextLaunch {
            forceFreshConnectionOnNextLaunch = false
            request.setValue("close", forHTTPHeaderField: "Connection")
        }
        if let url = request.url {
            requestUpstreamURL = url
            upstreamURL = url
        }
        if let start {
            let endBound: Int64?
            if chunkingActive, proxy.chunkSize > 0 {
                let chunkLimit = start + proxy.chunkSize - 1
                endBound = bodyEnd.map { min($0, chunkLimit) } ?? chunkLimit
            } else {
                endBound = bodyEnd
            }
            request.setValue("bytes=\(start)-" + (endBound.map { String($0) } ?? ""), forHTTPHeaderField: "Range")
            resumeFrom = start
        } else if chunkingActive, proxy.chunkSize > 0, let rangeStart = clientRangeStart {
            // 尚未收到响应头即被让出/重试时，沿用首段小块上限快速出首包，避免退回开放式 Range
            let chunkLimit = rangeStart + proxy.effectiveInitialChunkSize - 1
            let endBound = clientRangeEnd.map { min($0, chunkLimit) } ?? chunkLimit
            request.setValue("bytes=\(rangeStart)-\(endBound)", forHTTPHeaderField: "Range")
        }
        // 旧的下载已经没了，积压的数据发完之后别去恢复它
        suspended = false
        proxy.claimUpstream(for: self)
        startUpstreamTask(request)
    }

    private static func parseBytesRange(_ value: String?) -> (start: Int64, end: Int64?)? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        guard !spec.contains(","), let dash = spec.firstIndex(of: "-") else { return nil }
        let startText = String(spec[..<dash]).trimmingCharacters(in: .whitespaces)
        let endText = String(spec[spec.index(after: dash)...]).trimmingCharacters(in: .whitespaces)
        guard let start = Int64(startText), start >= 0 else { return nil }
        if endText.isEmpty { return (start, nil) }
        guard let end = Int64(endText), end >= start else { return nil }
        return (start, end)
    }

    /// 这些错误过一会儿再试多半就好了（对方掐断连接、暂时连不上、超时）
    private static func isTransient(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
             .dnsLookupFailed, .notConnectedToInternet, .secureConnectionFailed:
            return true
        default:
            return false
        }
    }

    /// 上游拒绝这个地址：115 的下载地址过期、或被收回时是 403
    private static func isRefused(status: Int) -> Bool {
        status == 401 || status == 403 || status == 410
    }

    /// `Content-Range: bytes 100-199/1000` 里的 1000
    private static func totalLength(of response: HTTPURLResponse) -> Int64? {
        guard let value = response.value(forHTTPHeaderField: "Content-Range"),
              let total = value.split(separator: "/").last else { return nil }
        return Int64(total.trimmingCharacters(in: .whitespaces))
    }

    private static func isTransient(status: Int) -> Bool {
        status == 500 || status == 502 || status == 503 || status == 504
    }

    /// 解析 `Content-Range: bytes 100-199/1000`
    private static func contentRange(of response: HTTPURLResponse) -> (start: Int64, end: Int64)? {
        guard let value = response.value(forHTTPHeaderField: "Content-Range") else { return nil }
        let parts = value.split(separator: " ")
        guard parts.count == 2, parts[0].lowercased() == "bytes" else { return nil }
        guard let span = parts[1].split(separator: "/", maxSplits: 1).first else { return nil }
        let bounds = span.split(separator: "-")
        guard bounds.count == 2, let start = Int64(bounds[0]), let end = Int64(bounds[1]), end >= start else { return nil }
        return (start, end)
    }

    private func sendPlaylist() {
        let base = responseURL ?? upstreamURL ?? URL(string: "http://127.0.0.1/")!
        if let key = renewalKey, let orig = originalURL {
            playlistKey = key
            proxy.markProfileAsPlaylist(profile, key: key)
            proxy.ensurePlaylistEntry(forKey: key, rootURL: orig, headers: requestHeaders)
        }
        let text = String(decoding: playlistData, as: UTF8.self)
        let rewritten = proxy.rewritePlaylist(text, base: base, profile: profile, streamKey: renewalKey, headers: requestHeaders)
        let body = Data(rewritten.utf8)
        if let orig = originalURL {
            proxy.cachePlaylistResponse(profile: profile, streamKey: renewalKey, originalURL: orig, body: body)
        }
        // 改写后的 m3u8 字节数已与上游原始响应不同，始终返回标准 200 OK（避免透传无 Content-Range 的 206）
        let head = "HTTP/1.1 200 OK\r\n"
            + "Content-Type: application/vnd.apple.mpegurl\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Connection: close\r\n\r\n"
        headersSent = true
        write(Data(head.utf8))
        if !isHead { write(body) }
        finish()
    }

    private func respond(status: Int, text: String) {
        let body = Data(text.utf8)
        let head = "HTTP/1.1 \(status) \(text)\r\nContent-Type: text/plain\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        headersSent = true
        write(Data(head.utf8))
        if !isHead { write(body) }
        finish()
    }

    private func write(_ data: Data) {
        guard !closed, !data.isEmpty else { return }
        let wasBackpressured = suspended || pending >= Self.resumeBytes
        pending += data.count
        let count = data.count
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            let before = self.suspended || self.pending >= Self.resumeBytes
            self.pending -= count
            if error != nil {
                self.close()
                return
            }
            if self.pending < Self.resumeBytes {
                if self.suspended {
                    self.suspended = false
                    self.lastProgressUptime = ProcessInfo.processInfo.systemUptime
                    self.windowStartUptime = self.lastProgressUptime
                    self.windowBytes = 0
                    self.task?.resume()
                } else if let nextOffset = self.deferredChunkOffset, !self.closed, !self.yielded, self.task == nil, self.retryWork == nil {
                    self.deferredChunkOffset = nil
                    self.relaunch(resumingAt: nextOffset)
                }
            }
            let after = self.suspended || self.pending >= Self.resumeBytes
            if after != before { self.publishHealth() }
        })
        if !suspended, pending > Self.pauseBytes, let task {
            suspended = true
            task.suspend()
        }
        let nowBackpressured = suspended || pending >= Self.resumeBytes
        if nowBackpressured != wasBackpressured { publishHealth() }
    }

    private func finish() {
        guard !closed else { return }
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.close()
        })
    }

    private func close() {
        guard !closed else { return }
        closed = true
        connectionReady = false
        renewalID = nil
        deferredChunkOffset = nil
        awaitingResponseHeader = false
        stopStallTimer()
        retryWork?.cancel()
        retryWork = nil
        if let task {
            proxy.detach(task)
            task.cancel()
        }
        task = nil
        publishHealth()
        connection.cancel()
        proxy.closed(self)
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 301, 302, 303, 307, 308: return "Redirect"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 416: return "Range Not Satisfiable"
        default: return "Status"
        }
    }
}
