import Foundation

/// MCP 工具层：JSON-RPC 方法分发 + `tools/list` / `tools/call` 的具体实现。
///
/// 只依赖 Foundation（外加同模块的 `DebugLog`、`DirectLinkCache`、`DirectoryCache`），
/// 不依赖 UIKit / Network，便于在 Linux 上单独编译测试。
enum MCPProtocol {

    /// 上层（HTTP 服务器）把 `handle` 的结果包进 JSON-RPC 2.0 响应
    enum Outcome {
        /// 正常结果（JSON-RPC `result`）
        case result([String: Any])
        /// JSON-RPC 错误（`code` / `message`）
        case error(code: Int, message: String)
        /// 通知（如 `notifications/initialized`），不需要响应体
        case accepted
    }

    /// App 内 MCP 调试服务的开关（与 SettingsView 的 @AppStorage 同名）
    static let mcpEnabledKey = "debug.mcpEnabled"

    /// 登录账号 key（AuthStore 写入；这里只读，不记录完整值）
    static let accountKeyDefaultsKey = "auth.accountKey"

    // MARK: 设置白名单

    static let boolSettingKeys: Set<String> = [
        "player.promptStart", "player.hardware", "player.resume", "player.autoNext",
    ]
    static let vodSegmentValues: [Double] = [1, 2, 4]
    static let autoHideValues: [Int] = [0, 2, 4, 8]
    static let doubleTapValues: [Int] = [5, 10, 15, 30]
    static let dragSpanValues: [Int] = [90, 180, 300]
    static let longPressValues: [String] = ["speed2", "speed3", "none"]

    /// `app_status` 展示、以及 `set_setting` 允许修改的全部设置 key
    static let settingKeys: [String] = [
        "player.promptStart", "player.hardware", "player.resume", "player.autoNext",
        "player.vodSegment", "player.autoHide", "player.doubleTap", "player.dragSpan",
        "player.longPress",
    ]

    // MARK: 版本信息

    static var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "unknown"
    }

    static var buildNumber: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "unknown"
    }

    // MARK: JSON-RPC 方法分发

    static func handle(method: String, params: [String: Any]) -> Outcome {
        switch method {
        case "initialize":
            let requested = (params["protocolVersion"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let version = requested.isEmpty ? "2025-03-26" : requested
            let capabilities: [String: Any] = ["tools": [String: Any]()]
            let result: [String: Any] = [
                "protocolVersion": version,
                "capabilities": capabilities,
                "serverInfo": ["name": "pan115-debug", "version": appVersion],
            ]
            return .result(result)

        case "ping":
            return .result([:])

        case "tools/list":
            let result: [String: Any] = ["tools": toolsList()]
            return .result(result)

        case "tools/call":
            let name = (params["name"] as? String) ?? ""
            let arguments = (params["arguments"] as? [String: Any]) ?? [:]
            let output = callTool(name: name, arguments: arguments)
            let result: [String: Any] = [
                "content": [["type": "text", "text": output.text]],
                "isError": output.isError,
            ]
            return .result(result)

        default:
            if method.hasPrefix("notifications/") { return .accepted }
            return .error(code: -32601, message: "Method not found: \(method)")
        }
    }

    // MARK: tools/list

    static func toolsList() -> [[String: Any]] {
        [
            tool(name: "app_status",
                 description: "只读。返回 App 版本/Build、bundleId、是否已登录（只给账号 key 前 8 位）、系统版本、MCP 调试开关状态、播放器相关设置的当前值，以及诊断缓冲区里的日志 / API 事件 / 任务快照 / 播放器会话条数。不返回 Cookie、完整 UID 或直链。",
                 properties: [String: Any](),
                 required: []),
            tool(name: "get_logs",
                 description: "只读。返回最近的内存诊断日志（按时间倒序取最近 limit 条，时间从旧到新）。category 可选：api / tasks / player / orientation / mcp 等。不含 Cookie、请求体或完整直链。",
                 properties: [
                    "limit": ["type": "integer", "minimum": 1, "maximum": 500, "default": 100,
                              "description": "返回的最大条数（1–500，默认 100）"],
                    "category": ["type": "string",
                                 "description": "只看某个分类（可选），例如 api / tasks / player / orientation / mcp"],
                 ],
                 required: []),
            tool(name: "get_api_events",
                 description: "只读。返回最近调用 115 API 的脱敏事件（方法、host、path、脱敏 query、状态码、响应字节数、耗时、结果 ok/http/cancelled/error、错误文本）。不含 Cookie、请求头、请求体或完整 URL。",
                 properties: [
                    "limit": ["type": "integer", "minimum": 1, "maximum": 200, "default": 50,
                              "description": "返回的最大条数（1–200，默认 50）"],
                 ],
                 required: []),
            tool(name: "get_tasks",
                 description: "只读。返回最近几次任务列表请求（/web/?ac=task_lists）的原始字段快照：每次的 stat、page、条数、该页全部字段名，以及前 50 条任务的原始字段值（用于核对 add_time / finish_time 等 115 返回字段）。URL / link / cookie / token / secret / pass / sign / auth / key 类字段的值已打码；info_hash、hash、name、时间字段保留原样。",
                 properties: [String: Any](),
                 required: []),
            tool(name: "get_player_state",
                 description: "只读。返回最近 5 次播放器 load() 会话：host、起播选项（probesize / maxAnalyzeDuration / vodStartsPromptly / vodSegmentDuration / preferredDecodePath）、每个起播阶段（checkpoint + stage + fraction，带相对耗时 elapsedMs）、播放状态变化、错误信息、结束原因。",
                 properties: [String: Any](),
                 required: []),
            tool(name: "get_orientation_events",
                 description: "只读。返回最近横竖屏控制事件：apply / toggle / request / error / check / retry，detail 里带目标方向和 attempt。",
                 properties: [
                    "limit": ["type": "integer", "minimum": 1, "maximum": 200, "default": 50,
                              "description": "返回的最大条数（1–200，默认 50）"],
                 ],
                 required: []),
            tool(name: "set_setting",
                 description: "写入。修改播放器相关设置（写入 UserDefaults，下一处读取立即生效）。可用 key：player.promptStart / player.hardware / player.resume / player.autoNext（布尔）；player.vodSegment（1 / 2 / 4，数字）；player.autoHide（0 / 2 / 4 / 8，数字）；player.doubleTap（5 / 10 / 15 / 30，数字）；player.dragSpan（90 / 180 / 300，数字）；player.longPress（\"speed2\" / \"speed3\" / \"none\"）。返回 key / old / new。",
                 properties: [
                    "key": ["type": "string",
                            "description": "设置项名称（白名单见工具描述）",
                            "enum": settingKeys],
                    "value": ["description": "新值：布尔 / 数字 / 字符串，按 key 决定；不合法会报错"],
                 ],
                 required: ["key", "value"]),
            tool(name: "clear_cache",
                 description: "写入。清除 115 内存缓存：target = directLink（直链缓存） / directory（目录列表缓存） / all（默认，全部）。只清内存缓存，不删除登录态或任何云端文件。",
                 properties: [
                    "target": ["type": "string", "enum": ["directLink", "directory", "all"], "default": "all",
                               "description": "要清理的缓存：directLink / directory / all（默认 all）"],
                 ],
                 required: []),
            tool(name: "trigger_refresh",
                 description: "写入。让 App 的任务页立即刷新一次（等价于在任务列表下拉刷新）。target 目前只支持 tasks（默认）。",
                 properties: [
                    "target": ["type": "string", "enum": ["tasks"], "default": "tasks",
                               "description": "刷新目标，仅 tasks"],
                 ],
                 required: []),
        ]
    }

    private static func tool(name: String,
                             description: String,
                             properties: [String: Any],
                             required: [String]) -> [String: Any] {
        var schema: [String: Any] = [
            "type": "object",
            "properties": properties,
            "additionalProperties": false,
        ]
        if !required.isEmpty { schema["required"] = required }
        return [
            "name": name,
            "description": description,
            "inputSchema": schema,
        ]
    }

    // MARK: tools/call

    static func callTool(name: String, arguments: [String: Any]) -> (text: String, isError: Bool) {
        switch name {
        case "app_status":
            return (encode(appStatus()), false)
        case "get_logs":
            return getLogs(arguments)
        case "get_api_events":
            return getAPIEvents(arguments)
        case "get_tasks":
            return getTasks()
        case "get_player_state":
            return getPlayerState()
        case "get_orientation_events":
            return getOrientationEvents(arguments)
        case "set_setting":
            return setSetting(arguments)
        case "clear_cache":
            return clearCache(arguments)
        case "trigger_refresh":
            return triggerRefresh(arguments)
        default:
            return fail("未知工具：\(name)。可用工具：app_status, get_logs, get_api_events, get_tasks, get_player_state, get_orientation_events, set_setting, clear_cache, trigger_refresh")
        }
    }

    // MARK: 工具实现 - 只读

    static func appStatus() -> [String: Any] {
        let defaults = UserDefaults.standard
        let info = Bundle.main.infoDictionary ?? [:]
        let accountKey = defaults.string(forKey: accountKeyDefaultsKey) ?? ""

        var settings: [String: Any] = [:]
        for key in settingKeys {
            settings[key] = jsonValue(defaults.object(forKey: key))
        }

        let result: [String: Any] = [
            "appVersion": (info["CFBundleShortVersionString"] as? String) ?? "",
            "build": (info["CFBundleVersion"] as? String) ?? "",
            "bundleId": Bundle.main.bundleIdentifier ?? "",
            "loggedIn": !accountKey.isEmpty,
            // 只给前 8 位，绝不输出完整 UID / Cookie
            "accountKeyPrefix": String(accountKey.prefix(8)),
            "os": ProcessInfo.processInfo.operatingSystemVersionString,
            "mcpEnabled": defaults.bool(forKey: mcpEnabledKey),
            "settings": settings,
            "counts": DebugLog.shared.counts(),
        ]
        return result
    }

    private static func getLogs(_ arguments: [String: Any]) -> (text: String, isError: Bool) {
        let limit = intArgument(arguments["limit"], defaultValue: 100, min: 1, max: 500)
        let category = (arguments["category"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let entries = DebugLog.shared.logEntries(limit: limit, category: (category?.isEmpty ?? true) ? nil : category)
        let list: [[String: Any]] = entries.map {
            ["time": $0.time, "category": $0.category, "message": $0.message]
        }
        let result: [String: Any] = ["count": entries.count, "logs": list]
        return (encode(result), false)
    }

    private static func getAPIEvents(_ arguments: [String: Any]) -> (text: String, isError: Bool) {
        let limit = intArgument(arguments["limit"], defaultValue: 50, min: 1, max: 200)
        let events = DebugLog.shared.apiRecords(limit: limit)
        let list = jsonArray(events)
        let result: [String: Any] = ["count": events.count, "events": list]
        return (encode(result), false)
    }

    private static func getTasks() -> (text: String, isError: Bool) {
        let snapshots = DebugLog.shared.taskSnapshots()
        let list = jsonArray(snapshots)
        let result: [String: Any] = ["count": snapshots.count, "snapshots": list]
        return (encode(result), false)
    }

    private static func getPlayerState() -> (text: String, isError: Bool) {
        let sessions = DebugLog.shared.playerSessions()
        let list = jsonArray(sessions)
        let result: [String: Any] = ["count": sessions.count, "sessions": list]
        return (encode(result), false)
    }

    private static func getOrientationEvents(_ arguments: [String: Any]) -> (text: String, isError: Bool) {
        let limit = intArgument(arguments["limit"], defaultValue: 50, min: 1, max: 200)
        let events = DebugLog.shared.orientationEvents(limit: limit)
        let list = jsonArray(events)
        let result: [String: Any] = ["count": events.count, "events": list]
        return (encode(result), false)
    }

    // MARK: 工具实现 - 写入

    private static func setSetting(_ arguments: [String: Any]) -> (text: String, isError: Bool) {
        guard let key = arguments["key"] as? String, !key.isEmpty else {
            return fail("缺少字符串参数 key。可用 key：\(settingKeys.joined(separator: ", "))")
        }
        guard settingKeys.contains(key) else {
            return fail("不允许修改的设置项：\(key)。可用 key：\(settingKeys.joined(separator: ", "))")
        }
        guard let rawValue = arguments["value"], !(rawValue is NSNull) else {
            return fail("缺少参数 value（\(key)）")
        }

        let defaults = UserDefaults.standard
        let oldValue = jsonValue(defaults.object(forKey: key))

        let newValue: Any
        if boolSettingKeys.contains(key) {
            guard let flag = boolValue(rawValue) else {
                return fail("\(key) 需要布尔值 true / false")
            }
            newValue = flag
        } else if key == "player.vodSegment" {
            guard let number = numberValue(rawValue), vodSegmentValues.contains(number) else {
                return fail("player.vodSegment 只接受数字 1 / 2 / 4")
            }
            newValue = Double(number)
        } else if key == "player.autoHide" {
            guard let integer = integerValue(rawValue), autoHideValues.contains(integer) else {
                return fail("player.autoHide 只接受数字 0 / 2 / 4 / 8")
            }
            newValue = integer
        } else if key == "player.doubleTap" {
            guard let integer = integerValue(rawValue), doubleTapValues.contains(integer) else {
                return fail("player.doubleTap 只接受数字 5 / 10 / 15 / 30")
            }
            newValue = integer
        } else if key == "player.dragSpan" {
            guard let integer = integerValue(rawValue), dragSpanValues.contains(integer) else {
                return fail("player.dragSpan 只接受数字 90 / 180 / 300")
            }
            newValue = integer
        } else if key == "player.longPress" {
            guard let text = rawValue as? String, longPressValues.contains(text) else {
                return fail("player.longPress 只接受字符串 \"speed2\" / \"speed3\" / \"none\"")
            }
            newValue = text
        } else {
            return fail("不允许修改的设置项：\(key)")
        }

        defaults.set(newValue, forKey: key)
        let stored = jsonValue(defaults.object(forKey: key))
        DebugLog.shared.log("mcp", "set_setting \(key)=\(describeValue(stored)) (was \(describeValue(oldValue)))")

        let result: [String: Any] = ["key": key, "old": oldValue, "new": stored]
        return (encode(result), false)
    }

    private static func clearCache(_ arguments: [String: Any]) -> (text: String, isError: Bool) {
        let raw = (arguments["target"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        let target: String
        switch raw {
        case "", "all": target = "all"
        case "directlink", "direct_link", "direct": target = "directLink"
        case "directory", "dir": target = "directory"
        default:
            return fail("target 只接受 \"directLink\" / \"directory\" / \"all\"，收到：\(raw)")
        }

        var cleared: [String] = []
        if target == "all" || target == "directLink" {
            DirectLinkCache.shared.clear()
            cleared.append("directLink")
        }
        if target == "all" || target == "directory" {
            DirectoryCache.shared.removeAll()
            cleared.append("directory")
        }
        DebugLog.shared.log("mcp", "clear_cache target=\(target) cleared=\(cleared.joined(separator: "+"))")
        let result: [String: Any] = ["target": target, "cleared": cleared]
        return (encode(result), false)
    }

    private static func triggerRefresh(_ arguments: [String: Any]) -> (text: String, isError: Bool) {
        let raw = (arguments["target"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        let target = raw.isEmpty ? "tasks" : raw
        guard target == "tasks" else {
            return fail("target 只接受 \"tasks\"，收到：\(raw)")
        }
        // 主线程发通知（TasksView 监听 .debugRefreshTasks 后调用 manualRefresh()）
        // 注意：闭包里只捕获 Sendable 的常量字符串，避免 Swift 6 并发告警
        let name = Notification.Name.debugRefreshTasks.rawValue
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Notification.Name(rawValue: name), object: nil)
        }
        DebugLog.shared.log("mcp", "trigger_refresh target=\(target)")
        let result: [String: Any] = ["posted": target]
        return (encode(result), false)
    }

    // MARK: 参数解析 / 编码工具

    /// `limit` 一类的整数参数：支持数字或数字字符串，越界时夹到 [min, max]
    static func intArgument(_ raw: Any?, defaultValue: Int, min lower: Int, max upper: Int) -> Int {
        let value: Int
        if let integer = integerValue(raw) {
            value = integer
        } else if let number = numberValue(raw) {
            value = Int(number.rounded())
        } else {
            value = defaultValue
        }
        return Swift.max(lower, Swift.min(upper, value))
    }

    /// 严格布尔：只接受真正的布尔（JSON true/false 或原生 Bool），数字 0/1 不算
    static func boolValue(_ raw: Any?) -> Bool? {
        guard let raw, !(raw is NSNull) else { return nil }
        if let number = raw as? NSNumber {
            return DebugLog.isBooleanNumber(number) ? number.boolValue : nil
        }
        if type(of: raw) == Bool.self, let flag = raw as? Bool { return flag }
        return nil
    }

    /// 数字：布尔不算数字；支持 NSNumber / Double / Int
    static func numberValue(_ raw: Any?) -> Double? {
        guard let raw, !(raw is NSNull) else { return nil }
        if let number = raw as? NSNumber {
            if DebugLog.isBooleanNumber(number) { return nil }
            return number.doubleValue
        }
        if let value = raw as? Double { return value }
        if let value = raw as? Int { return Double(value) }
        return nil
    }

    /// 整数：只接受数值上正好是整数的数字（2 或 2.0 可以，2.5 不行）
    static func integerValue(_ raw: Any?) -> Int? {
        if let string = raw as? String {
            // 单元测试或某些客户端可能把数字写成字符串；这里不宽松处理，直接拒绝
            _ = string
            return nil
        }
        guard let number = numberValue(raw), number.isFinite, number == number.rounded() else { return nil }
        return Int(exactly: number)
    }

    /// 把 UserDefaults 读到的值转成 JSON 可序列化的值（没有就是 NSNull）
    static func jsonValue(_ raw: Any?) -> Any {
        guard let raw else { return NSNull() }
        if raw is NSNull { return NSNull() }
        if let text = raw as? String { return text }
        if let number = raw as? NSNumber { return number }
        if let flag = raw as? Bool { return flag }
        if let value = raw as? Double { return value }
        if let value = raw as? Int { return value }
        return String(describing: raw)
    }

    private static func describeValue(_ value: Any) -> String {
        if value is NSNull { return "null" }
        if let text = value as? String { return text }
        if let number = value as? NSNumber {
            if DebugLog.isBooleanNumber(number) { return number.boolValue ? "true" : "false" }
            return number.stringValue
        }
        return String(describing: value)
    }

    private static func jsonArray<T: Encodable>(_ values: [T]) -> [Any] {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(values),
              let object = try? JSONSerialization.jsonObject(with: data),
              let array = object as? [Any] else { return [] }
        return array
    }

    /// 用 JSONSerialization 把字典编码成字符串（prettyPrinted + sortedKeys，便于 agent 阅读与比对）
    static func encode(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{\"error\": \"encode_failed\"}"
        }
        return text
    }

    private static func fail(_ message: String) -> (text: String, isError: Bool) {
        (encode(["error": message]), true)
    }
}
