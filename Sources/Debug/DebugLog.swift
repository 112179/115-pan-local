import Foundation

extension Notification.Name {
    /// 诊断日志或 API 事件变化（日志查询页监听后刷新）
    static let debugLogDidChange = Notification.Name("pan115.debug.logDidChange")
}

// MARK: - 记录模型（全部 Codable + Sendable，时间统一用 epoch 秒）

/// 一条诊断日志
struct DebugLogEntry: Codable, Sendable {
    let time: Double
    let category: String
    let message: String
}

/// 一次 115 API 请求（只含脱敏后的元数据，绝不含 cookie / header / body / 完整直链）
struct DebugAPIRecord: Codable, Sendable {
    let time: Double
    let method: String
    let host: String
    let path: String
    /// 已脱敏的 query：白名单 key 保留值，其余 key 的值写成 `<redacted>`
    let query: String
    let status: Int
    let bytes: Int
    let durationMs: Int
    /// `ok` / `http` / `cancelled` / `error`
    let outcome: String
    let error: String?
}

/// 任务接口原始字段的一条记录（字段名 → 字符串化后的值；敏感字段已打码）
struct DebugTaskEntry: Codable, Sendable {
    let fields: [String: String]
}

/// 任务接口某一页的原始字段快照
struct DebugTaskSnapshot: Codable, Sendable {
    let time: Double
    let stat: Int
    let page: Int
    let count: Int
    /// 该页所有原始字段名的并集（排序）
    let keys: [String]
    /// 原始前 50 条
    let entries: [DebugTaskEntry]
}

/// 一次横竖屏控制事件
struct DebugOrientationEvent: Codable, Sendable {
    let time: Double
    let action: String
    let detail: String
}

/// 播放器起播阶段（相对 session 开始时间）
struct DebugPlayerStageEvent: Codable, Sendable {
    let time: Double
    let elapsedMs: Int
    let checkpoint: Int
    let stage: String
    let fraction: Double
}

/// 播放器状态变化（相对 session 开始时间）
struct DebugPlayerStateEvent: Codable, Sendable {
    let time: Double
    let elapsedMs: Int
    let state: String
}

/// 一次 `load()` 起的播放诊断会话
struct DebugPlayerSession: Codable, Sendable {
    let id: String
    let startedAt: Double
    let host: String
    let options: [String: String]
    var stages: [DebugPlayerStageEvent]
    var states: [DebugPlayerStateEvent]
    var errors: [String]
    var endedAt: Double?
    var endedReason: String?
}

// MARK: - 线程安全的内存诊断存储

/// 线程安全的内存诊断存储（不做任何持久化；重启即清空）。
///
/// 隐私约束：这里只保存脱敏后的元数据——不保存 Cookie、Keychain 内容、请求头/请求体、
/// 完整直链（URL 只保留 host + path，query 只保留白名单 key 的值，链接类字段一律打码）。
final class DebugLog: @unchecked Sendable {
    static let shared = DebugLog()

    private let lock = NSLock()

    private var logs: [DebugLogEntry] = []
    private var api: [DebugAPIRecord] = []
    private var tasks: [DebugTaskSnapshot] = []
    private var orientations: [DebugOrientationEvent] = []
    private var players: [DebugPlayerSession] = []

    private static let maxLogs = 2000
    private static let maxAPI = 300
    private static let trimSlack = 100
    private static let maxTasks = 6
    private static let maxOrientations = 200
    private static let maxPlayers = 5
    private static let linkRegex = try? NSRegularExpression(pattern: "https?://\\S+")

    private static let maxLogMessageChars = 1000
    private static let maxErrorChars = 200
    private static let maxFieldChars = 200
    private static let maxSnapshotEntries = 50
    private static let maxStageEvents = 200
    private static let maxStateEvents = 200
    private static let maxPlayerErrors = 20
    private static let maxOrientationDetailChars = 300

    /// API query 里允许保留原值的 key（其余 key 的值一律 `<redacted>`）
    private static let queryWhitelist: Set<String> = ["ac", "page", "page_size", "stat", "cid", "offset", "limit"]

    /// 任务原始字段里 key 小写后包含这些片段的，值一律打码（`info_hash` / `hash` / `name` / 时间字段不受影响）
    private static let sensitiveKeyFragments: [String] = ["url", "link", "cookie", "token", "secret", "pass", "sign", "auth", "key"]

    private init() {}

    // MARK: 日志

    func log(_ category: String, _ message: String) {
        let entry = DebugLogEntry(time: Date().timeIntervalSince1970,
                                  category: category,
                                  message: Self.truncate(message, to: Self.maxLogMessageChars))
        lock.lock()
        logs.append(entry)
        if logs.count > Self.maxLogs + Self.trimSlack {
            logs.removeFirst(logs.count - Self.maxLogs)
        }
        lock.unlock()
        Self.postChange()
    }

    // MARK: API 事件

    func recordAPI(method: String,
                   url: URL,
                   status: Int,
                   bytes: Int,
                   durationMs: Int,
                   outcome: String,
                   error: String?) {
        let record = DebugAPIRecord(time: Date().timeIntervalSince1970,
                                    method: method.uppercased(),
                                    host: url.host ?? "",
                                    path: url.path,
                                    query: Self.sanitizedQuery(url),
                                    status: status,
                                    bytes: bytes,
                                    durationMs: max(0, durationMs),
                                    outcome: outcome,
                                    error: error.map {
                                        Self.truncate(Self.redactLinks($0), to: Self.maxErrorChars)
                                    })
        lock.lock()
        api.append(record)
        if api.count > Self.maxAPI + Self.trimSlack {
            api.removeFirst(api.count - Self.maxAPI)
        }
        lock.unlock()
        Self.postChange()
    }

    private static func postChange() {
        // 日志查询页只在打开时监听刷新；没人打开时不必每次 API 请求都派发一次主线程通知
        guard LogViewerView.isOpen else { return }
        // 200ms 合并高频日志（例如连续 API 请求），避免每条日志都唤醒主线程刷新列表
        if pendingChange { return }
        pendingChange = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            pendingChange = false
            NotificationCenter.default.post(name: .debugLogDidChange, object: nil)
        }
    }

    private nonisolated(unsafe) static var pendingChange = false

    /// query 脱敏：只保留白名单 key 的值，其余 key 的值写成 `<redacted>`；不保留完整 URL
    static func sanitizedQuery(_ url: URL) -> String {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems, !items.isEmpty else { return "" }
        return items.map { item -> String in
            if queryWhitelist.contains(item.name), let value = item.value {
                return "\(item.name)=\(value)"
            }
            return "\(item.name)=<redacted>"
        }.joined(separator: "&")
    }

    // MARK: 任务原始字段快照

    func recordTasks(stat: Int, page: Int, raw: [[String: Any]]) {
        let now = Date().timeIntervalSince1970
        var keySet = Set<String>()
        for item in raw {
            for key in item.keys { keySet.insert(key) }
        }
        let keys = keySet.sorted()

        let entries: [DebugTaskEntry] = raw.prefix(Self.maxSnapshotEntries).map { item in
            var fields: [String: String] = [:]
            for key in keys {
                guard let value = item[key] else { continue }
                fields[key] = Self.fieldString(key: key, value: value)
            }
            return DebugTaskEntry(fields: fields)
        }

        let snapshot = DebugTaskSnapshot(time: now,
                                         stat: stat,
                                         page: page,
                                         count: raw.count,
                                         keys: keys,
                                         entries: entries)
        lock.lock()
        tasks.append(snapshot)
        if tasks.count > Self.maxTasks {
            tasks.removeFirst(tasks.count - Self.maxTasks)
        }
        lock.unlock()

        log("tasks", "stat=\(stat) page=\(page) count=\(raw.count) keys=[\(keys.joined(separator: ","))]")
    }

    /// 任务字段值 → 字符串（敏感字段打码，其余截断到 200 字符）
    static func fieldString(key: String, value: Any) -> String {
        let lower = key.lowercased()
        if sensitiveKeyFragments.contains(where: { lower.contains($0) }) { return "<redacted>" }
        return truncate(describe(value), to: maxFieldChars)
    }

    /// 任意 JSON 值 → 可读字符串（NSNumber / String / NSNull / 容器）
    static func describe(_ value: Any) -> String {
        if value is NSNull { return "null" }
        if let text = value as? String { return text }
        if let number = value as? NSNumber {
            if isBooleanNumber(number) { return number.boolValue ? "true" : "false" }
            return number.stringValue
        }
        if let dict = value as? [String: Any] {
            let body = dict.keys.sorted().map { key -> String in
                "\(key): \(describe(dict[key] as Any))"
            }.joined(separator: ", ")
            return "{\(body)}"
        }
        if let array = value as? [Any] {
            return "[" + array.map { describe($0) }.joined(separator: ", ") + "]"
        }
        return String(describing: value)
    }

    /// JSONSerialization 把布尔解析成 NSNumber；用 objCType 区分布尔与数字（"c" 为布尔）
    static func isBooleanNumber(_ number: NSNumber) -> Bool {
        String(cString: number.objCType) == "c"
    }

    // MARK: 横屏事件

    func recordOrientation(_ action: String, _ detail: String) {
        let truncated = Self.truncate(detail, to: Self.maxOrientationDetailChars)
        let event = DebugOrientationEvent(time: Date().timeIntervalSince1970,
                                          action: action,
                                          detail: truncated)
        lock.lock()
        orientations.append(event)
        if orientations.count > Self.maxOrientations {
            orientations.removeFirst(orientations.count - Self.maxOrientations)
        }
        lock.unlock()
        // 同步写入通用诊断日志，使「设置 → 日志查询」直接可见并可一键复制/分享
        log("orientation", "[\(action)] \(truncated)")
    }

    // MARK: 播放器会话

    func beginPlayerSession(id: String, host: String, options: [String: String]) {
        let now = Date().timeIntervalSince1970
        let session = DebugPlayerSession(id: id,
                                         startedAt: now,
                                         host: host,
                                         options: options,
                                         stages: [],
                                         states: [],
                                         errors: [],
                                         endedAt: nil,
                                         endedReason: nil)
        lock.lock()
        players.removeAll { $0.id == id }
        players.append(session)
        if players.count > Self.maxPlayers {
            players.removeFirst(players.count - Self.maxPlayers)
        }
        lock.unlock()

        let optionText = options.keys.sorted().map { "\($0)=\(options[$0] ?? "")" }.joined(separator: " ")
        log("player", "begin session id=\(String(id.prefix(8))) host=\(host) options=[\(optionText)]")
    }

    func recordPlayerStage(id: String, checkpoint: Int, stage: String, fraction: Double) {
        lock.lock()
        defer { lock.unlock() }
        guard let index = players.lastIndex(where: { $0.id == id }) else { return }
        // 去重：连续相同的 checkpoint + stage 只记录第一次
        if let last = players[index].stages.last, last.checkpoint == checkpoint, last.stage == stage { return }
        let now = Date().timeIntervalSince1970
        let event = DebugPlayerStageEvent(time: now,
                                          elapsedMs: Self.elapsedMs(since: players[index].startedAt, now: now),
                                          checkpoint: checkpoint,
                                          stage: stage,
                                          fraction: fraction)
        players[index].stages.append(event)
        if players[index].stages.count > Self.maxStageEvents {
            players[index].stages.removeFirst(players[index].stages.count - Self.maxStageEvents)
        }
    }

    func recordPlayerState(id: String, state: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let index = players.lastIndex(where: { $0.id == id }) else { return }
        // 去重：只在状态变化时记录
        if let last = players[index].states.last, last.state == state { return }
        let now = Date().timeIntervalSince1970
        let event = DebugPlayerStateEvent(time: now,
                                          elapsedMs: Self.elapsedMs(since: players[index].startedAt, now: now),
                                          state: state)
        players[index].states.append(event)
        if players[index].states.count > Self.maxStateEvents {
            players[index].states.removeFirst(players[index].states.count - Self.maxStateEvents)
        }
    }

    func recordPlayerError(id: String, message: String) {
        let safe = Self.truncate(Self.redactLinks(message), to: 300)
        lock.lock()
        if let index = players.lastIndex(where: { $0.id == id }) {
            players[index].errors.append(safe)
            if players[index].errors.count > Self.maxPlayerErrors {
                players[index].errors.removeFirst(players[index].errors.count - Self.maxPlayerErrors)
            }
        }
        lock.unlock()
        log("player", "error id=\(String(id.prefix(8))): \(safe)")
    }

    func endPlayerSession(id: String, reason: String) {
        var summary: String?
        lock.lock()
        if let index = players.lastIndex(where: { $0.id == id }) {
            if players[index].endedAt == nil {
                let now = Date().timeIntervalSince1970
                players[index].endedAt = now
                players[index].endedReason = reason
                summary = "end session id=\(String(id.prefix(8))) reason=\(reason) elapsedMs=\(Self.elapsedMs(since: players[index].startedAt, now: now)) stages=\(players[index].stages.count) states=\(players[index].states.count) errors=\(players[index].errors.count)"
            }
        }
        lock.unlock()
        if let summary { log("player", summary) }
    }

    // MARK: 读取（返回副本）

    func logEntries(limit: Int = 100, category: String? = nil) -> [DebugLogEntry] {
        let clamped = max(1, min(limit, Self.maxLogs))
        lock.lock()
        defer { lock.unlock() }
        var source = logs
        if let category, !category.isEmpty {
            source = source.filter { $0.category == category }
        }
        return Array(source.suffix(clamped))
    }

    func apiRecords(limit: Int = 50) -> [DebugAPIRecord] {
        let clamped = max(1, min(limit, Self.maxAPI))
        lock.lock()
        defer { lock.unlock() }
        return Array(api.suffix(clamped))
    }

    func taskSnapshots() -> [DebugTaskSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return tasks
    }

    func orientationEvents(limit: Int = 50) -> [DebugOrientationEvent] {
        let clamped = max(1, min(limit, Self.maxOrientations))
        lock.lock()
        defer { lock.unlock() }
        return Array(orientations.suffix(clamped))
    }

    func playerSessions() -> [DebugPlayerSession] {
        lock.lock()
        defer { lock.unlock() }
        return players
    }

    func counts() -> [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        return [
            "logs": min(logs.count, Self.maxLogs),
            "apiEvents": min(api.count, Self.maxAPI),
            "taskSnapshots": tasks.count,
            "orientationEvents": orientations.count,
            "playerSessions": players.count,
        ]
    }

    // MARK: 内部工具

    private static func elapsedMs(since startedAt: Double, now: Double) -> Int {
        max(0, Int(((now - startedAt) * 1000).rounded()))
    }

    private static func truncate(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit))
    }

    /// 把文本里的 http(s) 链接整体替换成 `<url>`，避免直链落进诊断数据
    static func redactLinks(_ text: String) -> String {
        guard text.contains("http://") || text.contains("https://") else { return text }
        guard let regex = Self.linkRegex else { return text }
        let range = NSRange(location: 0, length: text.utf16.count)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "<url>")
    }
}
