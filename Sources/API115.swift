import Foundation

struct QRToken: Decodable {
    let uid: String
    let time: Int
    let sign: String
    let qrcode: String
}

/// 115 扫码登录类型（绑定到不同登录设备端，会话互相隔离，避免多端互踢）
enum LoginType: String, CaseIterable, Identifiable {
    case ios
    case ipad
    case android
    case alipaymini
    case wechatmini

    var id: String { rawValue }

    var title: String {
        switch self {
        case .ios: return "iPhone 原生端（推荐）"
        case .ipad: return "iPad 端"
        case .android: return "安卓端"
        case .alipaymini: return "支付宝小程序"
        case .wechatmini: return "微信小程序"
        }
    }

    var note: String {
        switch self {
        case .ios: return "115 生活苹果端，与支付宝 / 微信小程序等其他端互不顶号"
        case .ipad: return "115 生活苹果平板端，独立会话"
        case .android: return "115 生活安卓端，独立会话"
        case .alipaymini: return "支付宝小程序端；与使用同登录类型的其他 App 可能互踢"
        case .wechatmini: return "微信小程序端，独立于 iOS / 支付宝端"
        }
    }

    /// 绑定登录设备的接口分支（与 p115client 的 app 名对应）
    var loginPath: String {
        switch self {
        case .ios, .ipad: return "ios"
        case .android: return "android"
        case .alipaymini: return "alipaymini"
        case .wechatmini: return "wechatmini"
        }
    }

    /// 苹果端登录接口要求的原生客户端 UA；其它端用默认 UA
    var loginUserAgent: String? {
        switch self {
        case .ios: return "UPhone/1.0.0"
        case .ipad: return "UPad/1.0.0"
        default: return nil
        }
    }
}

struct DirectFile: Identifiable, Decodable {
    let id: String
    let name: String
    let isDir: Bool
    let size: Int64
    let pickcode: String
    let icon: String

    static let videoExtensions: Set<String> = [
        "mp4", "mkv", "avi", "mov", "m4v", "ts", "m2ts", "webm", "flv", "wmv",
        "rmvb", "rm", "mpg", "mpeg", "3gp", "m3u8",
    ]

    /// 纯 Swift 快速提取小写扩展名（避免 NSString 桥接开销）
    static func lowercaseExtension(of fileName: String) -> String {
        let trimmed = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let dot = trimmed.lastIndex(of: ".") else { return "" }
        let nameStart: String.Index
        if let slash = trimmed.lastIndex(of: "/") {
            guard dot > slash else { return "" }
            nameStart = trimmed.index(after: slash)
        } else {
            nameStart = trimmed.startIndex
        }
        guard dot > nameStart else { return "" }
        let extStart = trimmed.index(after: dot)
        guard extStart < trimmed.endIndex else { return "" }
        return trimmed[extStart...].lowercased()
    }

    var isVideo: Bool {
        Self.videoExtensions.contains(Self.lowercaseExtension(of: name))
    }
}

struct DirectTask: Identifiable {
    let id: String
    let hash: String
    let name: String
    let percent: Double
    let status: Int
    let size: Int64
    let addTime: Int
    /// 115 返回的完成时间（可能没有，为 0 表示未知）
    let finishTime: Int
}

/// 云下载配额（剩余可用次数等）
struct CloudDownloadQuota: Equatable {
    let remaining: Int
    let total: Int?
    let used: Int?
}

enum API115Error: LocalizedError {
    case message(String)
    case http(Int)
    case data(String)
    case sessionExpired

    var errorDescription: String? {
        switch self {
        case .message(let text), .data(let text): return text
        case .http(let code): return "服务器返回 HTTP \(code)"
        case .sessionExpired: return "登录已失效，请重新扫码登录"
        }
    }
}

/// 已解析直链的短期缓存：同一 pickcode 5 分钟内复用，避免每次点视频都重新跑一遍 RSA/AES。
/// 115 直链本身有时效，过期后（播放失败）缓存也会在 TTL 后失效。
final class DirectLinkCache: @unchecked Sendable {
    static let shared = DirectLinkCache()

    private let lock = NSLock()
    private var entries: [String: (url: URL, at: Date)] = [:]
    private let ttl: TimeInterval = 300

    func get(_ pickcode: String) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[pickcode] else { return nil }
        if Date().timeIntervalSince(entry.at) > ttl {
            entries.removeValue(forKey: pickcode)
            return nil
        }
        return entry.url
    }

    func set(_ pickcode: String, _ url: URL) {
        lock.lock()
        defer { lock.unlock() }
        entries[pickcode] = (url, Date())
    }

    func invalidate(_ pickcode: String) {
        lock.lock()
        defer { lock.unlock() }
        entries.removeValue(forKey: pickcode)
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll()
    }
}

/// 115 直连客户端（无自建服务器）
struct API115 {
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Mobile/15E148 Safari/604.1"
    static let kEC = "HQMOgKF43O7OzaN33hKNAHMAAAAAAAAAjtndz1WuYe1G6hIaHPyBAAEAAAAMfvVI"

    let cookie: String

    init(cookie: String) {
        // 注意：UID 的后缀（如 `_A1_` / `_R2_` / ios 原生会话后缀）是 115 会话标识的一部分，
        // 不能改写，否则整个会话失效（990001）。只有请求体里的 user_id 用数字前缀。
        self.cookie = cookie
    }

    // MARK: - 基础请求

    private func request(_ url: URL,
                         method: String = "GET",
                         body: [UInt8]? = nil,
                         contentType: String = "application/x-www-form-urlencoded",
                         cookie overrideCookie: String? = nil,
                         userAgent: String? = nil) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 30
        let cookieValue = overrideCookie ?? cookie
        if !cookieValue.isEmpty {
            req.setValue(cookieValue, forHTTPHeaderField: "Cookie")
        }
        req.setValue(userAgent ?? API115.userAgent, forHTTPHeaderField: "User-Agent")
        if let scheme = url.scheme, let host = url.host {
            req.setValue("\(scheme)://\(host)", forHTTPHeaderField: "Referer")
        }
        if let body {
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            req.httpBody = Data(body)
        }

        let startedAt = Date()
        let data: Data
        let response: URLResponse
        do {
            let result = try await URLSession.shared.data(for: req)
            data = result.0
            response = result.1
        } catch {
            // 调试记录：只记脱敏后的 host/path/query 与错误描述（不含 cookie / header / body）
            let durationMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
            DebugLog.shared.recordAPI(method: method,
                                      url: url,
                                      status: 0,
                                      bytes: 0,
                                      durationMs: durationMs,
                                      outcome: cancelled ? "cancelled" : "error",
                                      error: error.localizedDescription)
            throw error
        }
        let durationMs = Int(Date().timeIntervalSince(startedAt) * 1000)
        guard let http = response as? HTTPURLResponse else {
            DebugLog.shared.recordAPI(method: method,
                                      url: url,
                                      status: 0,
                                      bytes: data.count,
                                      durationMs: durationMs,
                                      outcome: "error",
                                      error: "没有收到服务器响应")
            throw API115Error.data("没有收到服务器响应")
        }
        DebugLog.shared.recordAPI(method: method,
                                  url: url,
                                  status: http.statusCode,
                                  bytes: data.count,
                                  durationMs: durationMs,
                                  outcome: http.statusCode == 200 ? "ok" : "http",
                                  error: nil)
        return (data, http)
    }

    private func json(_ data: Data) throws -> [String: Any] {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw API115Error.data("返回数据格式异常")
        }
        return obj
    }

    private func checkState(_ obj: [String: Any]) throws -> [String: Any] {
        let failed = (obj["state"] as? Bool) == false || (obj["state"] as? Int) == 0
        if failed {
            // 990001 = 会话失效：交给 AuthStore 统一登出、引导重新扫码
            if (obj["errno"] as? NSNumber)?.intValue == 990001 {
                throw API115Error.sessionExpired
            }
            throw API115Error.message(failureText(obj))
        }
        return obj
    }

    private func failureText(_ obj: [String: Any]) -> String {
        if let text = obj["message"] as? String, !text.isEmpty { return text }
        if let text = obj["msg"] as? String, !text.isEmpty { return text }
        if let text = obj["error_msg"] as? String, !text.isEmpty { return text }
        if let text = obj["error"] as? String, !text.isEmpty { return text }
        let errno = (obj["errno"] as? NSNumber)?.intValue ?? 0
        return errno == 0 ? "115 返回失败" : "115 返回失败（errno \(errno)）"
    }

    // MARK: - 扫码登录

    static func qrToken() async throws -> QRToken {
        var comp = URLComponents(string: "https://qrcodeapi.115.com/api/1.0/web/1.0/token/")!
        comp.query = nil
        let (data, http) = try await API115(cookie: "").request(comp.url!, userAgent: userAgent)
        guard http.statusCode == 200 else { throw API115Error.http(http.statusCode) }
        let obj = try API115(cookie: "").json(data)
        guard let payload = obj["data"] as? [String: Any],
              let uid = payload["uid"] as? String,
              let time = payload["time"] as? Int,
              let sign = payload["sign"] as? String,
              let qrcode = payload["qrcode"] as? String else {
            throw API115Error.data("二维码数据异常")
        }
        return QRToken(uid: uid, time: time, sign: sign, qrcode: qrcode)
    }

    static func qrStatus(_ token: QRToken) async throws -> Int {
        var comp = URLComponents(string: "https://qrcodeapi.115.com/get/status/")!
        comp.queryItems = [
            URLQueryItem(name: "uid", value: token.uid),
            URLQueryItem(name: "time", value: String(token.time)),
            URLQueryItem(name: "sign", value: token.sign),
        ]
        let (data, _) = try await API115(cookie: "").request(comp.url!, userAgent: userAgent)
        let obj = try API115(cookie: "").json(data)
        guard let payload = obj["data"] as? [String: Any] else { return 0 }
        if let status = payload["status"] as? Int { return status }
        if let status = payload["status"] as? String, let value = Int(status) { return value }
        return 0
    }

    static func qrLogin(uid: String, type: LoginType = .ios) async throws -> String {
        // 不同登录端绑定不同设备类型（会话隔离），避免与其他客户端互踢下线；
        // 苹果端登录接口还要求对应的原生客户端 UA（参考 p115client）。
        var comp = URLComponents(string: "https://qrcodeapi.115.com/app/1.0/\(type.loginPath)/1.0/login/qrcode/")!
        comp.query = nil
        let body = Array("account=\(uid)".utf8)
        let (data, http) = try await API115(cookie: "").request(comp.url!,
                                                               method: "POST",
                                                               body: body,
                                                               userAgent: type.loginUserAgent ?? API115.userAgent)
        guard http.statusCode == 200 else { throw API115Error.http(http.statusCode) }
        let obj = try API115(cookie: "").json(data)
        guard let payload = obj["data"] as? [String: Any],
              let cookie = payload["cookie"] as? [String: Any] else {
            let message = (obj["message"] as? String) ?? (obj["msg"] as? String) ?? "登录失败"
            throw API115Error.message(message)
        }
        let ordered = ["UID", "CID", "SEID", "KID"]
        var parts: [String] = []
        for key in ordered {
            if let value = cookie[key] as? String { parts.append("\(key)=\(value)") }
        }
        for (key, value) in cookie where !ordered.contains(key) {
            if let text = value as? String { parts.append("\(key)=\(text)") }
        }
        guard !parts.isEmpty else { throw API115Error.data("没有拿到登录 Cookie") }
        return parts.joined(separator: "; ")
    }

    // MARK: - 目录

    /// 115 的 UID 可能是 `<数字>_<会话标识>` 的形式，请求体里要取纯数字前缀
    var userId: String {
        for part in cookie.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if pair.count == 2, pair[0] == "UID" {
                return pair[1].split(separator: "_").first.map(String.init) ?? pair[1]
            }
        }
        return ""
    }

    func files(cid: String = "0", offset: Int = 0, limit: Int = 100) async throws -> (items: [DirectFile], total: Int) {
        var comp = URLComponents(string: "https://webapi.115.com/files")!
        comp.queryItems = [
            URLQueryItem(name: "aid", value: "1"),
            URLQueryItem(name: "cid", value: cid),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "show_dir", value: "1"),
            URLQueryItem(name: "natsort", value: "1"),
        ]
        let (data, http) = try await request(comp.url!)
        guard http.statusCode == 200 else { throw API115Error.http(http.statusCode) }
        let obj = try checkState(json(data))
        let list = (obj["data"] as? [[String: Any]]) ?? []
        let total = (obj["count"] as? NSNumber)?.intValue ?? list.count
        return (parseFiles(list), total)
    }

    func search(keyword: String, cid: String = "0", offset: Int = 0, limit: Int = 100) async throws -> (items: [DirectFile], total: Int) {
        var comp = URLComponents(string: "https://webapi.115.com/files/search")!
        comp.queryItems = [
            URLQueryItem(name: "aid", value: "1"),
            URLQueryItem(name: "cid", value: cid),
            URLQueryItem(name: "search_value", value: keyword),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        let (data, http) = try await request(comp.url!)
        guard http.statusCode == 200 else { throw API115Error.http(http.statusCode) }
        let obj = try checkState(json(data))
        let list = (obj["data"] as? [[String: Any]]) ?? []
        let total = (obj["count"] as? NSNumber)?.intValue ?? list.count
        return (parseFiles(list), total)
    }

    private func parseFiles(_ list: [[String: Any]]) -> [DirectFile] {
        var items: [DirectFile] = []
        for raw in list {
            let fid = (raw["fid"] as? String) ?? (raw["fid"] as? Int).map(String.init) ?? ""
            let cidValue = (raw["cid"] as? String) ?? (raw["cid"] as? Int).map(String.init) ?? ""
            let id = fid.isEmpty ? cidValue : fid
            let name = (raw["n"] as? String) ?? (raw["name"] as? String) ?? ""
            let sha = (raw["sha"] as? String) ?? ""
            let size = (raw["s"] as? NSNumber)?.int64Value ?? 0
            let pickcode = (raw["pc"] as? String) ?? (raw["pick_code"] as? String) ?? ""
            let icon = (raw["ico"] as? String) ?? ""
            guard !id.isEmpty, !name.isEmpty else { continue }
            items.append(DirectFile(id: id,
                                    name: name,
                                    isDir: sha.isEmpty,
                                    size: size,
                                    pickcode: pickcode,
                                    icon: icon))
        }
        return items
    }

    // MARK: - 离线下载任务

    private func formEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// 云下载剩余次数（`ac=get_quota_info`）。
    ///
    /// 实际返回结构在不同端/时期有两种形态：
    /// - `data` 下直接有 `surplus / count / used`；
    /// - `data` 是数组，或 `data` 内带 `package` 数组，每项是一个配额类型。
    /// 这里统一解析：优先取顶层 `surplus`，否则累加 `package` 各项的剩余次数。
    func cloudDownloadQuota() async throws -> CloudDownloadQuota {
        var comp = URLComponents(string: "https://clouddownload.115.com/web/")!
        comp.queryItems = [URLQueryItem(name: "ac", value: "get_quota_info")]
        let (data, http) = try await request(comp.url!)
        guard http.statusCode == 200 else { throw API115Error.http(http.statusCode) }
        let obj = try checkState(json(data))
        guard let quota = Self.parseCloudDownloadQuota(obj) else {
            let topKeys = obj.keys.sorted().joined(separator: ",")
            var dataKeys = ""
            if let nested = obj["data"] as? [String: Any] {
                dataKeys = nested.keys.sorted().joined(separator: ",")
            } else if let list = obj["data"] as? [[String: Any]] {
                dataKeys = list.first?.keys.sorted().joined(separator: ",") ?? ""
            }
            DebugLog.shared.log("quota", "get_quota_info 解析失败 topKeys=[\(topKeys)] dataKeys=[\(dataKeys)]")
            throw API115Error.data("云下载次数数据格式异常")
        }
        DebugLog.shared.log("quota", "get_quota_info remaining=\(quota.remaining) total=\(quota.total.map(String.init) ?? "-") used=\(quota.used.map(String.init) ?? "-")")
        return quota
    }

    /// 从 `get_quota_info` 的 JSON 中解析剩余云下载次数；解析不出来返回 nil。
    /// 兼容字段：`surplus` / `remain` / `remaining` / `left`，以及可选的 `count` / `total` / `used`。
    static func parseCloudDownloadQuota(_ obj: [String: Any]) -> CloudDownloadQuota? {
        func intValue(_ raw: Any?) -> Int? {
            if let n = raw as? NSNumber { return n.intValue }
            if let text = raw as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if let value = Int(trimmed) { return value }
                if let value = Double(trimmed), value.isFinite { return Int(value) }
            }
            return nil
        }
        func remainingValue(_ dict: [String: Any]) -> Int? {
            for key in ["quota", "surplus", "remain", "remaining", "left"] {
                if let value = intValue(dict[key]) { return max(0, value) }
            }
            return nil
        }
        func totalValue(_ dict: [String: Any]) -> Int? {
            for key in ["count", "total"] {
                if let value = intValue(dict[key]) { return value }
            }
            return nil
        }
        func sum(_ list: [CloudDownloadQuota]) -> CloudDownloadQuota {
            let totals = list.compactMap { $0.total }
            let used = list.compactMap { $0.used }
            return CloudDownloadQuota(remaining: list.reduce(0) { $0 + $1.remaining },
                                      total: totals.isEmpty ? nil : totals.reduce(0, +),
                                      used: used.isEmpty ? nil : used.reduce(0, +))
        }
        func parseContainer(_ dict: [String: Any]) -> CloudDownloadQuota? {
            if let remaining = remainingValue(dict) {
                return CloudDownloadQuota(remaining: remaining,
                                          total: totalValue(dict),
                                          used: intValue(dict["used"]))
            }
            if let packages = dict["package"] as? [[String: Any]] {
                let parsed = packages.compactMap { parseContainer($0) }
                guard !parsed.isEmpty else { return nil }
                return sum(parsed)
            }
            return nil
        }

        if let nested = obj["data"] as? [String: Any], let quota = parseContainer(nested) {
            return quota
        }
        if let list = obj["data"] as? [[String: Any]] {
            let parsed = list.compactMap { parseContainer($0) }
            if !parsed.isEmpty { return sum(parsed) }
        }
        return parseContainer(obj)
    }

    func tasks(page: Int = 1, stat: Int = 12) async throws -> [DirectTask] {
        var comp = URLComponents(string: "https://clouddownload.115.com/web/")!
        comp.queryItems = [
            URLQueryItem(name: "ac", value: "task_lists"),
            URLQueryItem(name: "page", value: String(page)),
            URLQueryItem(name: "page_size", value: "50"),
            URLQueryItem(name: "stat", value: String(stat)),
        ]
        let (data, http) = try await request(comp.url!)
        guard http.statusCode == 200 else { throw API115Error.http(http.statusCode) }
        let obj = try checkState(json(data))

        var list = (obj["data"] as? [[String: Any]]) ?? (obj["tasks"] as? [[String: Any]]) ?? []
        if list.isEmpty, let nested = obj["data"] as? [String: Any] {
            list = (nested["tasks"] as? [[String: Any]]) ?? []
        }
        // 调试记录：按日志页是否打开决定是否做逐条字段快照（容器里轮询时省掉整页字段遍历，
        // 同时保留真机/打开日志页时的完整诊断能力）
        if LogViewerView.isOpen {
            DebugLog.shared.recordTasks(stat: stat, page: page, raw: list)
        } else {
            DebugLog.shared.log("tasks", "stat=\(stat) page=\(page) count=\(list.count)")
        }

        var result: [DirectTask] = []
        for raw in list {
            let hash = (raw["info_hash"] as? String)
                ?? (raw["infoHash"] as? String)
                ?? (raw["hash"] as? String)
                ?? ""
            let name = (raw["name"] as? String) ?? ""
            let percent = (raw["percentDone"] as? NSNumber)?.doubleValue
                ?? (raw["percent"] as? NSNumber)?.doubleValue
                ?? 0
            let status = (raw["status"] as? NSNumber)?.intValue
                ?? (raw["status"] as? String).flatMap(Int.init)
                ?? 0
            let size = (raw["size"] as? NSNumber)?.int64Value ?? 0
            let addTime = Self.parseTimestamp(raw, keys: Self.addTimeKeys)
            var finishTime = 0
            for key in ["finish_time", "finishTime", "end_time", "endTime", "done_time", "doneTime",
                        "complete_time", "completeTime", "completed_at", "completedAt"] {
                if let n = raw[key] as? NSNumber {
                    finishTime = n.intValue
                    break
                }
                if let s = raw[key] as? String, let v = Int(s) {
                    finishTime = v
                    break
                }
            }
            if finishTime > 100_000_000_000 { finishTime /= 1000 } // 毫秒 → 秒
            if finishTime < 1_000_000_000 { finishTime = 0 }       // 没有或不合法
            guard !hash.isEmpty || !name.isEmpty else { continue }
            result.append(DirectTask(id: hash.isEmpty ? name : hash,
                                     hash: hash,
                                     name: name.isEmpty ? hash : name,
                                     percent: min(max(percent, 0), 100),
                                     status: status,
                                     size: size,
                                     addTime: addTime,
                                     finishTime: finishTime))
        }
        return result
    }

    /// 添加时间的候选字段名（按顺序尝试，第一个能解析出合法时间戳的生效）
    private static let addTimeKeys = ["add_time", "addTime", "create_time", "createTime", "created_at", "createdAt"]

    /// 稳健解析时间戳字段为 epoch 秒；解析不出 / 不合法一律返回 0（表示未知）。
    ///
    /// 兼容情况：
    /// - 值是 `NSNumber`（JSON 数字）或数字字符串（如 `"1700000000"`、`"1700000000000"`，可含空白）；
    ///   字符串先按 `Int` 解析，失败再按 `Double` 解析（兼容 `"1700000000.0"` 这类形式）。
    /// - 毫秒（`> 100_000_000_000`）折算成秒。
    /// - 折算后仍 `< 1_000_000_000` 视为未知（0），继续尝试下一个字段名。
    /// - 明显不合理的未来值（超过「当前时间 + 1 天」）直接丢弃为 0，避免列表显示错乱日期；
    ///   这里选择丢弃而不是原样保留，保证界面上不会出现几十年后的“添加于”。
    private static func parseTimestamp(_ raw: [String: Any], keys: [String]) -> Int {
        let maxReasonable = Int(Date().timeIntervalSince1970) + 86_400 // 当前时间 + 1 天
        for key in keys {
            guard let field = raw[key] else { continue }
            var value = 0
            if let number = field as? NSNumber {
                value = number.intValue
            } else if let text = field as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }
                if let intValue = Int(trimmed) {
                    value = intValue
                } else if let doubleValue = Double(trimmed), doubleValue.isFinite, doubleValue < 9_007_199_254_740_992 {
                    value = Int(doubleValue)
                } else {
                    continue
                }
            } else {
                continue
            }
            if value > 100_000_000_000 { value /= 1000 } // 毫秒 → 秒
            if value < 1_000_000_000 { continue }        // 空值或不合法，继续试下一个字段名
            if value > maxReasonable { return 0 }        // 明显不合理的未来值：视为未知
            return value
        }
        return 0
    }

    func taskAction(hash: String, action: String) async throws {
        let map = ["pause": "pause_task",
                   "resume": "resume_task",
                   "restart": "restart_task",
                   "del": "task_del"]
        guard let ac = map[action] else { return }

        var form = "ac=" + ac
        if !hash.isEmpty { form += "&info_hash=" + formEncode(hash) }
        if action == "del" { form += "&del_source=0" }

        let (data, http) = try await request(URL(string: "https://clouddownload.115.com/web/")!,
                                             method: "POST",
                                             body: Array(form.utf8))
        guard http.statusCode == 200 else { throw API115Error.http(http.statusCode) }
        _ = try checkState(json(data))
    }

    @discardableResult
    func addTask(url: String, cid: String) async throws -> String {
        // lixianssp 接口要求：data = base64(rsaEncrypt(json))，并用 115 客户端 UA
        let appVer = "36.2.28"
        let payload: [String: Any] = [
            "ac": "add_task_url",
            "url": url,
            "wp_path_id": cid,
            "app_ver": appVer,
        ]
        guard let payloadData = try? JSONSerialization.data(withJSONObject: payload) else {
            throw API115Error.data("构造请求失败")
        }
        let encrypted = Cipher115.rsaEncrypt(Array(payloadData))
        let body = Array(("data=" + formEncode(encrypted)).utf8)
        let clientUA = "Mozilla/5.0 115disk/\(appVer) 115Browser/\(appVer) 115wangpan_android/\(appVer)"

        let (data, http) = try await request(URL(string: "https://clouddownload.115.com/lixianssp/")!,
                                             method: "POST",
                                             body: body,
                                             userAgent: clientUA)
        guard http.statusCode == 200 else { throw API115Error.http(http.statusCode) }

        var obj: [String: Any]
        do {
            obj = try json(data)
        } catch {
            throw API115Error.data("新建任务响应异常（HTTP \(http.statusCode)，\(data.count) 字节，开头 \(Array(data.prefix(6)).hex)）")
        }

        if let inner = obj["data"] as? String,
           let decrypted = Cipher115.rsaDecrypt(inner),
           let innerObj = try? json(Data(decrypted)) {
            obj = innerObj
            if let nested = obj["data"] as? [String: Any] {
                obj = nested
            }
        }

        _ = try checkState(obj)
        if let message = obj["message"] as? String, !message.isEmpty { return message }
        if let message = obj["msg"] as? String, !message.isEmpty { return message }
        return "已提交下载"
    }

    // MARK: - 文件管理

    private func postForm(_ url: String, _ params: [String: String]) async throws -> [String: Any] {
        let body = params
            .map { "\($0.key)=\(formEncode($0.value))" }
            .joined(separator: "&")
        let (data, http) = try await request(URL(string: url)!,
                                             method: "POST",
                                             body: Array(body.utf8))
        guard http.statusCode == 200 else { throw API115Error.http(http.statusCode) }
        return try checkState(json(data))
    }

    func rename(id: String, name: String) async throws {
        _ = try await postForm("https://webapi.115.com/files/batch_rename",
                               ["files_new_name[\(id)]": name])
    }

    func move(id: String, to cid: String) async throws {
        _ = try await postForm("https://webapi.115.com/files/move",
                               ["fid": id, "pid": cid])
    }

    func delete(id: String) async throws {
        _ = try await postForm("https://webapi.115.com/rb/delete",
                               ["fid": id])
    }

    /// 115 批量接口用 `fid[0]`, `fid[1]`… 形式传多个文件/目录 ID
    private func batchFIDParams(_ ids: [String]) -> [String: String] {
        var params: [String: String] = [:]
        for (index, id) in ids.enumerated() {
            params["fid[\(index)]"] = id
        }
        return params
    }

    func move(ids: [String], to cid: String) async throws {
        guard !ids.isEmpty else { return }
        var params = batchFIDParams(ids)
        params["pid"] = cid
        _ = try await postForm("https://webapi.115.com/files/move", params)
    }

    func copy(ids: [String], to cid: String) async throws {
        guard !ids.isEmpty else { return }
        var params = batchFIDParams(ids)
        params["pid"] = cid
        _ = try await postForm("https://webapi.115.com/files/copy", params)
    }

    func delete(ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        _ = try await postForm("https://webapi.115.com/rb/delete", batchFIDParams(ids))
    }

    func mkdir(name: String, pid: String) async throws {
        _ = try await postForm("https://webapi.115.com/files/add",
                               ["cname": name, "pid": pid])
    }

    // MARK: - 直链

    func downloadURL(pickcode: String, bypassCache: Bool = false) async throws -> URL {
        if !bypassCache, let cached = DirectLinkCache.shared.get(pickcode) { return cached }
        let uid = userId
        guard !uid.isEmpty else { throw API115Error.data("登录态里没有 UID") }

        var payload: [String: Any] = ["pickcode": pickcode]
        if let value = Int(uid) {
            payload["user_id"] = value
        } else {
            payload["user_id"] = uid
        }
        guard let payloadData = try? JSONSerialization.data(withJSONObject: payload) else {
            throw API115Error.data("构造请求失败")
        }
        let base64 = Cipher115.rsaEncrypt(Array(payloadData))
        let encoded = base64.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? base64
        let inner = "data=" + encoded
        let body = Cipher115.encryptBody(inner)

        var comp = URLComponents(string: "https://proapi.115.com/os_windows/2.0/ufile/downurl")!
        comp.queryItems = [URLQueryItem(name: "k_ec", value: API115.kEC)]
        // 直链会绑定解析时的 UA：这里必须和 VLC 播放时发送的 UA 完全一致
        let (data, http) = try await request(comp.url!,
                                             method: "POST",
                                             body: body,
                                             userAgent: API115.userAgent)
        guard http.statusCode == 200 else { throw API115Error.http(http.statusCode) }

        guard let plain = Cipher115.decryptBody(Array(data)) else {
            throw API115Error.data("直链响应解密失败（HTTP \(http.statusCode)，\(data.count) 字节）")
        }
        let obj: [String: Any]
        do {
            obj = try json(Data(plain))
        } catch {
            throw API115Error.data("直链响应格式异常（HTTP \(http.statusCode)，\(plain.count) 字节，开头 \(Array(plain.prefix(6)).hex)）")
        }
        _ = try checkState(obj)

        guard let encrypted = obj["data"] as? String else {
            throw API115Error.data("没有拿到直链数据")
        }
        guard let innerData = Cipher115.rsaDecrypt(encrypted) else {
            throw API115Error.data("直链数据解密失败（\(encrypted.count) 字符）")
        }

        let innerObj: [String: Any]
        do {
            innerObj = try json(Data(innerData))
        } catch {
            throw API115Error.data("直链数据格式异常（\(innerData.count) 字节，开头 \(Array(innerData.prefix(6)).hex)）")
        }
        guard let first = innerObj.values.first as? [String: Any],
              let urlInfo = first["url"] as? [String: Any],
              let urlString = urlInfo["url"] as? String,
              let url = URL(string: urlString) else {
            throw API115Error.data("直链解析失败")
        }
        DirectLinkCache.shared.set(pickcode, url)
        return url
    }
}
