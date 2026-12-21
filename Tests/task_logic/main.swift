import Foundation

// 合成数据测试：不联网、不读凭据、不调用真实 115。
// 编译：见 Tests/task_logic/run.sh（用 oracle 上的 swiftc 编译纯逻辑文件 + 本文件）

struct MockTask: TaskRecord, Equatable {
    var taskKey: String
    var taskStoreKey: String
    var taskActionTarget: String
    var taskName: String
    var taskPercent: Double
    var taskStatus: Int
    var taskFinishTime: Int

    init(_ key: String, name: String? = nil, percent: Double = 10, status: Int = 2, finishTime: Int = 0) {
        self.taskKey = key
        self.taskStoreKey = key
        self.taskActionTarget = "target-" + key
        self.taskName = name ?? ("任务-" + key)
        self.taskPercent = percent
        self.taskStatus = status
        self.taskFinishTime = finishTime
    }
}

var failures: [String] = []
var checks = 0
func check(_ condition: Bool, _ message: String) {
    checks += 1
    if !condition { failures.append(message) }
}
func equal<T: Equatable>(_ a: T, _ b: T, _ message: String) {
    checks += 1
    if a != b { failures.append("\(message): expected \(b), got \(a)") }
}
func keys<T: TaskRecord>(_ items: [T]) -> [String] { items.map { $0.taskKey } }

func page(_ range: ClosedRange<Int>, percent: Double = 10) -> [MockTask] {
    range.map { MockTask("t\($0)", percent: percent) }
}

// MARK: 1. 第一页旧任务完成后不残留 / hasMore 更新

do {
    // 初始：第一页满 50 条，hasMore = true
    var state = TaskListState<MockTask>(pageSize: 50)
    state.applyInitial(page1: page(1...50))
    equal(state.items.count, 50, "initial rows")
    equal(state.loadedPages, 1, "initial loadedPages")
    equal(state.hasMore, true, "initial hasMore")
    equal(state.page1Keys.count, 50, "page1 keys")

    // 服务端完成 3 个（t1,t2,t3 离开进行中列表），新的 t0 出现在最前；第一页仍然满
    var nextPage = page(0...0)
    nextPage.append(contentsOf: page(4...50)) // 47 条 → 第一页 48 条 < 50
    state.applyFirstPage(nextPage)
    equal(state.items.count, 48, "authoritative complete rows")
    check(!keys(state.items).contains("t1"), "completed t1 must not remain")
    check(!keys(state.items).contains("t2"), "completed t2 must not remain")
    check(!keys(state.items).contains("t3"), "completed t3 must not remain")
    equal(state.hasMore, false, "hasMore must update to false when page1 not full")
    equal(state.loadedPages, 1, "loadedPages collapses to 1")

    // 第一页满的情况：旧任务消失 + 新任务挤入，尾部页保留
    var state2 = TaskListState<MockTask>(pageSize: 50)
    state2.applyInitial(page1: page(1...50))
    equal(state2.applyMorePage(page: 2, items: page(51...90)), true, "load more accepted (40 items)")
    equal(state2.items.count, 90, "two pages: 50 + 40")
    equal(state2.loadedPages, 2, "loadedPages 2")
    equal(state2.hasMore, false, "page2 not full → hasMore false")

    // 轻量刷新：服务端第一页 = n1 + t1...t49（满 50），t50 被新任务挤到第二页
    var refreshed: [MockTask] = [MockTask("n1")]
    refreshed.append(contentsOf: page(1...49))
    let res = state2.applyFirstPage(refreshed)
    equal(res, .merged(vanishedFromFirstPage: ["t50"]), "suspicion detected, t50 vanished from first page")
    equal(state2.items.count, 91, "tail preserved: 50 head + 41 tail (t50..t90)")
    equal(Array(keys(state2.items).prefix(3)), ["n1", "t1", "t2"], "page1 region reordered to server order")
    check(keys(state2.items).contains("t50"), "t50 kept in tail (only displaced)")
    check(keys(state2.items).contains("t90"), "old tail kept")
    equal(state2.hasMore, false, "hasMore unchanged when loadedPages > 1")

    // 覆盖窗口刷新：t50 真的完成了（服务端窗口里不再有它）
    var p1: [MockTask] = [MockTask("n1")]
    p1.append(contentsOf: page(1...49))
    var pages: [Int: [MockTask]] = [1: p1, 2: page(51...90)]
    let wres = state2.applyWindowRefresh(requestedPages: 2, pages: pages)
    if case .authoritative(let vanished) = wres {
        equal(vanished, ["t50"], "vanished identified")
    } else {
        failures.append("window refresh should be authoritative")
    }
    check(!keys(state2.items).contains("t50"), "vanished task removed from authoritative window")
    equal(state2.items.count, 90, "authoritative window rows: 50 + 40")
    equal(state2.hasMore, false, "hasMore from last page count (40 < 50)")
    pages[2] = page(51...100)
    _ = state2.applyWindowRefresh(requestedPages: 2, pages: pages)
    equal(state2.hasMore, true, "hasMore true when last fetched page full")
}

// MARK: 1b. 完整列表 shrinks below page size：旧任务全部以第一页为准

do {
    var state = TaskListState<MockTask>(pageSize: 50)
    state.applyInitial(page1: page(1...50))
    _ = state.applyMorePage(page: 2, items: page(51...60))
    // 服务端只剩 5 个任务（其它完成/删除）
    let remaining = page(1...5)
    let out = state.applyFirstPage(remaining)
    equal(out, .authoritativeComplete(vanished: (6...60).map { "t\($0)" }), "all vanished keys reported")
    equal(keys(state.items), ["t1", "t2", "t3", "t4", "t5"], "list replaced by authoritative page1")
    equal(state.loadedPages, 1, "window collapses to 1")
    equal(state.hasMore, false, "hasMore false")
    equal(state.page1Keys, ["t1", "t2", "t3", "t4", "t5"], "page1 keys refreshed")
}

// MARK: 2. 部分页失败：保留旧窗口，不删行

do {
    var state = TaskListState<MockTask>(pageSize: 50)
    state.applyInitial(page1: page(1...50))
    _ = state.applyMorePage(page: 2, items: page(51...90))   // 40 条 → hasMore = false
    equal(state.hasMore, false, "setup: hasMore false before partial refresh")
    let before = keys(state.items)
    // page1 成功（t1 变成 95%，t2 消失），page2 失败
    var p1 = page(3...50)
    p1.insert(MockTask("t1", percent: 95), at: 0)
    let res = state.applyWindowRefresh(requestedPages: 2, pages: [1: p1])
    if case .partialFailure(let updated) = res {
        equal(updated, [1], "updated pages")
    } else {
        failures.append("partial failure expected")
    }
    equal(keys(state.items), before, "no rows deleted on partial failure")
    equal(state.items.first { $0.taskKey == "t1" }?.taskPercent, 95, "in-place update applied")
    check(keys(state.items).contains("t2"), "t2 kept because page2 failed (cannot prove deletion)")
    equal(state.hasMore, false, "hasMore unchanged on partial failure")
    equal(state.loadedPages, 2, "loadedPages unchanged on partial failure")
}

// MARK: 3. 加载更多与重复数据

do {
    var state = TaskListState<MockTask>(pageSize: 50)
    state.applyInitial(page1: page(1...50))
    // 重复页（服务端位移导致重叠）：追加去重
    check(state.applyMorePage(page: 2, items: page(45...94)), "more accepted")
    equal(state.items.count, 94, "deduped append")
    equal(state.loadedPages, 2, "page bumped")
    equal(state.hasMore, true, "full page → hasMore")
    // 乱序页号不接受
    equal(state.applyMorePage(page: 5, items: page(200...210)), false, "out of order page rejected")
    equal(state.loadedPages, 2, "loadedPages unchanged")
    // 空页 → hasMore false，行保留
    check(state.applyMorePage(page: 3, items: []), "empty page accepted")
    equal(state.hasMore, false, "empty page ends pagination")
    equal(state.items.count, 94, "rows kept on empty page")
}

// MARK: 4. 本地名称筛选

do {
    check(TaskFilter.matches(name: "ubuntu-24.04.iso", query: "UBUNTU"), "case-insensitive match")
    check(TaskFilter.matches(name: "精编版 电影.mkv", query: "精编"), "chinese match")
    check(TaskFilter.matches(name: "abc", query: "  "), "empty query matches all")
    check(!TaskFilter.matches(name: "abc", query: "xyz"), "no false match")
    check(TaskFilter.matches(name: "Éclair.mp4", query: "eclair"), "diacritic-insensitive")
}

// MARK: 5. 选择上限 20 与批量计划

do {
    var sel = TaskSelection()
    for i in 1...25 { sel.toggle("t\(i)") }
    equal(sel.count, 20, "selection capped at 20")
    check(sel.isFull, "selection full")
    equal(sel.toggle("t30"), false, "21st rejected")
    equal(sel.toggle("t5"), true, "deselect works")
    equal(sel.count, 19, "deselect reduces count")
    sel.clear()
    sel.selectAll(in: (1...30).map { "t\($0)" })
    equal(sel.count, 20, "select all capped")
    equal(sel.keys.first, "t1", "select all keeps order")

    let items = (1...5).map { MockTask("t\($0)") }
    var sel2 = TaskSelection()
    sel2.toggle("t1"); sel2.toggle("t3"); sel2.toggle("ghost")
    let planPause = BatchPlanner.plan(action: .pause, stat: 12, items: items, selectedKeys: Set(sel2.keys))
    equal(planPause.targets.map { $0.key }, ["t1", "t3"], "plan follows list order")
    equal(planPause.targets.map { $0.actionTarget }, ["target-t1", "target-t3"], "plan maps action target")
    equal(planPause.skipped, ["ghost"], "ghost key skipped")
    // 进行中列表不允许重试
    let planRetry = BatchPlanner.plan(action: .retry, stat: 12, items: items, selectedKeys: Set(sel2.keys))
    equal(planRetry.targets.count, 0, "retry not allowed in in-progress list")
    check(planRetry.skipped.contains("t1"), "disallowed keys skipped")
    // 已完成列表允许重下/删除
    let planRestart = BatchPlanner.plan(action: .retry, stat: 11, items: items, selectedKeys: Set(sel2.keys))
    equal(planRestart.targets.map { $0.key }, ["t1", "t3"], "retry allowed in completed list")
    equal(BatchAction.retry.apiAction, "restart", "api action mapping")
    equal(BatchAction.delete.apiAction, "del", "delete mapping")

    // 部分失败后保留失败项选择
    var outcome = BatchOutcome()
    outcome.succeeded = ["t1"]
    outcome.failed = [(key: "t3", message: BatchFailureReason.network.text)]
    sel2.retain(outcome.failedKeys)
    equal(sel2.keys, ["t3"], "failed item remains selected")
    equal(outcome.failedKeys, ["t3"], "failed keys")
    let summary = outcome.summary(action: .pause)
    check(summary.contains("成功 1 个") && summary.contains("失败 1 个") && summary.contains("网络异常"),
          "summary mentions success, failure and reason: \(summary)")
    check(summary.contains("保留选中"), "summary states failed stay selected")
    var outcome2 = BatchOutcome()
    outcome2.aborted = ["t9"]
    check(outcome2.summary(action: .delete).contains("登录状态变化"), "aborted summary")
}

// MARK: 6. 轮询策略：降频 / 页数上限

do {
    equal(PollPolicy.interval(consecutiveFailures: 0), 10, "base interval")
    equal(PollPolicy.interval(consecutiveFailures: 1), 20, "backoff 1")
    equal(PollPolicy.interval(consecutiveFailures: 2), 40, "backoff 2")
    equal(PollPolicy.interval(consecutiveFailures: 3), 60, "backoff cap")
    equal(PollPolicy.interval(consecutiveFailures: 100), 60, "backoff never exceeds cap")
    equal(PollPolicy.pages(loadedPages: 1, manual: false), 1, "auto refresh 1 page → 1 request")
    equal(PollPolicy.pages(loadedPages: 7, manual: false), 4, "auto refresh capped at 4 pages")
    equal(PollPolicy.pages(loadedPages: 7, manual: true), 7, "manual refresh covers loaded pages")
    equal(PollPolicy.pages(loadedPages: 30, manual: true), 20, "manual refresh capped at 20 pages")
    check(PollPolicy.canEscalate(lastEscalation: nil, now: 100), "first escalation allowed")
    check(!PollPolicy.canEscalate(lastEscalation: 100, now: 102), "escalation cooldown")
    check(!PollPolicy.canEscalate(lastEscalation: 100, now: 109), "escalation cooldown almost elapsed")
    check(PollPolicy.canEscalate(lastEscalation: 100, now: 110), "escalation allowed after cooldown")
    equal(PollPolicy.escalationPages(loadedPages: 1), 1, "escalation covers loaded window")
    equal(PollPolicy.escalationPages(loadedPages: 7), 7, "escalation covers 7 loaded pages (no silent truncation)")
    equal(PollPolicy.escalationPages(loadedPages: 30), 20, "escalation capped at 20 pages")
}

// MARK: 6b. 观察值按账号隔离

do {
    let a = ObservedCompletionScope.storageKey(account: "UID=111_R2_abc")
    let b = ObservedCompletionScope.storageKey(account: "UID=222_R2_xyz")
    check(a != b, "different accounts use different storage keys")
    equal(a, ObservedCompletionScope.storageKey(account: "  uid=111_r2_ABC  "), "normalized same account same key")
    let anon = ObservedCompletionScope.storageKey(account: "")
    check(anon != a, "anonymous bucket is separate")
    check(!a.contains("111"), "account identifier is not written verbatim into the storage key")
    // 旧全局 key 只迁移一次、只给登录账号
    check(ObservedCompletionScope.shouldMigrateLegacy(account: "UID=111_R2_abc",
                                                      scopedExists: false, legacyExists: true, alreadyMigrated: false),
          "first upgrade migrates legacy once")
    check(!ObservedCompletionScope.shouldMigrateLegacy(account: "UID=111_R2_abc",
                                                       scopedExists: false, legacyExists: true, alreadyMigrated: true),
          "never migrates twice")
    check(!ObservedCompletionScope.shouldMigrateLegacy(account: "UID=111_R2_abc",
                                                       scopedExists: true, legacyExists: true, alreadyMigrated: false),
          "account with own data does not take legacy")
    check(!ObservedCompletionScope.shouldMigrateLegacy(account: "",
                                                       scopedExists: false, legacyExists: true, alreadyMigrated: false),
          "logged-out state never receives legacy values")
}

// MARK: 6c. 批量硬上限 20 与通用失败原因

do {
    let many = (1...30).map { MockTask("t\($0)") }
    let selected = Set(many.map { $0.taskKey })
    let plan = BatchPlanner.plan(action: .delete, stat: 12, items: many, selectedKeys: selected)
    equal(plan.targets.count, 20, "batch plan hard-capped at 20 requests")
    equal(plan.targets.first?.key, "t1", "plan keeps list order")
    equal(plan.skipped.count, 10, "extra keys skipped, never sent")
    check(plan.skipped.contains("t25"), "t25 skipped")

    // 通用失败原因：不含服务端原始文本
    for reason in [BatchFailureReason.sessionExpired, .network, .cancelled, .serverRejected, .unknown] {
        check(!reason.text.isEmpty, "reason has text")
        check(!reason.text.contains("http"), "reason text has no raw url/code: \(reason.text)")
    }
    equal(BatchFailureReason.serverRejected.text, "服务端拒绝了该操作", "server rejection is generic")
    equal(BatchFailureReason.network.text, "网络异常", "network reason")
}

// MARK: 7. 完成检测：基线不误报，消失不推断，100%/已完成列表才验证

do {
    var tracker = CompletionTracker()
    // 第一次加载：历史里已有 100% 的任务也不能报
    let history = [MockTask("a", percent: 100), MockTask("b", percent: 40), MockTask("c", percent: 0)]
    equal(tracker.observe(history, stat: 12).count, 0, "first baseline produces no events")
    check(tracker.hasBaseline, "baseline set")

    // 轮询：b 到 98%，c 没变 → 无事件
    equal(tracker.observe([MockTask("b", percent: 98), MockTask("c", percent: 0)], stat: 12).count, 0, "progress update no event")
    // b 到 100% → 事件（直接验证）
    let e1 = tracker.observe([MockTask("b", percent: 100), MockTask("c", percent: 0)], stat: 12)
    equal(e1.map { $0.key }, ["b"], "percent 100 triggers event")
    equal(e1.first?.validatedByCompletedList, false, "percent-100 validation flag")
    // 再次看到 b=100% → 不重复报
    equal(tracker.observe([MockTask("b", percent: 100), MockTask("c", percent: 0)], stat: 12).count, 0, "no duplicate event")

    // c 从进行中列表消失（可能完成，也可能被挤到下一页）→ 不产生事件，只标记待验证
    let afterGone = tracker.observe([MockTask("x", percent: 10), MockTask("y", percent: 20)], stat: 12)
    equal(afterGone.count, 0, "disappearance alone never fires event")
    check(tracker.pendingVerification.contains("c"), "disappeared task marked pending")
    check(tracker.wasKnownUnfinished("c"), "c known unfinished")

    // 去已完成列表验证：c 确实在已完成列表 → 事件
    let e2 = tracker.observe([MockTask("c", percent: 100), MockTask("old", percent: 100)], stat: 11)
    equal(e2.map { $0.key }, ["c"], "completed-list listing validates completion")
    equal(e2.first?.validatedByCompletedList, true, "completed-list flag")
    // 已完成列表里的历史任务 old 从未观测过 → 不报
    check(!e2.map { $0.key }.contains("old"), "unobserved history task never alerts")
    // 再次观察已完成列表：不重复
    equal(tracker.observe([MockTask("c", percent: 100)], stat: 11).count, 0, "no repeat after validation")

    // 首次直接进入已完成列表：任何任务都不报
    var tracker2 = CompletionTracker()
    equal(tracker2.observe([MockTask("h1", percent: 100), MockTask("h2", percent: 100)], stat: 11).count, 0,
          "first completed-list load is baseline only")

    // 新增任务（从未观测过）直接出现在进行中列表 100%：没有 prev → 不报
    var tracker3 = CompletionTracker()
    _ = tracker3.observe([MockTask("a", percent: 10)], stat: 12)
    equal(tracker3.observe([MockTask("a", percent: 10), MockTask("new", percent: 100)], stat: 12).count, 0,
          "brand-new task already 100% on first sight is not alerted")

    // 失败列表不产生完成事件
    var tracker4 = CompletionTracker()
    _ = tracker4.observe([MockTask("f", percent: 50)], stat: 12)
    equal(tracker4.observe([MockTask("f", percent: 100)], stat: 9).count, 0, "failed listing never completes")

    // 分页观察（completeListing: false）不应把其它任务标成待验证
    var tracker5 = CompletionTracker()
    _ = tracker5.observe([MockTask("p1", percent: 10), MockTask("p2", percent: 20)], stat: 12)
    _ = tracker5.observe([MockTask("p3", percent: 30)], stat: 12, completeListing: false)
    check(tracker5.pendingVerification.isEmpty, "partial listing does not mark pending")
}

// MARK: 8. 观察时间与展示：不伪造时间

do {
    // 服务端给了 finish_time：用真实完成时间，清掉旧观察值
    var existing: [String: Double] = ["k1": 1000, "k2": 2000]
    let events = [
        CompletionEvent(key: "k1", storeKey: "k1", name: "a", finishTime: 0, validatedByCompletedList: false),
        CompletionEvent(key: "k2", storeKey: "k2", name: "b", finishTime: 1_700_000_000, validatedByCompletedList: true),
        CompletionEvent(key: "k3", storeKey: "k3", name: "c", finishTime: 0, validatedByCompletedList: false),
    ]
    existing = ObservedCompletionPolicy.apply(events: events, existing: existing, now: 5000)
    equal(existing["k1"], 1000, "existing observed time kept (not overwritten)")
    equal(existing["k2"], nil, "server finish time removes observed entry")
    equal(existing["k3"], 5000, "new observed time recorded")

    // 未完成的任务不给完成时间
    equal(TaskCompletionDisplay.resolve(isFinished: false, finishTime: 1_700_000_000, observedAt: 123),
          TaskCompletionDisplay.none, "unfinished shows no completion time")
    // 服务端时间优先 → 完成于
    equal(TaskCompletionDisplay.resolve(isFinished: true, finishTime: 1_700_000_000, observedAt: 123),
          TaskCompletionDisplay.finishedAt(Date(timeIntervalSince1970: 1_700_000_000)), "server finish time wins")
    // 只有观察值 → 发现完成于
    equal(TaskCompletionDisplay.resolve(isFinished: true, finishTime: 0, observedAt: 123),
          TaskCompletionDisplay.observedAt(Date(timeIntervalSince1970: 123)), "observed time displayed separately")
    // 都没有 → 不显示时间
    equal(TaskCompletionDisplay.resolve(isFinished: true, finishTime: 0, observedAt: nil),
          TaskCompletionDisplay.none, "no time at all")

    // 观察记录上限
    var big: [String: Double] = [:]
    for i in 0..<600 { big["k\(i)"] = Double(i) }
    let pruned = ObservedCompletionPolicy.pruned(big)
    equal(pruned.count, 500, "observed map pruned to 500")
    check(pruned["k599"] != nil, "newest kept")
    check(pruned["k0"] == nil, "oldest dropped")

    // banner 文案
    let banner3 = CompletionBanner(events: [
        CompletionEvent(key: "a", storeKey: "a", name: "文件A", finishTime: 0, validatedByCompletedList: false),
        CompletionEvent(key: "b", storeKey: "b", name: "文件B", finishTime: 0, validatedByCompletedList: false),
        CompletionEvent(key: "a", storeKey: "a", name: "文件A", finishTime: 0, validatedByCompletedList: false),
    ])
    equal(banner3.total, 2, "banner dedupes")
    equal(banner3.text, "已完成：文件A、文件B", "banner text small")
    let many = CompletionBanner(events: (1...5).map {
        CompletionEvent(key: "k\($0)", storeKey: "k\($0)", name: "f\($0)", finishTime: 0, validatedByCompletedList: false)
    })
    equal(many.text, "f1、f2、f3 等 5 个任务已完成", "banner text many")
    equal(CompletionBanner(events: []).text, "", "empty banner")
}

// MARK: 报告

if failures.isEmpty {
    print("PASS \(checks) checks")
} else {
    print("FAIL \(failures.count)/\(checks)")
    for f in failures { print("  - " + f) }
    exit(1)
}
