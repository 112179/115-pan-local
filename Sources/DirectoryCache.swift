import Foundation

// 目录列表的短期内存缓存、分页/竞态状态机与本地排序。
// 本文件只依赖 Foundation + DirectFile（API115.swift），不放任何网络请求，
// 也不保存 Cookie、登录态或直链；所有类型都可以在 Linux 上用 swiftc 做纯逻辑测试。

// MARK: - 账号指纹

/// 账号指纹：只用于给内存缓存做命名空间隔离。
/// 输入是登录 Cookie，输出是不可逆的 FNV-1a 摘要（十六进制）。
/// 缓存、界面与日志里都不会出现 Cookie 原文，也不会出现任何直链。
enum AccountFingerprint {
    static func key(forCookie cookie: String) -> String {
        let trimmed = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let bytes = Array(trimmed.utf8)
        let forward = fnv1a(bytes, seed: 0xcbf2_9ce4_8422_2325)
        let backward = fnv1a(bytes.reversed(), seed: 0x9e37_79b9_7f4a_7c15)
        return String(format: "%016llx%016llx", forward, backward)
    }

    private static func fnv1a<S: Sequence>(_ bytes: S, seed: UInt64) -> UInt64 where S.Element == UInt8 {
        var hash = seed
        var count: UInt64 = 0
        for byte in bytes {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
            count &+= 1
        }
        hash ^= count &* 0x9e37_79b9_7f4a_7c15
        return hash
    }
}

// MARK: - 缓存

struct DirectoryCacheKey: Hashable {
    /// 账号指纹（AccountFingerprint），不是 Cookie
    let account: String
    let cid: String
}

/// 缓存里保存的一页目录数据（第一页）：只有列表项与计数，没有 Cookie / 直链 / URL。
struct CachedDirectoryPage {
    let items: [DirectFile]
    let total: Int
    /// 服务端已取数量（分页游标），与 items.count 可能在去重后有差别
    let serverOffset: Int
}

/// 目录列表短期内存缓存：TTL + LRU 上限 + 按账号/目录隔离。
/// 只缓存「重置加载」的第一页；加载更多的后续页不缓存。
final class DirectoryCache: @unchecked Sendable {
    static let shared = DirectoryCache()

    /// 短期缓存的默认有效期（秒）：90 秒，落在 60–120 秒区间内
    static let defaultTTL: TimeInterval = 90
    /// LRU 上限：最多约 20 个目录
    static let defaultCapacity = 20

    let ttl: TimeInterval
    let capacity: Int

    private struct Entry {
        var items: [DirectFile]
        var total: Int
        var serverOffset: Int
        var fetchedAt: Date
        var lastUsed: Int
    }

    private let lock = NSLock()
    private var entries: [DirectoryCacheKey: Entry] = [:]
    private var useClock = 0
    private(set) var hits = 0
    private(set) var misses = 0

    init(ttl: TimeInterval = DirectoryCache.defaultTTL,
         capacity: Int = DirectoryCache.defaultCapacity) {
        self.ttl = ttl
        self.capacity = max(1, capacity)
    }

    /// 读取缓存。未命中、已过期（超过 TTL）或时钟回拨都当作未命中。
    func get(account: String, cid: String, now: Date = Date()) -> CachedDirectoryPage? {
        guard !account.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        let key = DirectoryCacheKey(account: account, cid: cid)
        guard var entry = entries[key] else {
            misses += 1
            return nil
        }
        let age = now.timeIntervalSince(entry.fetchedAt)
        if age > ttl || age < 0 {
            entries.removeValue(forKey: key)
            misses += 1
            return nil
        }
        useClock += 1
        entry.lastUsed = useClock
        entries[key] = entry
        hits += 1
        return CachedDirectoryPage(items: entry.items, total: entry.total, serverOffset: entry.serverOffset)
    }

    /// 写入缓存（只应写入服务端刚返回、绕过缓存拿到的最新第一页）。
    func store(account: String,
               cid: String,
               items: [DirectFile],
               total: Int,
               serverOffset: Int,
               now: Date = Date()) {
        guard !account.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        purgeExpiredLocked(now: now)
        useClock += 1
        let key = DirectoryCacheKey(account: account, cid: cid)
        entries[key] = Entry(items: items,
                             total: max(total, serverOffset),
                             serverOffset: serverOffset,
                             fetchedAt: now,
                             lastUsed: useClock)
        evictLocked()
    }

    /// 写操作（新建/重命名/移动/删除）成功后：让受影响的目录失效。
    /// cid 列表由调用方给出；移动时同时传入源目录与目标父目录。
    func invalidate(account: String, cids: [String]) {
        guard !account.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        for cid in cids {
            entries.removeValue(forKey: DirectoryCacheKey(account: account, cid: cid))
        }
    }

    /// 不确定影响范围时的保守做法：清掉整个账号的缓存
    func invalidate(account: String) {
        guard !account.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        for key in entries.keys where key.account == account {
            entries.removeValue(forKey: key)
        }
    }

    /// 换账号：只保留当前账号的条目，别的账号不留在内存里
    func retainOnly(account: String) {
        lock.lock()
        defer { lock.unlock() }
        for key in entries.keys where key.account != account {
            entries.removeValue(forKey: key)
        }
    }

    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    /// 调试/测试用：某账号当前缓存的目录 id（按字典序）
    func cachedCids(account: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries.keys.filter { $0.account == account }.map { $0.cid }.sorted()
    }

    private func purgeExpiredLocked(now: Date) {
        entries = entries.filter { key, entry in
            let age = now.timeIntervalSince(entry.fetchedAt)
            return age <= ttl && age >= 0
        }
    }

    private func evictLocked() {
        while entries.count > capacity {
            guard let victim = entries.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key else { break }
            entries.removeValue(forKey: victim)
        }
    }
}

// MARK: - 分页 / 竞态状态机

/// 一页服务端结果
struct DirectoryPageResult {
    let items: [DirectFile]
    let total: Int
}

/// 分页状态 generation 的取值来源：全局单调递增，跨状态实例也不会复用。
/// 这样「清空查询 / 换账号 / 视图重建」后新建的列表状态拿到的 generation
/// 一定大于此前任何在途请求的 generation，旧响应不可能恰好撞上新状态而被误接受。
private enum ListingGenerationClock {
    private static let lock = NSLock()
    // 所有读写都在 lock.withLock 内；@unchecked Sendable 只用于让 Swift 6
    // 接受这个受锁保护的计数器，不改变其线程安全语义。
    private final class Counter: @unchecked Sendable {
        var value: Int = 0
    }
    private static let counter = Counter()

    static func next() -> Int {
        lock.withLock {
            counter.value += 1
            return counter.value
        }
    }
}

/// 一个列表（目录列表或搜索结果）的分页状态。
///
/// 不变量：
/// 1. `serverOffset` 只按「服务端返回的条目数」累加，与本地筛选、去重、排序无关；
///    `hasMore` 只看 `serverOffset < total`，因此筛选/排序不会让分页错位。
/// 2. 每次 reset（下拉刷新 / 换目录 / 换账号 / 写操作后刷新）都会让 `generation` 递增；
///    generation 由全局计数器分配，跨状态实例也不复用，
///    因此任何带着旧 generation 回来的响应都会被 `apply` / `applyCached` 拒绝，不会覆盖新结果。
/// 3. 换账号或换 scope 时立刻清空 items，绝不保留上一个账号/目录的内容。
/// 4. 加载更多必须带上发起请求时的 `requestedOffset`；若期间状态已被别的响应推进
///    （offset 不相等），该响应被丢弃（重复的页不会被重复合并）。
/// 5. 合并时按 file id 去重，同 id 只保留最先出现的条目。
/// 6. 失败路径不在这里改状态：调用方只展示错误文案，已有列表保持不变。
struct DirectoryListingState {
    private(set) var accountKey: String = ""
    /// 列表作用域：目录列表用 cid，搜索用 "search:<scope>:<keyword>"
    private(set) var scope: String = ""
    private(set) var items: [DirectFile] = []
    /// 服务端已取数量（分页游标）
    private(set) var serverOffset: Int = 0
    /// 服务端声明的总数
    private(set) var total: Int = 0
    private(set) var generation: Int = 0
    private(set) var hasLoadedOnce: Bool = false

    var hasMore: Bool {
        hasLoadedOnce && serverOffset < total
    }

    /// 开始一次重置加载，返回新的 generation（调用方把它传给 `apply`）。
    /// 换账号或换 scope 时会立刻清空旧列表。
    mutating func beginReset(accountKey: String, scope: String) -> Int {
        if accountKey != self.accountKey || scope != self.scope {
            items = []
            serverOffset = 0
            total = 0
            hasLoadedOnce = false
        }
        self.accountKey = accountKey
        self.scope = scope
        generation = ListingGenerationClock.next()
        return generation
    }

    /// 应用一页结果。返回 false 表示响应已过期（generation 不匹配 / 分页游标被推进过），
    /// 状态没有任何改变。
    @discardableResult
    mutating func apply(page: DirectoryPageResult,
                        generation: Int,
                        reset: Bool,
                        requestedOffset: Int? = nil) -> Bool {
        guard generation == self.generation else { return false }
        if reset {
            items = Self.merge([], page.items)
            serverOffset = page.items.count
            total = max(page.total, serverOffset)
            hasLoadedOnce = true
            return true
        }
        // 加载更多：必须带发起请求时的服务端游标，且第一页已经落地。
        // 缺游标（调用方漏传）一律拒绝，避免「不知道接着哪一页」时盲目合并。
        guard hasLoadedOnce, let requestedOffset, requestedOffset >= 0 else { return false }
        if requestedOffset != serverOffset { return false }
        if page.items.isEmpty {
            // 服务端没有更多条目：把总数收到已取数量，hasMore 变 false
            items = Self.merge(items, [])
            total = serverOffset
            hasLoadedOnce = true
            return true
        }
        items = Self.merge(items, page.items)
        serverOffset += page.items.count
        total = max(page.total, serverOffset)
        hasLoadedOnce = true
        return true
    }

    /// 应用缓存里的第一页（不缓存后续页）。缓存来自同一账号同一目录，仍然按 id 去重。
    /// 缓存命中的回调也必须带当前 generation 才能落地：否则「先发请求、后命中缓存」的
    /// 旧回调（或已经换账号/换目录的状态）会把新结果覆盖掉。返回 false 表示状态未改动。
    @discardableResult
    mutating func applyCached(_ cached: CachedDirectoryPage, generation: Int) -> Bool {
        guard generation == self.generation else { return false }
        // 未登录（没有账号指纹）或还没有 scope 的状态不接收任何缓存
        guard !accountKey.isEmpty, !scope.isEmpty else { return false }
        items = Self.merge([], cached.items)
        serverOffset = max(cached.serverOffset, 0)
        total = max(cached.total, serverOffset)
        hasLoadedOnce = true
        return true
    }

    private static func merge(_ existing: [DirectFile], _ incoming: [DirectFile]) -> [DirectFile] {
        var seen = Set(existing.map { $0.id })
        var result = existing
        result.reserveCapacity(existing.count + incoming.count)
        for item in incoming where seen.insert(item.id).inserted {
            result.append(item)
        }
        return result
    }
}

// MARK: - 排序

/// 排序方式：全部只作用于「已加载到本地的项目」，不猜 115 的 order 参数，也不会重新请求服务端。
/// 没有时间排序：115 目录接口的修改时间字段没有在本项目里验证过，界面如实说明不支持。
enum FileSortMode: String, CaseIterable, Identifiable {
    case original
    case name
    case sizeAscending
    case sizeDescending

    var id: String { rawValue }

    var label: String {
        switch self {
        case .original: return "原始顺序（115 返回）"
        case .name: return "名称自然排序"
        case .sizeAscending: return "大小：小 → 大"
        case .sizeDescending: return "大小：大 → 小"
        }
    }

    var isSorted: Bool { self != .original }
}

enum FileSorter {
    /// 预计算的自然排序键（Schwartzian transform）：每个条目仅 lowercase 并分段一次，
    /// 避免 O(N log N) 比较过程重复分配 Array(lowercased()) 与 String 切片。
    private struct NaturalSortKey {
        struct Run {
            let start: Int
            let end: Int
            let trimmedStart: Int
            let isDigits: Bool
        }

        let chars: [Character]
        let runs: [Run]

        init(_ text: String) {
            let lowered = Array(text.lowercased())
            self.chars = lowered
            var built: [Run] = []
            var i = 0
            let count = lowered.count
            while i < count {
                if FileSorter.isDigit(lowered[i]) {
                    let start = i
                    var trimmed = i
                    while trimmed < count, lowered[trimmed] == "0" { trimmed += 1 }
                    i = trimmed
                    while i < count, FileSorter.isDigit(lowered[i]) { i += 1 }
                    built.append(Run(start: start, end: i, trimmedStart: trimmed, isDigits: true))
                } else {
                    let start = i
                    i += 1
                    while i < count, !FileSorter.isDigit(lowered[i]) { i += 1 }
                    built.append(Run(start: start, end: i, trimmedStart: start, isDigits: false))
                }
            }
            self.runs = built
        }

        static func compare(_ lhs: NaturalSortKey, _ rhs: NaturalSortKey) -> Int {
            var lr = 0
            var rr = 0
            var li = 0
            var ri = 0
            let lRuns = lhs.runs
            let rRuns = rhs.runs
            let lChars = lhs.chars
            let rChars = rhs.chars

            while lr < lRuns.count && rr < rRuns.count {
                let left = lRuns[lr]
                let right = rRuns[rr]
                if left.isDigits && right.isDigits {
                    let lLen = left.end - left.trimmedStart
                    let rLen = right.end - right.trimmedStart
                    if lLen != rLen { return lLen < rLen ? -1 : 1 }
                    for k in 0..<lLen {
                        let ca = lChars[left.trimmedStart + k]
                        let cb = rChars[right.trimmedStart + k]
                        if ca != cb { return ca < cb ? -1 : 1 }
                    }
                    lr += 1
                    rr += 1
                    li = lr < lRuns.count ? lRuns[lr].start : lChars.count
                    ri = rr < rRuns.count ? rRuns[rr].start : rChars.count
                } else {
                    let ca = lChars[li]
                    let cb = rChars[ri]
                    if ca != cb { return ca < cb ? -1 : 1 }
                    li += 1
                    ri += 1
                    if li == left.end { lr += 1 }
                    if ri == right.end { rr += 1 }
                }
            }
            if lr < lRuns.count { return 1 }
            if rr < rRuns.count { return -1 }
            return 0
        }
    }

    /// 文件夹优先规则（明确且固定）：
    /// - `.original`：完全保持服务端顺序，不做任何重排（包括不把文件夹提前）。
    /// - `.name`：文件夹全部在前（按名称自然排序），文件在后（按名称自然排序）。
    /// - `.sizeAscending` / `.sizeDescending`：文件夹全部在前并保持服务端原始相对顺序
    ///   （115 目录项的 s 字段对文件夹没有可比较的大小），文件按大小排序，
    ///   大小相同再按名称自然排序。
    /// - 所有排序都是稳定的：完全相同的键按服务端原始下标决定先后。
    static func sorted(_ items: [DirectFile], by mode: FileSortMode) -> [DirectFile] {
        guard mode.isSorted, items.count > 1 else { return items }
        switch mode {
        case .original:
            return items
        case .name:
            let keyed = items.enumerated().map { (offset: $0.offset, element: $0.element, key: NaturalSortKey($0.element.name)) }
            return keyed.sorted { lhs, rhs in
                if lhs.element.isDir != rhs.element.isDir { return lhs.element.isDir }
                let cmp = NaturalSortKey.compare(lhs.key, rhs.key)
                if cmp != 0 { return cmp < 0 }
                return lhs.offset < rhs.offset
            }.map { $0.element }
        case .sizeAscending, .sizeDescending:
            let ascending = (mode == .sizeAscending)
            var folders: [DirectFile] = []
            var files: [(offset: Int, element: DirectFile, key: NaturalSortKey)] = []
            files.reserveCapacity(items.count)
            for (offset, element) in items.enumerated() {
                if element.isDir {
                    folders.append(element)
                } else {
                    files.append((offset: offset, element: element, key: NaturalSortKey(element.name)))
                }
            }
            files.sort { lhs, rhs in
                if lhs.element.size != rhs.element.size {
                    return ascending ? lhs.element.size < rhs.element.size : lhs.element.size > rhs.element.size
                }
                let cmp = NaturalSortKey.compare(lhs.key, rhs.key)
                if cmp != 0 { return cmp < 0 }
                return lhs.offset < rhs.offset
            }
            var result: [DirectFile] = []
            result.reserveCapacity(items.count)
            result.append(contentsOf: folders)
            for entry in files { result.append(entry.element) }
            return result
        }
    }

    /// 自然排序比较：数字段按数值比较，其余部分按小写字符比较。
    /// 返回 -1 / 0 / 1。
    static func naturalCompare(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs.lowercased())
        let b = Array(rhs.lowercased())
        var i = 0
        var j = 0
        while i < a.count && j < b.count {
            let ca = a[i]
            let cb = b[j]
            if isDigit(ca) && isDigit(cb) {
                var i2 = i
                while i2 < a.count, isDigit(a[i2]) { i2 += 1 }
                var j2 = j
                while j2 < b.count, isDigit(b[j2]) { j2 += 1 }
                let cmp = compareDigits(a[i..<i2], b[j..<j2])
                if cmp != 0 { return cmp }
                i = i2
                j = j2
            } else {
                if ca != cb { return ca < cb ? -1 : 1 }
                i += 1
                j += 1
            }
        }
        if i < a.count { return 1 }
        if j < b.count { return -1 }
        return 0
    }

    private static func isDigit(_ character: Character) -> Bool {
        character.isASCII && character.isNumber
    }

    private static func compareDigits(_ lhs: ArraySlice<Character>, _ rhs: ArraySlice<Character>) -> Int {
        let l = lhs.drop(while: { $0 == "0" })
        let r = rhs.drop(while: { $0 == "0" })
        if l.count != r.count { return l.count < r.count ? -1 : 1 }
        if l.isEmpty && r.isEmpty { return 0 }
        var li = l.startIndex
        var ri = r.startIndex
        while li < l.endIndex {
            if l[li] != r[ri] { return l[li] < r[ri] ? -1 : 1 }
            li = l.index(after: li)
            ri = r.index(after: ri)
        }
        return 0
    }
}

// MARK: - 界面文案

/// 列表底部的说明文案：明确「只排序/筛选已加载项目」，并如实说明不支持时间排序。
enum DirectoryListNotice {
    /// 没有时间排序的原因（不提供占位按钮）
    static let timeSortUnavailable = "不支持按修改时间排序：115 目录接口的修改时间字段未在本项目验证，因此没有时间排序选项。"

    static func sortScope(mode: FileSortMode, loaded: Int) -> String {
        switch mode {
        case .original:
            return "原始顺序（未排序）"
        case .name:
            return "名称自然排序：仅重排已加载的 \(loaded) 项，不是全盘排序；文件夹优先"
        case .sizeAscending:
            return "大小升序：仅重排已加载的 \(loaded) 项，不是全盘排序；文件夹优先且保持原始顺序"
        case .sizeDescending:
            return "大小降序：仅重排已加载的 \(loaded) 项，不是全盘排序；文件夹优先且保持原始顺序"
        }
    }

    static func summary(mode: FileSortMode,
                        loaded: Int,
                        visible: Int,
                        filtered: Bool,
                        total: Int) -> String {
        let loadedText: String
        if total > loaded {
            loadedText = "已加载 \(loaded) / 共 \(total) 项"
        } else {
            loadedText = "已加载 \(loaded) 项（全部）"
        }
        var parts: [String] = [loadedText]
        if filtered {
            parts.append("筛选后显示 \(visible) 项")
        } else if mode.isSorted && visible != loaded {
            parts.append("当前显示 \(visible) 项")
        }
        parts.append(sortScope(mode: mode, loaded: loaded))
        if mode.isSorted {
            parts.append(timeSortUnavailable)
        }
        return parts.joined(separator: " · ")
    }

    static func searchHeader(mode: FileSortMode, shown: Int, total: Int) -> String {
        let totalText = "服务端共 \(max(total, shown)) 项"
        if mode.isSorted {
            return "搜索结果（显示 \(shown) / \(totalText)，排序仅作用于已加载的 \(shown) 项）"
        }
        return "搜索结果（显示 \(shown) / \(totalText)）"
    }
}
