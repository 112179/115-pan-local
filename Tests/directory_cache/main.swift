import Foundation

// 合成数据测试：不联网、不读凭据、不调用真实 115。
// 编译：见 Tests/directory_cache/run.sh（用 oracle 上的 swiftc 编译 DirectoryCache.swift + 本文件）。

// MARK: - DirectFile 替身（存储字段与 Sources/API115.swift 里的完全一致）

struct DirectFile: Identifiable, Equatable {
    let id: String
    let name: String
    let isDir: Bool
    let size: Int64
    let pickcode: String
    let icon: String
}

// MARK: - 断言

var checks = 0
var failures: [String] = []

func check(_ condition: Bool, _ message: String) {
    checks += 1
    if !condition { failures.append(message) }
}

func equal<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
    checks += 1
    if actual != expected {
        failures.append("\(message): 实际 \(actual) / 期望 \(expected)")
    }
}

func dir(_ id: String, _ name: String, size: Int64 = 0) -> DirectFile {
    DirectFile(id: id, name: name, isDir: true, size: size, pickcode: "", icon: "")
}

func file(_ id: String, _ name: String, size: Int64 = 1) -> DirectFile {
    DirectFile(id: id, name: name, isDir: false, size: size, pickcode: "pc-\(id)", icon: "ico")
}

let t0 = Date(timeIntervalSince1970: 1_800_000_000)

// MARK: 1. 账号指纹

do {
    let cookieA = "UID=12345_R2_abcdef; CID=xyz; SEID=se; KID=kid"
    let cookieB = "UID=67890_R2_zzzzzz; CID=xyz; SEID=se; KID=kid"
    let keyA = AccountFingerprint.key(forCookie: cookieA)
    let keyB = AccountFingerprint.key(forCookie: cookieB)
    equal(AccountFingerprint.key(forCookie: ""), "", "空 Cookie 没有账号指纹")
    equal(AccountFingerprint.key(forCookie: "   "), "", "空白 Cookie 没有账号指纹")
    equal(keyA, AccountFingerprint.key(forCookie: cookieA), "同一 Cookie 指纹稳定")
    check(keyA != keyB, "不同账号指纹必须不同")
    check(keyA.count == 32, "指纹长度 32 位十六进制")
    check(keyA.allSatisfy { $0.isHexDigit }, "指纹只含十六进制字符")
    check(!keyA.contains("12345"), "指纹里不出现 UID 原文")
    check(!keyA.lowercased().contains("uid"), "指纹里不出现 Cookie 字段名")
    check(!keyA.contains(cookieA), "指纹不是 Cookie 原文")
    // 顺序不同必须产生不同指纹（第二个哈希用反向字节）
    check(AccountFingerprint.key(forCookie: "AB") != AccountFingerprint.key(forCookie: "BA"),
          "字节顺序不同指纹不同")
    // 指纹不能出现在缓存键以外的地方：缓存键只用指纹
    let cache = DirectoryCache(ttl: 90, capacity: 20)
    cache.store(account: keyA, cid: "0", items: [file("f1", "a.mp4")], total: 1, serverOffset: 1, now: t0)
    let strings = mirrorStrings(cache)
    check(!strings.contains { $0.contains(cookieA) || $0.contains("12345_R2") || $0.contains("SEID") },
          "缓存内部不得出现 Cookie 片段")
    check(!strings.contains { $0.contains("http://") || $0.contains("https://") },
          "缓存内部不得出现直链/URL")
    check(strings.contains("f1"), "缓存确实保存了文件条目（说明上面的扫描是有效的）")
}

// MARK: 2. 缓存：TTL / LRU / 账号隔离 / 失效

do {
    let accountA = AccountFingerprint.key(forCookie: "UID=1_R2_a")
    let accountB = AccountFingerprint.key(forCookie: "UID=2_R2_b")
    let cache = DirectoryCache(ttl: 90, capacity: 20)

    cache.store(account: accountA, cid: "0",
                items: [dir("d1", "文件夹"), file("f1", "a.mp4", size: 10)],
                total: 1200, serverOffset: 2, now: t0)

    // 同账号同目录命中
    let hit = cache.get(account: accountA, cid: "0", now: t0.addingTimeInterval(89))
    equal(hit?.items.count, 2, "TTL 内命中条目数")
    equal(hit?.total, 1200, "TTL 内命中 total")
    equal(hit?.serverOffset, 2, "TTL 内命中 serverOffset")
    equal(hit?.items.first?.name, "文件夹", "命中的条目内容不变")

    // 90 秒整仍然有效，超过即过期
    check(cache.get(account: accountA, cid: "0", now: t0.addingTimeInterval(90)) != nil, "TTL 边界 90s 仍有效")
    check(cache.get(account: accountA, cid: "0", now: t0.addingTimeInterval(91)) == nil, "超过 TTL 过期")
    equal(cache.count, 0, "过期条目读取后即移除")
    check(cache.get(account: accountA, cid: "0", now: t0.addingTimeInterval(1)) == nil, "已过期条目不会复活")

    // 时钟回拨（now 早于写入时间）当作未命中
    cache.store(account: accountA, cid: "0", items: [file("f1", "a.mp4")], total: 1, serverOffset: 1, now: t0)
    check(cache.get(account: accountA, cid: "0", now: t0.addingTimeInterval(-5)) == nil, "时钟回拨视为未命中")
    // 回拨读取会移除该条目，重新写入后继续做账号隔离检查
    cache.store(account: accountA, cid: "0", items: [file("f1", "a.mp4")], total: 1, serverOffset: 1, now: t0)

    // 默认配置落在要求的区间：60–120 秒、约 20 个目录
    let shared = DirectoryCache()
    check(shared.ttl >= 60 && shared.ttl <= 120, "默认 TTL 在 60–120 秒之间")
    check(shared.capacity == 20, "默认 LRU 上限约 20 个目录")

    // 账号隔离
    check(cache.get(account: accountB, cid: "0", now: t0) == nil, "另一个账号读不到 A 的目录")
    equal(cache.get(account: accountA, cid: "0", now: t0)?.items.count, 1, "A 自己的目录仍然命中")
    check(cache.get(account: accountA, cid: "1", now: t0) == nil, "同账号不同目录不串")
    check(cache.get(account: "", cid: "0", now: t0) == nil, "空账号永远不命中")

    // 空账号不允许写入
    let guardCache = DirectoryCache(ttl: 90, capacity: 20)
    guardCache.store(account: "", cid: "0", items: [file("f1", "a.mp4")], total: 1, serverOffset: 1, now: t0)
    equal(guardCache.count, 0, "空账号写入被忽略")
}

// LRU 淘汰
do {
    let account = AccountFingerprint.key(forCookie: "UID=1_R2_a")
    let cache = DirectoryCache(ttl: 90, capacity: 3)
    cache.store(account: account, cid: "c1", items: [file("1", "1")], total: 1, serverOffset: 1, now: t0)
    cache.store(account: account, cid: "c2", items: [file("2", "2")], total: 1, serverOffset: 1, now: t0)
    cache.store(account: account, cid: "c3", items: [file("3", "3")], total: 1, serverOffset: 1, now: t0)
    equal(cache.count, 3, "容量内保留 3 个目录")
    // 访问 c1，让它变成最近使用；c2 应成为最久未用
    _ = cache.get(account: account, cid: "c1", now: t0.addingTimeInterval(1))
    cache.store(account: account, cid: "c4", items: [file("4", "4")], total: 1, serverOffset: 1, now: t0.addingTimeInterval(2))
    equal(cache.count, 3, "超过容量后仍是 3 个目录")
    equal(cache.cachedCids(account: account), ["c1", "c3", "c4"], "淘汰最久未使用的 c2")
    // 写入 c5 会淘汰最久未用的 c3
    cache.store(account: account, cid: "c5", items: [file("5", "5")], total: 1, serverOffset: 1, now: t0.addingTimeInterval(3))
    equal(cache.cachedCids(account: account), ["c1", "c4", "c5"], "LRU 顺序继续生效")

    // 失效与保留
    cache.invalidate(account: account, cids: ["c1", "不存在"])
    equal(cache.cachedCids(account: account), ["c4", "c5"], "失效指定目录")
    cache.invalidate(account: account)
    equal(cache.count, 0, "失效整个账号")

    let other = AccountFingerprint.key(forCookie: "UID=2_R2_b")
    cache.store(account: account, cid: "0", items: [file("a", "a")], total: 1, serverOffset: 1, now: t0)
    cache.store(account: other, cid: "0", items: [file("b", "b")], total: 1, serverOffset: 1, now: t0)
    cache.retainOnly(account: other)
    equal(cache.cachedCids(account: account), [], "换账号后旧账号条目被清掉")
    equal(cache.cachedCids(account: other), ["0"], "新账号条目保留")
    cache.removeAll()
    equal(cache.count, 0, "removeAll 清空")
}

// 过期清理也发生在写入时
do {
    let account = AccountFingerprint.key(forCookie: "UID=1_R2_a")
    let cache = DirectoryCache(ttl: 90, capacity: 20)
    cache.store(account: account, cid: "old", items: [file("1", "1")], total: 1, serverOffset: 1, now: t0)
    cache.store(account: account, cid: "new", items: [file("2", "2")], total: 1, serverOffset: 1, now: t0.addingTimeInterval(200))
    equal(cache.cachedCids(account: account), ["new"], "写入时清掉已过期条目")
}

// 缓存细节：同 cid 跨账号各自内容、失效互不影响、命中/未命中计数、重写刷新时间戳、容量下限
do {
    let accountA = AccountFingerprint.key(forCookie: "UID=1_R2_a")
    let accountB = AccountFingerprint.key(forCookie: "UID=2_R2_b")
    let cache = DirectoryCache(ttl: 90, capacity: 20)

    cache.store(account: accountA, cid: "0", items: [file("a1", "A 的文件", size: 3)],
                total: 11, serverOffset: 1, now: t0)
    cache.store(account: accountB, cid: "0", items: [file("b1", "B 的文件", size: 4)],
                total: 22, serverOffset: 1, now: t0)
    equal(cache.cachedCids(account: accountA), ["0"], "A 的目录存在")
    equal(cache.cachedCids(account: accountB), ["0"], "B 的同 cid 目录各自存在")
    equal(cache.get(account: accountA, cid: "0", now: t0)?.items.first?.id, "a1", "A 读到自己的内容")
    equal(cache.get(account: accountB, cid: "0", now: t0)?.items.first?.id, "b1", "B 读到自己的内容")
    equal(cache.get(account: accountA, cid: "0", now: t0)?.total, 11, "A 的 total 不串账号")
    equal(cache.get(account: accountB, cid: "0", now: t0)?.total, 22, "B 的 total 不串账号")

    // 只失效 A 的目录，B 的条目必须完好
    cache.invalidate(account: accountA, cids: ["0"])
    check(cache.get(account: accountA, cid: "0", now: t0) == nil, "A 的目录已失效")
    equal(cache.get(account: accountB, cid: "0", now: t0)?.items.first?.id, "b1", "B 的缓存不受 A 的失效影响")
    // 空账号的失效不影响任何条目（未登录不会误清）
    cache.invalidate(account: "", cids: ["0"])
    cache.invalidate(account: "")
    equal(cache.get(account: accountB, cid: "0", now: t0)?.items.first?.id, "b1", "空账号的失效不影响已有条目")

    // 命中/未命中计数
    let counted = DirectoryCache(ttl: 90, capacity: 20)
    equal(counted.hits, 0, "初始命中数为 0")
    equal(counted.misses, 0, "初始未命中数为 0")
    check(counted.get(account: accountA, cid: "0", now: t0) == nil, "空缓存未命中")
    equal(counted.misses, 1, "未命中计数 +1")
    counted.store(account: accountA, cid: "0", items: [file("c1", "c1")], total: 1, serverOffset: 1, now: t0)
    check(counted.get(account: accountA, cid: "0", now: t0) != nil, "写入后命中")
    equal(counted.hits, 1, "命中计数 +1")
    check(counted.get(account: accountB, cid: "0", now: t0) == nil, "别的账号仍然未命中")
    equal(counted.misses, 2, "跨账号未命中计数 +1")

    // 同一个目录重新写入会刷新时间戳，TTL 从最后一次写入算起，且不产生第二个条目
    let refreshed = DirectoryCache(ttl: 90, capacity: 20)
    refreshed.store(account: accountA, cid: "0", items: [file("old", "旧页")], total: 1, serverOffset: 1, now: t0)
    refreshed.store(account: accountA, cid: "0", items: [file("new", "新页")], total: 1, serverOffset: 1,
                    now: t0.addingTimeInterval(80))
    equal(refreshed.count, 1, "同目录重写不会产生第二个条目")
    equal(refreshed.get(account: accountA, cid: "0", now: t0.addingTimeInterval(160))?.items.first?.id, "new",
          "重新写入后 TTL 重新计时（距首次写入 160s 仍命中最新内容）")
    check(refreshed.get(account: accountA, cid: "0", now: t0.addingTimeInterval(171)) == nil,
          "从最后一次写入起超过 90s 才过期")

    // 容量下限：即使传入 0 也至少保留 1 个目录
    let tiny = DirectoryCache(ttl: 90, capacity: 0)
    equal(tiny.capacity, 1, "容量下限为 1")
    tiny.store(account: accountA, cid: "x", items: [file("x", "x")], total: 1, serverOffset: 1, now: t0)
    tiny.store(account: accountA, cid: "y", items: [file("y", "y")], total: 1, serverOffset: 1, now: t0)
    equal(tiny.cachedCids(account: accountA), ["y"], "容量 1 时只保留最近写入的目录")

    // 未登录（没有账号）不保留任何缓存
    cache.retainOnly(account: "")
    equal(cache.count, 0, "retainOnly 空账号清空全部（未登录不保留缓存）")

    // 缓存里仍然只放列表项，不含 Cookie 片段与直链（用新的账号重新写入后再扫一次）
    let leak = DirectoryCache(ttl: 90, capacity: 20)
    leak.store(account: accountB, cid: "0", items: [file("b9", "b9.mp4", size: 9)], total: 1, serverOffset: 1, now: t0)
    let scanned = mirrorStrings(leak)
    check(!scanned.contains { $0.contains("UID=") || $0.contains("SEID") || $0.contains("KID=") },
          "缓存不保存 Cookie 字段")
    check(!scanned.contains { $0.contains("://") }, "缓存不保存任何 URL / 直链")
    equal(leak.get(account: accountB, cid: "0", now: t0)?.items.first?.pickcode, "pc-b9",
          "pickcode 是标识而不是直链，仍可缓存供列表展示")
}

// MARK: 3. 分页状态机：offset / hasMore / 去重 / generation

do {
    var state = DirectoryListingState()
    check(!state.hasMore, "未加载时 hasMore 为 false")

    let page1 = (1...500).map { file("f\($0)", "file\($0).mp4") }
    let gen1 = state.beginReset(accountKey: "acc", scope: "0")
    check(gen1 > 0, "beginReset 分配给第一次加载的 generation 为正数")
    check(state.hasMore == false, "beginReset 后、结果回来前 hasMore 为 false")
    equal(state.apply(page: DirectoryPageResult(items: page1, total: 1200), generation: gen1, reset: true), true,
          "第一页被接受")
    equal(state.items.count, 500, "第一页 500 项")
    equal(state.serverOffset, 500, "serverOffset = 服务端返回数量")
    equal(state.total, 1200, "total 取服务端总数")
    check(state.hasMore, "已加载 500 / 共 1200，可以继续加载")

    // 第二页：混入 10 个重复 id + 490 个新 id
    var page2 = page1.prefix(10).map { $0 }              // 重复
    page2.append(contentsOf: (501...990).map { file("f\($0)", "file\($0).mp4") })
    equal(page2.count, 500, "第二页服务端返回 500 条")
    equal(state.apply(page: DirectoryPageResult(items: page2, total: 1200),
                      generation: gen1, reset: false, requestedOffset: 500), true,
          "offset 匹配时接受第二页")
    equal(state.items.count, 990, "按 id 去重后 990 项")
    equal(state.serverOffset, 1000, "serverOffset 仍按服务端已取数量累加（500+500）")
    equal(state.total, 1200, "total 不变")
    check(state.hasMore, "hasMore 看 serverOffset < total，不受去重影响")

    // 同一个 offset 的重复响应不再合并（例如网络重试/重复点击）
    let dupe = state.apply(page: DirectoryPageResult(items: page2, total: 1200),
                           generation: gen1, reset: false, requestedOffset: 500)
    equal(dupe, false, "offset 已被推进过的响应被丢弃")
    equal(state.items.count, 990, "重复响应不改动列表")
    equal(state.serverOffset, 1000, "重复响应不改动 serverOffset")

    // 下一页从 1000 开始：服务端还有 200 条（total 1200）
    let page3 = (1001...1200).map { file("f\($0)", "file\($0).mp4") }
    equal(state.apply(page: DirectoryPageResult(items: page3, total: 1200),
                      generation: gen1, reset: false, requestedOffset: 1000), true,
          "第三页被接受")
    equal(state.items.count, 1190, "去重后共 1190 项（前两页有 10 个重复 id）")
    equal(state.serverOffset, 1200, "serverOffset 到达 total（按服务端数量累加）")
    check(!state.hasMore, "全部加载后 hasMore 为 false")

    // 空页：即使服务端 total 更大，也认为没有更多
    var emptyState = DirectoryListingState()
    let g = emptyState.beginReset(accountKey: "acc", scope: "0")
    _ = emptyState.apply(page: DirectoryPageResult(items: [file("a", "a")], total: 50), generation: g, reset: true)
    check(emptyState.hasMore, "先构造 hasMore = true")
    equal(emptyState.apply(page: DirectoryPageResult(items: [], total: 50), generation: g, reset: false, requestedOffset: 1), true,
          "空页被接受")
    check(!emptyState.hasMore, "服务端返回空页后不再加载更多")
    equal(emptyState.total, 1, "空页把 total 收到已取数量")
    equal(emptyState.items.count, 1, "空页不清空已有项目")

    // 服务端 total 缺失（0）：只有已取数量
    var noTotal = DirectoryListingState()
    let g0 = noTotal.beginReset(accountKey: "acc", scope: "0")
    _ = noTotal.apply(page: DirectoryPageResult(items: [file("a", "a")], total: 0), generation: g0, reset: true)
    equal(noTotal.total, 1, "total 缺失时用已取数量兜底")
    check(!noTotal.hasMore, "没有 total 时不继续加载")
}

// generation：旧响应永远不能覆盖新结果
do {
    var state = DirectoryListingState()
    let gen1 = state.beginReset(accountKey: "acc", scope: "0")
    _ = state.apply(page: DirectoryPageResult(items: (1...10).map { file("a\($0)", "a\($0)") }, total: 100),
                    generation: gen1, reset: true)

    // 用户又下拉刷新了一次
    let gen2 = state.beginReset(accountKey: "acc", scope: "0")
    check(gen2 > gen1, "刷新递增 generation")
    equal(state.items.count, 10, "同账号同目录刷新时先保留旧列表（新结果回来前不闪空）")

    // 旧请求（gen1）晚到：必须被丢弃
    let staleReset = state.apply(page: DirectoryPageResult(items: [file("old", "旧结果")], total: 1),
                                 generation: gen1, reset: true)
    equal(staleReset, false, "旧 reset 响应被丢弃")
    equal(state.items.count, 10, "旧 reset 响应不改动列表")
    let staleMore = state.apply(page: DirectoryPageResult(items: [file("old2", "旧分页")], total: 100),
                                generation: gen1, reset: false, requestedOffset: 10)
    equal(staleMore, false, "旧 load-more 响应被丢弃")
    equal(state.items.count, 10, "旧 load-more 不改动列表")
    equal(state.serverOffset, 10, "旧响应不改动 serverOffset")

    // 新请求（gen2）回来：生效
    let newItems = (1...20).map { file("n\($0)", "new\($0)") }
    equal(state.apply(page: DirectoryPageResult(items: newItems, total: 40), generation: gen2, reset: true), true,
          "新 refresh 结果生效")
    equal(state.items.count, 20, "新结果替换旧结果")
    equal(state.serverOffset, 20, "新的 serverOffset")

    // 换目录 / 换账号：立刻清空，绝不带上一个 scope 的内容
    let gen3 = state.beginReset(accountKey: "acc", scope: "999")
    equal(state.items.count, 0, "换目录立刻清空列表")
    check(!state.hasMore, "换目录后 hasMore 为 false")
    check(!state.hasLoadedOnce, "换目录后 hasLoadedOnce 为 false")
    equal(state.apply(page: DirectoryPageResult(items: newItems, total: 40), generation: gen2, reset: true), false,
          "上一个目录（旧 generation）的响应被丢弃")

    let gen4 = state.beginReset(accountKey: "other-account", scope: "999")
    check(gen4 > gen3, "换账号同样递增 generation")
    let oldAccountItems = state.items
    equal(oldAccountItems.count, 0, "换账号立刻清空列表（绝不展示上一个账号的文件）")
    equal(state.accountKey, "other-account", "账号切换已记录")
    equal(state.apply(page: DirectoryPageResult(items: newItems, total: 40), generation: gen3, reset: true), false,
          "上一个账号的响应被丢弃")
}

// 本地筛选/排序不影响分页游标：hasMore 只由服务端数量决定
do {
    var state = DirectoryListingState()
    let gen = state.beginReset(accountKey: "acc", scope: "0")
    // 500 条里只有 3 个视频、10 个文件夹
    var page: [DirectFile] = (1...10).map { dir("d\($0)", "文件夹\($0)") }
    page.append(contentsOf: (1...3).map { file("v\($0)", "v\($0).mp4") })
    page.append(contentsOf: (1...487).map { file("x\($0)", "x\($0).txt") })
    _ = state.apply(page: DirectoryPageResult(items: page, total: 900), generation: gen, reset: true)

    let videoOnly = state.items.filter { $0.name.hasSuffix(".mp4") }
    let folderOnly = state.items.filter { $0.isDir }
    let sorted = FileSorter.sorted(page, by: .name)
    equal(videoOnly.count, 3, "只看视频时本地剩 3 项")
    equal(folderOnly.count, 10, "只看文件夹时本地剩 10 项")
    equal(sorted.count, 500, "排序不丢条目")
    equal(state.serverOffset, 500, "本地筛选/排序不改动 serverOffset")
    equal(state.total, 900, "本地筛选/排序不改动 total")
    check(state.hasMore, "本地只剩 3 个视频，但服务端还有更多 → 仍然可以加载更多")
}

// 缓存恢复：不缓存后续页
do {
    let cached = CachedDirectoryPage(items: [dir("d1", "文件夹"), file("f1", "a.mp4"), file("f1", "重复")],
                                     total: 1200,
                                     serverOffset: 3)
    var state = DirectoryListingState()
    let cachedGen = state.beginReset(accountKey: "acc", scope: "0")
    equal(state.applyCached(cached, generation: cachedGen), true, "带当前 generation 的缓存命中被接受")
    equal(state.items.count, 2, "缓存恢复时也按 id 去重")
    equal(state.serverOffset, 3, "缓存恢复的 serverOffset 用缓存里的服务端游标")
    equal(state.total, 1200, "缓存恢复的 total")
    check(state.hasMore, "从缓存恢复后仍能继续加载更多")
}

// 缓存命中同样受 generation 保护：不能让「早发出、晚命中」的缓存回调覆盖更新的结果
do {
    let cached = CachedDirectoryPage(items: [file("stale", "缓存旧页")], total: 40, serverOffset: 1)
    var state = DirectoryListingState()
    let gen1 = state.beginReset(accountKey: "acc", scope: "0")
    _ = state.apply(page: DirectoryPageResult(items: (1...20).map { file("n\($0)", "new\($0)") }, total: 40),
                    generation: gen1, reset: true)

    // 用户下拉刷新（绕过缓存）之后，之前那次「缓存命中」的回调才姗姗来迟
    let gen2 = state.beginReset(accountKey: "acc", scope: "0")
    equal(state.applyCached(cached, generation: gen1), false, "旧 generation 的缓存命中被丢弃")
    equal(state.items.count, 20, "旧缓存命中不改动列表")
    equal(state.serverOffset, 20, "旧缓存命中不改动游标")

    // 当前 generation 的缓存命中可以落地
    equal(state.applyCached(cached, generation: gen2), true, "当前 generation 的缓存命中被接受")
    equal(state.items.count, 1, "新缓存页替换列表")
    equal(state.serverOffset, 1, "新缓存页的游标")
    equal(state.total, 40, "新缓存页保留服务端总数")
    check(state.hasMore, "缓存页之后仍可继续加载")

    // 没有任何账号 / scope 的空白状态不接受缓存（未登录不展示缓存内容）
    var blank = DirectoryListingState()
    equal(blank.applyCached(cached, generation: blank.generation), false, "空白状态不接受缓存")
    equal(blank.items.count, 0, "空白状态保持为空")
    check(!blank.hasMore, "空白状态不接受缓存后没有 hasMore")
}

// 加载更多的守卫：缺游标 / 负游标 / 第一页还没落地时一律拒绝，状态不变
do {
    var state = DirectoryListingState()
    let gen = state.beginReset(accountKey: "acc", scope: "0")
    equal(state.apply(page: DirectoryPageResult(items: [file("x", "x")], total: 100),
                      generation: gen, reset: false, requestedOffset: 0), false,
          "第一页未落地时的 load-more 被拒绝")
    check(!state.hasMore, "被拒绝后 hasMore 仍为 false")

    _ = state.apply(page: DirectoryPageResult(items: (1...10).map { file("p\($0)", "p\($0)") }, total: 100),
                    generation: gen, reset: true)
    equal(state.apply(page: DirectoryPageResult(items: [file("y", "y")], total: 100),
                      generation: gen, reset: false), false,
          "漏传游标的 load-more 被拒绝")
    equal(state.apply(page: DirectoryPageResult(items: [file("y", "y")], total: 100),
                      generation: gen, reset: false, requestedOffset: -1), false,
          "负游标的 load-more 被拒绝")
    equal(state.items.count, 10, "被拒绝的 load-more 不改动列表")
    equal(state.serverOffset, 10, "被拒绝的 load-more 不改动游标")
    check(state.hasMore, "合法游标仍可继续加载")
    equal(state.apply(page: DirectoryPageResult(items: (11...20).map { file("p\($0)", "p\($0)") }, total: 100),
                      generation: gen, reset: false, requestedOffset: 10), true,
          "带正确游标的 load-more 被接受")
    equal(state.serverOffset, 20, "接受后游标推进到 20")
    equal(state.items.count, 20, "接受后列表 20 项")
}

// generation 跨状态实例不复用：清空查询 / 换账号后新建的状态不能被旧响应命中
do {
    var old = DirectoryListingState()
    let oldGen = old.beginReset(accountKey: "acc", scope: "search:0:kw")
    _ = old.apply(page: DirectoryPageResult(items: (1...5).map { file("o\($0)", "old\($0)") }, total: 50),
                  generation: oldGen, reset: true)

    // 清空搜索框：视图直接丢掉旧状态（新建一个 DirectoryListingState）
    var fresh = DirectoryListingState()
    let freshGen = fresh.beginReset(accountKey: "acc", scope: "search:0:kw")
    check(freshGen > oldGen, "新状态的 generation 严格大于旧状态（不复用）")
    equal(fresh.apply(page: DirectoryPageResult(items: [file("late", "迟到的旧搜索")], total: 1),
                      generation: oldGen, reset: true), false,
          "旧状态的在途响应不能落到新状态（同名搜索也不会撞 generation）")
    equal(fresh.items.count, 0, "新状态仍是空的")
    equal(fresh.apply(page: DirectoryPageResult(items: (1...3).map { file("n\($0)", "new\($0)") }, total: 3),
                      generation: freshGen, reset: true), true,
          "新状态自己的响应正常落地")
    equal(fresh.items.count, 3, "新状态 3 项")

    // 换账号后同样成立
    var other = DirectoryListingState()
    let otherGen = other.beginReset(accountKey: "acc2", scope: "0")
    check(otherGen > freshGen, "换账号新建的状态 generation 继续递增")
    equal(other.apply(page: DirectoryPageResult(items: [file("late2", "旧账号")], total: 1),
                      generation: freshGen, reset: true), false,
          "上一个账号的响应不能落到换账号后的新状态")
    equal(other.items.count, 0, "换账号后的新状态仍为空")
    equal(other.applyCached(CachedDirectoryPage(items: [file("c", "缓存")], total: 1, serverOffset: 1),
                            generation: freshGen), false,
          "另一个状态的缓存命中同样被拒绝")
}


// MARK: 3b. 搜索：scope（当前目录/全盘）+ 关键词 + 分页

do {
    var state = DirectoryListingState()
    let keyword = "abc"
    let gen1 = state.beginReset(accountKey: "acc", scope: "search:0:\(keyword)")
    let page1 = (1...20).map { file("s\($0)", "s\($0).mp4") }
    equal(state.apply(page: DirectoryPageResult(items: page1, total: 300), generation: gen1, reset: true), true,
          "搜索第一页被接受")
    equal(state.items.count, 20, "搜索第一页 20 项")
    equal(state.serverOffset, 20, "搜索 serverOffset 按服务端数量")
    check(state.hasMore, "搜索还有下一页")

    // 搜索加载更多（offset = 服务端已取数量）
    let page2 = (21...40).map { file("s\($0)", "s\($0).mp4") }
    equal(state.apply(page: DirectoryPageResult(items: page2, total: 300),
                      generation: gen1, reset: false, requestedOffset: 20), true,
          "搜索第二页被接受")
    equal(state.items.count, 40, "搜索已加载 40 项")
    equal(state.serverOffset, 40, "搜索 serverOffset = 40")
    // 搜索加载更多也去重 + offset 守卫
    var dupePage = [file("s\(1)", "s1.mp4")]
    dupePage.append(contentsOf: (41...60).map { file("s\($0)", "s\($0).mp4") })
    equal(state.apply(page: DirectoryPageResult(items: dupePage, total: 300),
                      generation: gen1, reset: false, requestedOffset: 20), false,
          "搜索重复 offset 响应被丢弃")
    equal(state.items.count, 40, "搜索重复响应不改动结果")
    equal(state.apply(page: DirectoryPageResult(items: dupePage, total: 300),
                      generation: gen1, reset: false, requestedOffset: 40), true,
          "搜索下一 offset 被接受")
    equal(state.items.count, 60, "搜索去重后 60 项（21 条里 1 个重复 id）")
    equal(state.serverOffset, 61, "搜索 serverOffset 仍按服务端返回数量累加（40 + 21）")

    // 同一关键词重新提交搜索（下拉刷新）：保留旧结果直到新结果回来，旧响应被丢弃
    let gen2 = state.beginReset(accountKey: "acc", scope: "search:0:\(keyword)")
    check(gen2 > gen1, "重复提交同一搜索递增 generation")
    equal(state.items.count, 60, "同关键词刷新先保留旧结果")
    equal(state.apply(page: DirectoryPageResult(items: [file("stale", "旧搜索")], total: 1),
                      generation: gen1, reset: true), false,
          "旧搜索响应被丢弃")
    equal(state.apply(page: DirectoryPageResult(items: [file("new1", "新搜索")], total: 1),
                      generation: gen2, reset: true), true,
          "新搜索响应生效")
    equal(state.items.count, 1, "新搜索替换结果")
    check(!state.hasMore, "新搜索共 1 项 → 没有更多")

    // 关键词变化：立刻清空旧搜索结果
    let gen3 = state.beginReset(accountKey: "acc", scope: "search:0:abcd")
    equal(state.items.count, 0, "换关键词立刻清空旧搜索结果")
    equal(state.apply(page: DirectoryPageResult(items: page1, total: 300), generation: gen2, reset: true), false,
          "上一个关键词的响应被丢弃")
    _ = state.apply(page: DirectoryPageResult(items: page1, total: 300), generation: gen3, reset: true)
    equal(state.serverOffset, 20, "新关键词从 offset 0 重新开始分页")

    // 搜索范围切换（当前目录 → 全盘）：同样立刻清空并作废旧响应
    let gen4 = state.beginReset(accountKey: "acc", scope: "search:1:abcd")
    equal(state.items.count, 0, "切换搜索范围立刻清空结果")
    equal(state.apply(page: DirectoryPageResult(items: page2, total: 300),
                      generation: gen3, reset: false, requestedOffset: 20), false,
          "旧搜索范围的加载更多被丢弃")
    equal(state.serverOffset, 0, "旧搜索范围响应不改动游标")
    _ = state.apply(page: DirectoryPageResult(items: page2, total: 300), generation: gen4, reset: true)
    equal(state.items.count, 20, "新范围第一页生效")
    equal(state.serverOffset, 20, "新范围从 offset 0 起算，第一页后有 offset 20")

    // 搜索状态同样按账号隔离：换账号清空
    let gen5 = state.beginReset(accountKey: "other-account", scope: "search:1:abcd")
    check(gen5 > gen4, "搜索状态换账号也递增 generation")
    equal(state.items.count, 0, "换账号清空搜索结果（不展示上一个账号的搜索结果）")
    equal(state.apply(page: DirectoryPageResult(items: page1, total: 300),
                      generation: gen4, reset: true), false,
          "上一个账号的搜索响应被丢弃")
}

// MARK: 4. 排序

do {
    // 原始顺序：完全不动（不把文件夹提前）
    let mixed = [file("f1", "b.mp4", size: 5), dir("d1", "z文件夹"), file("f2", "a.mp4", size: 1), dir("d2", "a文件夹")]
    let original = FileSorter.sorted(mixed, by: .original)
    equal(original.map { $0.id }, ["f1", "d1", "f2", "d2"], "原始顺序保持服务端顺序")

    // 名称自然排序：文件夹优先 + 自然数字排序
    let named = FileSorter.sorted(mixed, by: .name)
    equal(named.map { $0.id }, ["d2", "d1", "f2", "f1"], "文件夹优先，各自按名称排序")

    let numeric = [file("1", "第10集.mp4"), file("2", "第2集.mp4"), file("3", "第1集.mp4"),
                   file("4", "第02集.mp4"), file("5", "第2集.MP4")]
    let numericSorted = FileSorter.sorted(numeric, by: .name).map { $0.id }
    // 第1集 < 第2集 = 第02集（数值相同，名称文本不同但自然比较相等 → 保持服务端相对顺序 2 在 4 前） < 第10集
    equal(numericSorted, ["3", "2", "4", "5", "1"], "数字段按数值比较，同值保持原顺序")

    let english = ["a1.mp4", "a10.mp4", "A2.mp4", "a2extra.mp4", "b.mp4"]
    let englishItems = english.enumerated().map { file("e\($0.offset)", $0.element) }
    let englishSorted = FileSorter.sorted(englishItems, by: .name).map { $0.name }
    equal(englishSorted, ["a1.mp4", "A2.mp4", "a2extra.mp4", "a10.mp4", "b.mp4"],
          "大小写不敏感的自然排序：a1 < A2 < a2extra < a10 < b")

    // 大小升降序：文件夹始终在前且保持原始相对顺序（即使文件夹的 s 字段不同）
    let sized = [dir("dBig", "z文件夹", size: 9999), file("big", "big.mp4", size: 500),
                 file("small", "small.mp4", size: 10), dir("dSmall", "a文件夹", size: 1),
                 file("mid", "mid.mp4", size: 10)]
    let asc = FileSorter.sorted(sized, by: .sizeAscending)
    equal(asc.map { $0.id }, ["dBig", "dSmall", "mid", "small", "big"],
          "大小升序：文件夹按原始顺序在前，文件按大小升序（同大小按名称）")
    let desc = FileSorter.sorted(sized, by: .sizeDescending)
    equal(desc.map { $0.id }, ["dBig", "dSmall", "big", "mid", "small"],
          "大小降序：文件夹仍在前，文件按大小降序")

    // 排序稳定：同名同大小按服务端原始下标
    let ties = [file("t1", "same.mp4", size: 7), file("t2", "same.mp4", size: 7), file("t3", "same.mp4", size: 7)]
    equal(FileSorter.sorted(ties, by: .sizeAscending).map { $0.id }, ["t1", "t2", "t3"], "同键按原始下标保持稳定")
    equal(FileSorter.sorted(ties, by: .name).map { $0.id }, ["t1", "t2", "t3"], "名称同键保持稳定")

    // 单元素 / 空列表
    equal(FileSorter.sorted([], by: .name).count, 0, "空列表排序安全")
    equal(FileSorter.sorted([file("solo", "solo")], by: .sizeDescending).map { $0.id }, ["solo"], "单元素排序安全")
    equal(FileSorter.sorted([dir("d", "d"), file("f", "f")], by: .original).map { $0.id }, ["d", "f"],
          "已按原始顺序时不重排")

    // naturalCompare 细节
    equal(FileSorter.naturalCompare("", ""), 0, "空串相等")
    equal(FileSorter.naturalCompare("", "a"), -1, "空串小于非空")
    equal(FileSorter.naturalCompare("a", "ab"), -1, "前缀更短更小")
    equal(FileSorter.naturalCompare("0001", "1"), 0, "前导零不影响数值相等")
    equal(FileSorter.naturalCompare("a10", "a9"), 1, "数值 10 > 9")
    equal(FileSorter.naturalCompare("a9", "a10"), -1, "数值 9 < 10")
    equal(FileSorter.naturalCompare("a003", "a4"), -1, "003 < 4")
    equal(FileSorter.naturalCompare("中文2", "中文10"), -1, "中文+数字同样自然排序")
    equal(FileSorter.naturalCompare("b", "A"), 1, "忽略大小写：a < b")
    check(FileSorter.naturalCompare("x1", "x1") == 0, "相同字符串相等")
}

// MARK: 4b. 排序的不变量：不丢不重、幂等、文件夹永远在前、同大小按名称、自然比较自洽

do {
    // 混合数据：文件夹 / 文件 / 同名 / 同大小 / 数字名
    var items: [DirectFile] = []
    for index in 0..<60 {
        let isDir = index % 5 == 0
        let name = ["第\(index)集.mp4", "clip\(index).mp4", "same.mp4", "文件夹\(index)"][index % 4]
        items.append(DirectFile(id: "i\(index)", name: name, isDir: isDir,
                                size: Int64(index % 7), pickcode: "pc", icon: ""))
    }
    let originalIDs = items.map { $0.id }
    for mode in FileSortMode.allCases {
        let sorted = FileSorter.sorted(items, by: mode)
        equal(sorted.count, items.count, "\(mode.rawValue)：排序不丢/不多条目")
        equal(Set(sorted.map { $0.id }).count, items.count, "\(mode.rawValue)：排序后 id 不重复")
        equal(Set(sorted.map { $0.id }), Set(originalIDs), "\(mode.rawValue)：排序后集合不变")
        equal(FileSorter.sorted(sorted, by: mode).map { $0.id }, sorted.map { $0.id },
              "\(mode.rawValue)：重复排序结果稳定")
        if mode != .original, let firstFile = sorted.firstIndex(where: { !$0.isDir }) {
            check(sorted[firstFile...].allSatisfy { !$0.isDir },
                  "\(mode.rawValue)：文件夹全部排在文件之前")
        }
        if mode != .original {
            equal(FileSorter.sorted(items, by: mode).first?.id, sorted.first?.id,
                  "\(mode.rawValue)：排序是确定性的（同样输入两次结果一致）")
        }
    }
    equal(FileSorter.sorted(items, by: .original).map { $0.id }, originalIDs, "原始顺序逐项等于服务端顺序")
    equal(items.map { $0.id }, originalIDs, "排序不修改输入数组（值语义）")

    // 文件夹优先不受名称影响："zz文件夹" 也要排在 "0.mp4" 之前
    let priority = [file("f0", "0.mp4"), dir("dz", "zz文件夹"), file("f9", "9.mp4"), dir("da", "aa文件夹")]
    equal(FileSorter.sorted(priority, by: .name).map { $0.id }, ["da", "dz", "f0", "f9"],
          "名称为「0.mp4」的文件也不会排到文件夹前面")
    equal(FileSorter.sorted(priority, by: .sizeAscending).map { $0.id }, ["dz", "da", "f0", "f9"],
          "大小排序：文件夹保持服务端原始相对顺序（dz 在 da 前），且都在文件之前")

    // 大小相同时按名称自然排序（升序/降序都不退化成字典序或原始顺序）
    let tieFiles = [file("n10", "第10集.mp4", size: 8), file("n2", "第2集.mp4", size: 8),
                    file("n1", "第1集.mp4", size: 8)]
    equal(FileSorter.sorted(tieFiles, by: .sizeDescending).map { $0.id }, ["n1", "n2", "n10"],
          "大小相同时按名称自然排序：第1集 < 第2集 < 第10集（降序也一样）")
    equal(FileSorter.sorted(tieFiles, by: .sizeAscending).map { $0.id }, ["n1", "n2", "n10"],
          "大小相同时按名称自然排序：第1集 < 第2集 < 第10集（升序同样）")
    // 大小差 1 字节的相邻项一定按大小排
    let near = [file("s2", "z.mp4", size: 101), file("s1", "a.mp4", size: 100), file("s3", "m.mp4", size: 99)]
    equal(FileSorter.sorted(near, by: .sizeAscending).map { $0.id }, ["s3", "s1", "s2"],
          "大小不同时按大小，名称不参与比较")
    // 超过 2GB / 1TB 的大小也能正确比较（Int64 不截断）
    let huge = [file("h1", "h1.mkv", size: 1 << 40), file("h2", "h2.mkv", size: (1 << 40) + 1),
                file("h3", "h3.mkv", size: 3_000_000_000)]
    equal(FileSorter.sorted(huge, by: .sizeDescending).map { $0.id }, ["h2", "h1", "h3"],
          "超过 2GB / 1TB 的文件大小也能正确比较")
    equal(FileSorter.sorted(huge, by: .sizeAscending).map { $0.id }, ["h3", "h1", "h2"],
          "大文件升序同样正确")

    // 完全同键（同名同大小）时按服务端原始下标稳定
    let ties = (1...5).map { file("t\($0)", "same.mp4", size: 9) }
    equal(FileSorter.sorted(ties, by: .sizeAscending).map { $0.id }, ties.map { $0.id },
          "同键保持服务端原始顺序")
    equal(FileSorter.sorted(ties, by: .name).map { $0.id }, ties.map { $0.id },
          "同名同大小按名称排序也保持原始顺序")

    // 自然比较自洽：相等关系对称、反对称
    let names = ["", "a", "A", "a1", "a01", "a2", "a10", "第2集", "第10集", "b.mp4", "0", "00", "1"]
    var equalSym = true
    var asymmetric: [String] = []
    for lhs in names {
        for rhs in names {
            let forward = FileSorter.naturalCompare(lhs, rhs)
            let backward = FileSorter.naturalCompare(rhs, lhs)
            if (forward == 0) != (backward == 0) { equalSym = false }
            if (forward < 0) != (backward > 0) || (forward > 0) != (backward < 0) {
                asymmetric.append("\(lhs)|\(rhs)")
            }
        }
    }
    check(equalSym, "自然比较的相等关系对称")
    check(asymmetric.isEmpty, "自然比较反对称：\(asymmetric.prefix(3).joined(separator: ","))")

    // 名称排序结果按自然比较单调不减（与比较函数自洽）
    let namedItems = names.enumerated().map { file("id\($0.offset)", $0.element) }
    let namedSorted = FileSorter.sorted(namedItems, by: .name)
    var monotonic = true
    for index in 1..<namedSorted.count where
        FileSorter.naturalCompare(namedSorted[index - 1].name, namedSorted[index].name) > 0 {
        monotonic = false
    }
    check(monotonic, "名称排序结果按自然比较单调不减")
    equal(namedSorted.count, names.count, "名称排序后条目数不变")
    equal(FileSorter.naturalCompare("0", "00"), 0, "0 与 00 数值相等")
    equal(FileSorter.naturalCompare("0", "1"), -1, "0 小于 1")
    equal(FileSorter.naturalCompare("a01b", "a1b"), 0, "前导零不影响数值段，后续字符继续比较")
    equal(FileSorter.naturalCompare("a01b", "a1c"), -1, "数值段相等后继续比较后续字符")
}

// MARK: 5. 界面文案：只排序已加载项目 + 如实说明不支持时间排序

do {
    let modes = FileSortMode.allCases
    equal(modes.count, 4, "只有 4 个排序选项（没有时间排序占位）")
    check(!modes.contains { $0.label.contains("时间") || $0.label.contains("日期") },
          "排序选项里没有时间/日期（不做没实现的占位按钮）")
    equal(Set(modes.map { $0.label }).count, modes.count, "排序选项文案互不相同")
    check(FileSortMode.original.isSorted == false, "原始顺序标记为未排序")
    check(FileSortMode.name.isSorted && FileSortMode.sizeAscending.isSorted && FileSortMode.sizeDescending.isSorted,
          "其余三种标记为已排序")

    let notice = DirectoryListNotice.self
    let sortedSummary = notice.summary(mode: .name, loaded: 500, visible: 500, filtered: false, total: 1200)
    check(sortedSummary.contains("已加载 500 / 共 1200 项"), "摘要显示已加载/总数：\(sortedSummary)")
    check(sortedSummary.contains("仅重排已加载的 500 项"), "摘要说明只排序已加载项目")
    check(sortedSummary.contains("不是全盘排序"), "摘要说明不是全盘排序")
    check(sortedSummary.contains("文件夹优先"), "摘要说明文件夹优先规则")
    check(sortedSummary.contains(notice.timeSortUnavailable), "排序结果注明不支持时间排序")

    let originalSummary = notice.summary(mode: .original, loaded: 500, visible: 500, filtered: false, total: 1200)
    check(originalSummary.contains("原始顺序（未排序）"), "原始顺序如实标注未排序：\(originalSummary)")
    check(!originalSummary.contains("名称自然排序"), "原始顺序不提示名称排序")

    let filteredSummary = notice.summary(mode: .sizeAscending, loaded: 500, visible: 3, filtered: true, total: 500)
    check(filteredSummary.contains("已加载 500 项（全部）"), "全部加载后显示（全部）")
    check(filteredSummary.contains("筛选后显示 3 项"), "筛选项数单独标注")
    check(filteredSummary.contains("大小升序"), "大小排序文案")

    let descSummary = notice.sortScope(mode: .sizeDescending, loaded: 12)
    check(descSummary.contains("大小降序") && descSummary.contains("12"), "大小降序文案带已加载数量")
    check(descSummary.contains("文件夹优先且保持原始顺序"), "大小排序时说明文件夹保持原始顺序")

    let header = notice.searchHeader(mode: .original, shown: 20, total: 300)
    check(header.contains("显示 20") && header.contains("服务端共 300 项"), "搜索头部显示已显示/服务端总数：\(header)")
    let sortedHeader = notice.searchHeader(mode: .name, shown: 20, total: 300)
    check(sortedHeader.contains("排序仅作用于已加载的 20 项"), "搜索排序同样标注只作用于已加载项")
    check(DirectoryListNotice.timeSortUnavailable.contains("不支持按修改时间排序"), "时间排序说明明确")
    check(DirectoryListNotice.timeSortUnavailable.contains("未在本项目验证"), "说明为什么没有时间排序")
}

// MARK: - 结果

if failures.isEmpty {
    print("✅ directory_cache tests: \(checks) checks passed")
    exit(0)
} else {
    print("❌ directory_cache tests: \(failures.count)/\(checks) checks failed")
    for failure in failures {
        print("  - \(failure)")
    }
    exit(1)
}

// MARK: - 工具：递归收集对象里的所有字符串（用于检查缓存没有存凭据/直链）

func mirrorStrings(_ value: Any, depth: Int = 0) -> [String] {
    guard depth < 12 else { return [] }
    var result: [String] = []
    if let text = value as? String {
        result.append(text)
        return result
    }
    if value is Int || value is Int64 || value is Double || value is Bool || value is Date {
        return result
    }
    let mirror = Mirror(reflecting: value)
    switch mirror.displayStyle {
    case .collection, .set, .dictionary:
        for child in mirror.children {
            result.append(contentsOf: mirrorStrings(child.value, depth: depth + 1))
        }
    case .struct, .class, .enum, .tuple, .optional:
        for child in mirror.children {
            result.append(contentsOf: mirrorStrings(child.value, depth: depth + 1))
        }
    default:
        break
    }
    return result
}
