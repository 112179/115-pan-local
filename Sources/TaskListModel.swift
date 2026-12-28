import Foundation

// MARK: - 任务记录抽象
//
// 本文件是纯逻辑（不依赖 SwiftUI / UIKit / 网络），可以被 `Tests/task_logic` 用普通
// Foundation 可执行程序直接编译测试。`DirectTask` 在 TasksView.swift 里补齐 conformance。

protocol TaskRecord {
    /// 合并/去重用的稳定 key（info hash 优先，其次 id，最后退回文件名）
    var taskKey: String { get }
    /// 本地持久化“首次观察到完成”时间用的 key（兼容旧版本记录）
    var taskStoreKey: String { get }
    /// 调用 115 任务操作接口时使用的 hash/id
    var taskActionTarget: String { get }
    var taskName: String { get }
    var taskPercent: Double { get }
    var taskStatus: Int { get }
    var taskFinishTime: Int { get }
}

extension TaskRecord {
    /// 页面认为“已完整”（进度 100% 或服务端给了完成时间）
    var isFinished: Bool { taskPercent >= 100 || taskFinishTime > 0 }
}

// MARK: - 列表状态机
//
// 维护一个“已加载分页窗口” p1...loadedPages：
// - 完整（覆盖窗口全部页都成功）刷新时，以服务端顺序去重后的结果作为权威结果，
//   服务端已经不再返回的旧任务会被移除（任务完成后不会永远残留），hasMore 同步更新；
// - 部分页失败时绝不删除任何行，只做原地状态更新；
// - 轻量轮询只拉第一页：第一页的新任务按服务端顺序放在头部，已加载的旧页（尾部）保留不动；
//   若第一页未满一页，说明服务端总共就这么多，第一页即权威结果。

struct TaskListState<T: TaskRecord> {
    var pageSize: Int
    private(set) var items: [T] = []
    private(set) var loadedPages: Int = 0
    private(set) var hasMore: Bool = false
    /// 上一次第一页里出现过的 key 顺序（用来发现“原来在第一页的任务从第一页消失了”）
    private(set) var page1Keys: [String] = []

    init(pageSize: Int = 50) {
        self.pageSize = max(pageSize, 1)
    }

    static func key(_ task: T) -> String { task.taskKey }

    /// 按 key 去重，保留首次出现的位置（同一 key 重复出现时用后者的值刷新数据）
    static func dedupe(_ list: [T]) -> [T] {
        var result: [T] = []
        result.reserveCapacity(list.count)
        var index: [String: Int] = [:]
        for task in list {
            let k = task.taskKey
            if let i = index[k] {
                result[i] = task
            } else {
                index[k] = result.count
                result.append(task)
            }
        }
        return result
    }

    /// 切换状态/登录态后的第一次加载：第一页即当前窗口
    mutating func applyInitial(page1: [T]) {
        let incoming = Self.dedupe(page1)
        items = incoming
        page1Keys = incoming.map { $0.taskKey }
        loadedPages = 1
        hasMore = page1.count >= pageSize
    }

    /// 清空（切换状态、退出登录）
    mutating func clear() {
        items = []
        page1Keys = []
        loadedPages = 0
        hasMore = false
    }

    enum FirstPageOutcome: Equatable {
        /// 第一页未满，服务端列表已到末尾：第一页即完整列表
        case authoritativeComplete(vanished: [String])
        /// 第一页已满，另有尾部页：第一页区域按服务端顺序替换，尾部保留
        case merged(vanishedFromFirstPage: [String])
    }

    /// 轻量刷新（轮询只拉第一页、手动刷新被降级为第一页时也用）
    @discardableResult
    mutating func applyFirstPage(_ page1: [T]) -> FirstPageOutcome {
        let incoming = Self.dedupe(page1)
        let incomingKeys = Set(incoming.map { $0.taskKey })
        let oldKeys = items.map { $0.taskKey }

        if page1.count < pageSize {
            // 第一页不满一页 → 服务端没有更多数据，第一页就是整个列表
            let vanished = oldKeys.filter { !incomingKeys.contains($0) }
            items = incoming
            page1Keys = incoming.map { $0.taskKey }
            loadedPages = 1
            hasMore = false
            return .authoritativeComplete(vanished: vanished)
        }

        // 第一页已满：第一页覆盖区按服务端顺序重排，旧的尾部（属于更早加载的后续页）保留
        let vanishedFromFirstPage = page1Keys.filter { !incomingKeys.contains($0) }
        let tail = items.filter { !incomingKeys.contains($0.taskKey) }
        items = incoming + tail
        page1Keys = incoming.map { $0.taskKey }
        if loadedPages == 0 { loadedPages = 1 }
        if loadedPages == 1 { hasMore = true }
        return .merged(vanishedFromFirstPage: vanishedFromFirstPage)
    }

    enum WindowOutcome: Equatable {
        /// 覆盖窗口全部页都成功：items 已被服务端顺序的权威结果替换
        case authoritative(vanished: [String])
        /// 有页失败：只做原地更新，不删除任何行，hasMore/loadedPages 不变
        case partialFailure(updatedPages: [Int])
    }

    /// 完整刷新已加载窗口。`pages` 里缺失的页码视为失败。

    /// 部分失败时保留旧窗口：按 key 原地替换已成功页里的任务，不删除、不重排。
    mutating func applyWindowRefresh(requestedPages: Int, pages: [Int: [T]]) -> WindowOutcome {
        let requested = max(requestedPages, 1)
        var allSucceeded = true
        for p in 1...requested where pages[p] == nil { allSucceeded = false; break }

        if allSucceeded {
            var merged: [T] = []
            for p in 1...requested {
                merged.append(contentsOf: pages[p] ?? [])
            }
            let authoritative = Self.dedupe(merged)
            let newKeys = Set(authoritative.map { $0.taskKey })
            let vanished = items.map { $0.taskKey }.filter { !newKeys.contains($0) }
            items = authoritative
            loadedPages = requested
            let lastCount = pages[requested]?.count ?? 0
            hasMore = lastCount >= pageSize
            page1Keys = Self.dedupe(pages[1] ?? []).map { $0.taskKey }
            return .authoritative(vanished: vanished)
        }

        // 部分失败：只把成功页的数据原地更新进现有行
        var updated: [Int] = []
        for p in 1...requested {
            guard let list = pages[p] else { continue }
            updated.append(p)
            for task in list {
                let k = task.taskKey
                if let i = items.firstIndex(where: { $0.taskKey == k }) {
                    items[i] = task
                }
                // 失败页里新出现的任务不插入：窗口边界不确定
            }
        }
        return .partialFailure(updatedPages: updated)
    }

    /// 加载下一页（page == loadedPages + 1）。返回是否接受。
    @discardableResult
    mutating func applyMorePage(page: Int, items newItems: [T]) -> Bool {
        guard loadedPages > 0, page == loadedPages + 1 else { return false }
        if newItems.isEmpty {
            // 空页：服务端确实没有更多了。已经加载的行保持不动。
            hasMore = false
            return true
        }
        let incoming = Self.dedupe(newItems)
        var existingIndex: [String: Int] = [:]
        for (i, t) in items.enumerated() { existingIndex[t.taskKey] = i }
        for task in incoming {
            let k = task.taskKey
            if let i = existingIndex[k] {
                items[i] = task
            } else {
                existingIndex[k] = items.count
                items.append(task)
            }
        }
        loadedPages = page
        hasMore = newItems.count >= pageSize
        return true
    }

    /// 本地删除已成功的任务行（批量删除后立即反馈用）
    mutating func remove(keys: Set<String>) {
        guard !keys.isEmpty else { return }
        items.removeAll { keys.contains($0.taskKey) }
        page1Keys.removeAll { keys.contains($0) }
    }

    /// 达到分页上限等情况下停止“加载更多”
    mutating func setHasMore(_ value: Bool) {
        hasMore = value
    }
}

// MARK: - 筛选
enum TaskFilter {
    static func normalize(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// 使用已规范化的查询串匹配（避免筛选列表时重复 trim/fold）
    static func matches(name: String, normalizedQuery: String) -> Bool {
        if normalizedQuery.isEmpty { return true }
        return normalize(name).contains(normalizedQuery)
    }

    /// 空查询匹配全部；否则按名称包含（忽略大小写/重音/全半角）匹配
    static func matches(name: String, query: String) -> Bool {
        matches(name: name, normalizedQuery: normalize(query))
    }
}

// MARK: - 批量选择（最多 20 条）
struct TaskSelection: Equatable {
    static let limit = 20
    private(set) var keys: [String] = []

    var count: Int { keys.count }
    var isEmpty: Bool { keys.isEmpty }
    var isFull: Bool { keys.count >= Self.limit }

    func contains(_ key: String) -> Bool { keys.contains(key) }

    /// 选中/取消。返回 false 表示因为超过上限被拒绝。
    @discardableResult
    mutating func toggle(_ key: String) -> Bool {
        if let i = keys.firstIndex(of: key) {
            keys.remove(at: i)
            return true
        }
        guard !isFull else { return false }
        keys.append(key)
        return true
    }

    /// 丢弃已经不在当前列表里的 key
    mutating func prune(valid: Set<String>) {
        keys.removeAll { !valid.contains($0) }
    }

    /// 只保留给定 key（部分失败后保留失败项的选择）
    mutating func retain(_ keep: Set<String>) {
        keys.removeAll { !keep.contains($0) }
    }

    mutating func clear() { keys = [] }

    /// 在当前可见顺序里按顺序“全选”，最多到上限
    mutating func selectAll(in keysInOrder: [String]) {
        for k in keysInOrder {
            if isFull { break }
            if !keys.contains(k) { keys.append(k) }
        }
    }
}

// MARK: - 批量操作
enum BatchAction: String, CaseIterable, Equatable {
    case pause, resume, retry, delete

    /// 传给 API115.taskAction 的 action
    var apiAction: String {
        switch self {
        case .pause: return "pause"
        case .resume: return "resume"
        case .retry: return "restart"
        case .delete: return "del"
        }
    }

    var title: String {
        switch self {
        case .pause: return "暂停"
        case .resume: return "继续"
        case .retry: return "重试"
        case .delete: return "删除"
        }
    }
}

struct BatchPlan: Equatable {
    /// 需要顺序发请求的目标（顺序与列表一致）
    let targets: [BatchTarget]
    /// 因为当前列表/状态不适用或已不在列表里而被跳过的 key
    let skipped: [String]

    var isEmpty: Bool { targets.isEmpty }
    var count: Int { targets.count }
}

struct BatchTarget: Equatable {
    let key: String
    let actionTarget: String
    let name: String
}

enum BatchPlanner {
    /// 允许的 action 取决于当前处于哪个列表（stat：12 进行中 / 11 已完成 / 9 失败）
    static func allowedActions(stat: Int) -> [BatchAction] {
        switch stat {
        case 12: return [.pause, .resume, .delete]
        case 11: return [.retry, .delete]
        case 9: return [.retry, .delete]
        default: return [.delete]
        }
    }

    static func isAllowed(_ action: BatchAction, stat: Int) -> Bool {
        allowedActions(stat: stat).contains(action)
    }

    /// 生成批量计划：只处理当前 stat 列表允许的 action，顺序与当前列表一致；
    /// 选中但已不在列表里的 key（或该 action 不适用）进入 skipped，不会发请求。
    static func plan<T: TaskRecord>(action: BatchAction, stat: Int,
                                    items: [T], selectedKeys: Set<String>) -> BatchPlan {
        var targets: [BatchTarget] = []
        var skipped: [String] = []
        var seen = Set<String>()
        let allowed = isAllowed(action, stat: stat)
        for task in items {
            let key = task.taskKey
            guard selectedKeys.contains(key), !seen.contains(key) else { continue }
            seen.insert(key)
            if !allowed {
                skipped.append(key)
                continue
            }
            targets.append(BatchTarget(key: key, actionTarget: task.taskActionTarget, name: task.taskName))
        }
        // 选中了但不在当前列表里的 key 记入 skipped
        for key in selectedKeys where !seen.contains(key) { skipped.append(key) }
        // 硬上限：一次批量最多 20 条，超出的进 skipped（不写 115）
        if targets.count > TaskSelection.limit {
            skipped.append(contentsOf: targets[TaskSelection.limit...].map { $0.key })
            targets = Array(targets.prefix(TaskSelection.limit))
        }
        return BatchPlan(targets: targets, skipped: skipped)
    }
}

/// 批量执行结果汇总
struct BatchOutcome: Equatable {
    var succeeded: [String] = []
    /// key -> 失败原因
    var failed: [(key: String, message: String)] = []
    /// 登录态变化/被取消导致没有发出的请求
    var aborted: [String] = []

    var failedKeys: Set<String> { Set(failed.map { $0.key }) }
    var hasFailures: Bool { !failed.isEmpty || !aborted.isEmpty }

    static func == (lhs: BatchOutcome, rhs: BatchOutcome) -> Bool {
        lhs.succeeded == rhs.succeeded
            && lhs.aborted == rhs.aborted
            && lhs.failed.map { $0.key } == rhs.failed.map { $0.key }
            && lhs.failed.map { $0.message } == rhs.failed.map { $0.message }
    }

    /// 汇总文案：成功 x 个，失败 y 个（附首个失败原因）；不隐藏失败，不做自动重试
    func summary(action: BatchAction) -> String {
        var parts: [String] = []
        if !succeeded.isEmpty {
            parts.append("\(action.title)成功 \(succeeded.count) 个")
        }
        if !failed.isEmpty {
            var text = "\(action.title)失败 \(failed.count) 个"
            if let first = failed.first {
                text += "（\(first.message)）"
            }
            parts.append(text)
        }
        if !aborted.isEmpty {
            parts.append("因登录状态变化已停止 \(aborted.count) 个")
        }
        if parts.isEmpty { return "没有任务被处理" }
        return parts.joined(separator: "，") + "。失败的条目已保留选中。"
    }
}

/// 批量写操作失败时展示的通用原因。
/// 绝不把服务端原始 message 直接显示给用户（可能含链接、路径或其它敏感字段）。
enum BatchFailureReason: String, Equatable {
    case sessionExpired
    case network
    case cancelled
    case serverRejected
    case unknown

    var text: String {
        switch self {
        case .sessionExpired: return "登录已失效"
        case .network: return "网络异常"
        case .cancelled: return "请求被取消"
        case .serverRejected: return "服务端拒绝了该操作"
        case .unknown: return "操作失败"
        }
    }
}

// MARK: - 观察值的账号隔离
//
// “首次观察到完成”的时间只在同一个账号内有意义：换账号后绝不能拿旧账号的观察值
// 给新账号的任务显示时间。旧版本只有一个全局 key（不知道属于谁），只能在升级后
// 第一次启动时迁移一次给当时登录的账号，之后永久不再迁移。

enum ObservedCompletionScope {
    /// 旧版本使用的全局 key
    static let legacyKey = "tasks.completedTimes"
    /// 旧 key 是否已经迁移过
    static let migratedFlagKey = "tasks.completedTimes.migrated"

    /// 64 位 FNV-1a：把账号标识散列成固定长度的存储桶名（不把账号标识原样写进 UserDefaults）
    static func fnv1a(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    /// 每个账号独立的存储 key；未登录（空账号）单独一桶，永远不会读到登录账号的数据
    static func storageKey(account: String) -> String {
        let normalized = account.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.isEmpty { return "tasks.completedTimes.anonymous" }
        return "tasks.completedTimes.acct." + fnv1a(normalized)
    }

    /// 是否允许把旧全局 key 迁移给当前账号：
    /// 只迁移一次、只在当前有登录账号时迁移、且该账号还没有自己的存储时才迁移
    static func shouldMigrateLegacy(account: String, scopedExists: Bool, legacyExists: Bool, alreadyMigrated: Bool) -> Bool {
        let normalized = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }
        guard legacyExists, !alreadyMigrated, !scopedExists else { return false }
        return true
    }
}

// MARK: - 刷新/轮询策略
enum PollPolicy {
    /// 基础轮询间隔（秒）：普通环境 10 秒；容器（Gnoix/LiveContainer）里 dyld 介入和文件访问更重，
    /// 轮询放到 20 秒以减半后台 API/JSON/日志开销（容器检测见 `RuntimeEnvironment`）。
    static let baseInterval: TimeInterval = RuntimeEnvironment.isContainer ? 20 : 10
    /// 连续失败时的最大间隔（秒）
    static let maxInterval: TimeInterval = 60
    /// 自动刷新最多覆盖多少页（防止翻了多少页每 10 秒就打多少个请求）
    static let maxAutoPages = 4
    /// 手动下拉刷新最多覆盖多少页
    static let maxManualPages = 20
    /// 自动“消失怀疑 → 升级为覆盖窗口刷新”的最小间隔（秒）
    static let escalateCooldown: TimeInterval = 10

    /// 连续失败后降频：10 → 20 → 40 → 60（上限），成功一次即回到 10
    static func interval(consecutiveFailures: Int) -> TimeInterval {
        guard consecutiveFailures > 0 else { return baseInterval }
        var value = baseInterval
        var remaining = consecutiveFailures
        while remaining > 0 && value < maxInterval {
            value *= 2
            remaining -= 1
        }
        return min(value, maxInterval)
    }

    /// 本次刷新实际要覆盖的页数
    static func pages(loadedPages: Int, manual: Bool) -> Int {
        let loaded = max(loadedPages, 1)
        return min(loaded, manual ? maxManualPages : maxAutoPages)
    }

    /// 升级刷新（事件驱动，非常规轮询）覆盖整个已加载窗口，但要受页数总上限约束，
    /// 否则权威结果会把窗口外的已加载行误删。
    static func escalationPages(loadedPages: Int) -> Int {
        min(max(loadedPages, 1), maxManualPages)
    }

    static func canEscalate(lastEscalation: TimeInterval?, now: TimeInterval) -> Bool {
        guard let last = lastEscalation else { return true }
        return now - last >= escalateCooldown
    }
}
