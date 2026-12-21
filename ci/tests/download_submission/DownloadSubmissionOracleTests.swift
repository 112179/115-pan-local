import Foundation

// 合成测试：只在 oracle Swift 上编译运行，不属于 App 目标（放在 ci/tests 下，不会被 Package.swift 的 Sources 目标编译）。
// 编译方式见同目录 run_oracle_tests.py：把 Sources/DownloadSubmission.swift、从 Sources/AddTaskView.swift 抽出的
// DownloadLinkNormalizer、本文件里的 115 类型替身合在一起编译，不发任何真实网络请求。

// MARK: - 115 类型替身（形状与 Sources/API115.swift 里的一致，只保留本逻辑用到的部分）

struct DirectTask: Identifiable, Equatable {
    let id: String
    let hash: String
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

// MARK: - 断言

final class Checker {
    private(set) var checks = 0
    private(set) var failures: [String] = []

    func expect(_ condition: Bool, _ label: String) {
        checks += 1
        if !condition {
            failures.append(label)
            print("  FAIL: \(label)")
        }
    }

    func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
        checks += 1
        if actual != expected {
            failures.append("\(label) — 实际 \(actual) / 期望 \(expected)")
            print("  FAIL: \(label)\n        实际: \(actual)\n        期望: \(expected)")
        }
    }

    func expectNotContains(_ text: String, _ needle: String, _ label: String) {
        checks += 1
        if text.contains(needle) {
            failures.append("\(label) — 文本里出现了不该出现的内容：\(needle)")
            print("  FAIL: \(label) — 文本里出现了不该出现的内容：\(needle)")
        }
    }
}

// MARK: - 合成运行时

@MainActor
final class Harness {
    var loggedIn = true
    var fingerprint = "session-A"
    var cancelled = false

    var progress: [DownloadSubmissionProgress] = []
    var pageCalls: [String] = []
    var addCalls: [String] = []
    var addCids: [String] = []
    var inFlight = 0
    var maxInFlight = 0

    /// (stat, page) -> 返回的一页；默认空页
    var pageProvider: (Int, Int) throws -> [DirectTask] = { _, _ in [] }
    /// 提交某个链接 -> 115 提示；默认成功
    var addProvider: (String) throws -> String = { _ in "已提交下载" }
    /// 每页请求返回之后调用（用来模拟用户取消 / 换账号 / 掉线）
    var afterPage: ((Int, Int) -> Void)?
    /// 每次提交返回之后调用
    var afterAdd: ((String) -> Void)?

    var currentSession: DownloadSubmissionSession {
        DownloadSubmissionSession(isLoggedIn: loggedIn, fingerprint: loggedIn ? fingerprint : "none")
    }

    func runtime() -> DownloadSubmissionRuntime {
        DownloadSubmissionRuntime(
            session: { self.currentSession },
            isCancelled: { self.cancelled },
            onProgress: { progress in self.progress.append(progress) },
            fetchTasksPage: { stat, page in
                self.pageCalls.append("\(stat)/\(page)")
                self.inFlight += 1
                self.maxInFlight = max(self.maxInFlight, self.inFlight)
                defer { self.inFlight -= 1 }
                try await Task.sleep(nanoseconds: 2_000_000)
                let list = try self.pageProvider(stat, page)
                self.afterPage?(stat, page)
                return list
            },
            addTask: { url, cid in
                self.addCalls.append(url)
                self.addCids.append(cid)
                self.inFlight += 1
                self.maxInFlight = max(self.maxInFlight, self.inFlight)
                defer { self.inFlight -= 1 }
                try await Task.sleep(nanoseconds: 2_000_000)
                let note = try self.addProvider(url)
                self.afterAdd?(url)
                return note
            }
        )
    }
}

// MARK: - 合成链接

enum Links {
    static let hashA = "0123456789abcdef0123456789abcdef01234567"
    static let magnetA = "magnet:?xt=urn:btih:\(hashA)&dn=A"
    static let magnetAUpper = "magnet:?xt=urn:btih:\(hashA.uppercased())&dn=A"
    static let u1 = "https://example.com/Path/File.MP4?Token=AbC"
    static let u1HostCase = "HTTPS://Example.COM/Path/File.MP4?Token=AbC"
    static let u1PathLower = "https://example.com/path/File.MP4?Token=AbC"
    static let u1QueryLower = "https://example.com/Path/File.MP4?token=AbC"
    static let u2 = "https://cdn.example.com/a/b.zip"
    static let u3 = "https://cdn.example.com/c/d.iso"

    static let all = [magnetA, u1, u1HostCase, u1PathLower, u1QueryLower, u2, u3]
}

/// 文本里是否泄露了任何链接内容
func leaksAnyLink(_ text: String, _ links: [String]) -> Bool {
    for link in links {
        if text.contains(link) { return true }
        // 也检查路径片段，避免半个链接泄露
        if let host = URLComponents(string: link)?.host, !host.isEmpty, text.contains(host) { return true }
    }
    return false
}

// MARK: - 测试

@main
struct OracleTests {
    @MainActor
    static func main() async {
        let c = Checker()

        await testMixedRun(c)
        await testDedupScopeAndSerialRequests(c)
        await testDedupFailureAbortsWithoutPretending(c)
        await testDedupSessionExpired(c)
        await testCancelDuringDedupStopsImmediately(c)
        await testSessionSwitchDuringDedupStopsImmediately(c)
        await testCancelBetweenAdds(c)
        await testSessionSwitchMidAddsWithOldSessionExpiry(c)
        await testSessionExpiredMidAdds(c)
        await testDuplicateOfFailedEarlierIsKept(c)
        await testTimeoutIsUncertainAndNotRetried(c)
        await testAllDuplicates(c)
        await testURLCaseIsNotModified(c)
        await testMagnetAndEd2kEquality(c)
        await testSafeErrorText(c)
        await testShouldLogout(c)
        await testProgressText(c)
        // 独立复核补充的用例
        await testSessionSwitchWhileQueuedSendsNothing(c)
        await testStartGuards(c)
        await testDedupIncompleteNeverClaimsDuplicates(c)
        await testDedupFailureAttribution(c)
        await testDuplicateAfterFailuresKeepsOrder(c)
        await testUncertainEarlierDuplicateIsKept(c)
        await testCancelAfterFirstSuccessKeepsRest(c)
        await testCancelAfterFailureKeepsRest(c)
        await testSessionChangeAfterLastAddIsNotReportedAsStop(c)
        await testSessionChangeAfterLastAddFailureStillReportsStop(c)
        await testServerSuccessMessageNotShown(c)
        await testServerErrorIsUncertainAndContinues(c)
        await testURLIdentityEdges(c)
        await testDedupPageBoundary(c)

        print("\n检查项：\(c.checks) 个，失败：\(c.failures.count) 个")
        if c.failures.isEmpty {
            print("ALL TESTS PASSED")
        } else {
            print("FAILED:")
            for f in c.failures { print(" - \(f)") }
            exit(1)
        }
    }

    // 1) 混合场景：已有重复 + 输入内重复 + 单项失败 + 后续成功
    @MainActor
    static func testMixedRun(_ c: Checker) async {
        print("== testMixedRun")
        let h = Harness()
        h.pageProvider = { stat, page in
            if stat == 12 && page == 1 { return [DirectTask(id: "1", hash: Links.hashA)] }
            return []
        }
        h.addProvider = { url in
            if url == Links.u2 { throw API115Error.message("内部链接 http://leak.example.com/secret") }
            return "已提交下载"
        }
        let urls = [Links.magnetA, Links.u1, Links.u1HostCase, Links.u2, Links.u3]
        let start = h.currentSession
        let result = await DownloadSubmissionRunner.run(urls: urls, cid: "12345", startSession: start, runtime: h.runtime())

        c.expectEqual(result.outcomes, [
            .duplicate,
            .added(message: "已提交下载"),
            .duplicate,
            .failed(reason: "115 拒绝了这次提交", uncertain: false),
            .added(message: "已提交下载"),
        ], "混合场景 outcomes")
        c.expectEqual(result.addedCount, 2, "混合场景 addedCount")
        c.expectEqual(result.duplicateCount, 2, "混合场景 duplicateCount")
        c.expectEqual(result.failedCount, 1, "混合场景 failedCount")
        c.expectEqual(result.unattemptedCount, 0, "混合场景 unattemptedCount")
        c.expectEqual(result.remainingLinks, [Links.u2], "混合场景 remainingLinks")
        c.expect(result.stop == nil, "混合场景 不应该 stop")
        c.expect(!result.isCleanSuccess, "有失败时不是干净成功")
        // 只提交了 u1 / u2 / u3，重复的 magnet 和第二条 u1 没发出去；链接原文没有改大小写
        c.expectEqual(h.addCalls, [Links.u1, Links.u2, Links.u3], "混合场景 实际提交的链接（原文不变）")
        c.expectEqual(Set(h.addCids), ["12345"], "混合场景 保存目录固定")
        c.expectEqual(h.maxInFlight, 1, "混合场景 无并发请求")
        c.expectEqual(h.progress, [
            .checkingDuplicates,
            .adding(index: 1, total: 3),
            .adding(index: 2, total: 3),
            .adding(index: 3, total: 3),
        ], "混合场景 进度反馈顺序")
        c.expectEqual(result.displayText().hasPrefix("成功 2 个，跳过重复 2 个，失败 1 个"), true, "混合场景 汇总包含三个计数")
        c.expect(result.displayText().contains("第 4 个"), "混合场景 失败用序号定位")
        c.expectNotContains(result.displayText(), "secret", "混合场景 不带服务端原文")
        c.expectNotContains(result.displayText(), "leak.example.com", "混合场景 不带服务端原文里的链接")
        c.expect(!leaksAnyLink(result.displayText(), urls), "混合场景 展示文本不泄露链接")
    }

    // 2) 查重范围/分页与 v1.7.7 一致：12/11/9 各最多 10 页，页满 50 才翻页；全部请求串行
    @MainActor
    static func testDedupScopeAndSerialRequests(_ c: Checker) async {
        print("== testDedupScopeAndSerialRequests")
        let h = Harness()
        let fullPage = (0..<50).map { DirectTask(id: "t\($0)", hash: String(format: "%040llx", UInt64($0 + 1))) }
        let lastHash = String(format: "%040llx", UInt64(500))
        h.pageProvider = { stat, page in
            if page < 10 { return fullPage }
            var list = fullPage
            // 第 10 页放一个已有任务，验证最后一页也参与查重
            list[49] = DirectTask(id: "last", hash: lastHash.uppercased())
            return list
        }
        let url = "magnet:?xt=urn:btih:\(lastHash)"
        let result = await DownloadSubmissionRunner.run(
            urls: [url, Links.u1], cid: "0", startSession: h.currentSession, runtime: h.runtime()
        )
        c.expectEqual(h.pageCalls.count, 30, "查重范围 3 个 stat × 10 页，不再多翻")
        c.expectEqual(h.pageCalls.filter { $0.hasPrefix("12/") }.count, 10, "进行中 10 页")
        c.expectEqual(h.pageCalls.filter { $0.hasPrefix("11/") }.count, 10, "已完成 10 页")
        c.expectEqual(h.pageCalls.filter { $0.hasPrefix("9/") }.count, 10, "失败 10 页")
        c.expect(!h.pageCalls.contains("9/11"), "不会翻到第 11 页")
        c.expectEqual(result.outcomes, [.duplicate, .added(message: "已提交下载")], "第 10 页里的已有任务也能认出重复")
        c.expectEqual(h.maxInFlight, 1, "查重与提交全程串行")
        c.expectEqual(h.addCalls, [Links.u1], "只提交没重复的那条")
    }

    // 3) 查重失败：一条都不发，也不冒充查过
    @MainActor
    static func testDedupFailureAbortsWithoutPretending(_ c: Checker) async {
        print("== testDedupFailureAbortsWithoutPretending")
        let h = Harness()
        h.pageProvider = { stat, page in
            if stat == 11 { throw URLError(.timedOut) }
            return [DirectTask(id: "t", hash: "aaaa")]
        }
        let urls = [Links.u1, Links.u2]
        let result = await DownloadSubmissionRunner.run(urls: urls, cid: "0", startSession: h.currentSession, runtime: h.runtime())
        c.expectEqual(h.addCalls, [], "查重失败时零提交")
        c.expectEqual(result.addedCount, 0, "查重失败 added=0")
        c.expectEqual(result.duplicateCount, 0, "查重失败 duplicate=0（不冒充查过）")
        c.expectEqual(result.failedCount, 0, "查重失败 failed=0")
        c.expectEqual(result.unattemptedCount, 2, "查重失败 全部未尝试")
        c.expectEqual(result.remainingLinks, urls, "查重失败 链接都留在输入框")
        c.expectEqual(result.stop, .deduplicationFailed(reason: "请求超时"), "查重失败 stop 原因")
        let text = result.displayText()
        c.expect(text.contains("查重没完成"), "文案说明查重没完成")
        c.expect(text.contains("没有向 115 发送任何链接"), "文案说明没有发送")
        c.expect(text.contains("未尝试 2 个"), "文案给出未尝试数")
        c.expect(!leaksAnyLink(text, urls), "查重失败 文案不泄露链接")
        c.expect(h.pageCalls.count == 2, "查重失败后立即停止，不再请求后面的 stat（实际 \(h.pageCalls.count) 次）")
    }

    // 4) 查重阶段登录失效
    @MainActor
    static func testDedupSessionExpired(_ c: Checker) async {
        print("== testDedupSessionExpired")
        let h = Harness()
        h.pageProvider = { _, _ in throw API115Error.sessionExpired }
        let result = await DownloadSubmissionRunner.run(urls: [Links.u1], cid: "0", startSession: h.currentSession, runtime: h.runtime())
        c.expectEqual(result.stop, .sessionExpired, "查重时登录失效 stop")
        c.expectEqual(h.addCalls, [], "查重时登录失效零提交")
        c.expectEqual(result.remainingLinks, [Links.u1], "查重时登录失效 链接留在输入框")
        c.expectEqual(result.unattemptedCount, 1, "查重时登录失效 未尝试 1 个")
        c.expect(DownloadSubmissionRunner.shouldLogout(after: result.stop, start: h.currentSession, current: h.currentSession),
                 "同一会话登录失效 → 应该登出")
    }

    // 5) 查重中途取消：每页 await 前后都检查，立刻停且零提交
    @MainActor
    static func testCancelDuringDedupStopsImmediately(_ c: Checker) async {
        print("== testCancelDuringDedupStopsImmediately")
        let h = Harness()
        let fullPage = (0..<50).map { DirectTask(id: "t\($0)", hash: String(format: "%040llx", UInt64($0 + 1))) }
        h.pageProvider = { _, _ in fullPage }
        h.afterPage = { stat, page in
            if stat == 12 && page == 1 { h.cancelled = true }
        }
        let urls = [Links.u1, Links.u2]
        let result = await DownloadSubmissionRunner.run(urls: urls, cid: "0", startSession: h.currentSession, runtime: h.runtime())
        c.expectEqual(h.pageCalls, ["12/1"], "取消后不再请求下一页/下一个 stat")
        c.expectEqual(h.addCalls, [], "取消后零提交")
        c.expectEqual(result.stop, .cancelled, "取消 stop")
        c.expectEqual(result.outcomes, [.unattempted(reason: "已取消"), .unattempted(reason: "已取消")], "取消 全部未尝试")
        c.expectEqual(result.remainingLinks, urls, "取消 链接原样留在输入框")
        c.expectEqual(result.duplicateCount, 0, "取消时不说查过重复")
    }

    // 6) 查重中途换账号：立刻停，零提交
    @MainActor
    static func testSessionSwitchDuringDedupStopsImmediately(_ c: Checker) async {
        print("== testSessionSwitchDuringDedupStopsImmediately")
        let h = Harness()
        let fullPage = (0..<50).map { DirectTask(id: "t\($0)", hash: String(format: "%040llx", UInt64($0 + 1))) }
        h.pageProvider = { _, _ in fullPage }
        h.afterPage = { stat, page in
            if stat == 12 && page == 2 { h.fingerprint = "session-B" }
        }
        let start = h.currentSession
        let result = await DownloadSubmissionRunner.run(urls: [Links.u1], cid: "0", startSession: start, runtime: h.runtime())
        c.expectEqual(h.pageCalls, ["12/1", "12/2"], "换账号后不再继续请求")
        c.expectEqual(h.addCalls, [], "换账号后零提交")
        c.expectEqual(result.stop, .sessionChanged, "换账号 stop")
        c.expectEqual(result.unattemptedCount, 1, "换账号 未尝试 1 个")
        c.expectEqual(result.remainingLinks, [Links.u1], "换账号 链接留在输入框")
        c.expect(!DownloadSubmissionRunner.shouldLogout(after: result.stop, start: start, current: h.currentSession),
                 "换账号不该登出")
    }

    // 7) 提交中途取消
    @MainActor
    static func testCancelBetweenAdds(_ c: Checker) async {
        print("== testCancelBetweenAdds")
        let h = Harness()
        h.afterAdd = { url in if url == Links.u1 { h.cancelled = true } }
        let urls = [Links.u1, Links.u2, Links.u3]
        let result = await DownloadSubmissionRunner.run(urls: urls, cid: "9", startSession: h.currentSession, runtime: h.runtime())
        c.expectEqual(h.addCalls, [Links.u1], "取消后不再提交下一条")
        c.expectEqual(result.outcomes, [
            .added(message: "已提交下载"),
            .unattempted(reason: "已取消"),
            .unattempted(reason: "已取消"),
        ], "取消后 outcomes")
        c.expectEqual(result.remainingLinks, [Links.u2, Links.u3], "取消后剩余链接按原顺序留在输入框")
        c.expectEqual(result.stop, .cancelled, "提交中途取消 stop")
        c.expectEqual(result.addedCount, 1, "取消前已成功的仍算成功")
    }

    // 8) 提交途中换账号，旧会话请求报 990001：算会话切换，不登出新账号
    @MainActor
    static func testSessionSwitchMidAddsWithOldSessionExpiry(_ c: Checker) async {
        print("== testSessionSwitchMidAddsWithOldSessionExpiry")
        let h = Harness()
        h.addProvider = { url in
            if url == Links.u2 {
                // 这条请求还在路上时换了账号，回来的却是旧会话的 990001
                h.fingerprint = "session-B"
                throw API115Error.sessionExpired
            }
            return "已提交下载"
        }
        let start = h.currentSession
        let urls = [Links.u1, Links.u2, Links.u3]
        let result = await DownloadSubmissionRunner.run(urls: urls, cid: "0", startSession: start, runtime: h.runtime())
        c.expectEqual(result.stop, .sessionChanged, "旧会话过期 + 已换账号 → 会话切换而不是登录失效")
        c.expectEqual(h.addCalls, [Links.u1, Links.u2], "第二条后停下，第三条不尝试")
        c.expectEqual(result.outcomes, [
            .added(message: "已提交下载"),
            .failed(reason: "登录已失效", uncertain: false),
            .unattempted(reason: "登录会话已切换"),
        ], "换账号场景 outcomes")
        c.expectEqual(result.remainingLinks, [Links.u2, Links.u3], "失败和未尝试都留在输入框")
        c.expect(!DownloadSubmissionRunner.shouldLogout(after: result.stop, start: start, current: h.currentSession),
                 "旧会话过期不能把新账号登出")
    }

    // 9) 同一会话登录失效（990001）：停在中途，但这条算失败可重试
    @MainActor
    static func testSessionExpiredMidAdds(_ c: Checker) async {
        print("== testSessionExpiredMidAdds")
        let h = Harness()
        h.addProvider = { url in
            if url == Links.u2 { throw API115Error.sessionExpired }
            return "已提交下载"
        }
        let start = h.currentSession
        let urls = [Links.u1, Links.u2, Links.u3]
        let result = await DownloadSubmissionRunner.run(urls: urls, cid: "0", startSession: start, runtime: h.runtime())
        c.expectEqual(result.stop, .sessionExpired, "登录失效 stop")
        c.expectEqual(h.addCalls, [Links.u1, Links.u2], "登录失效后不再尝试后面的链接")
        c.expectEqual(result.outcomes, [
            .added(message: "已提交下载"),
            .failed(reason: "登录已失效", uncertain: false),
            .unattempted(reason: "登录已失效"),
        ], "登录失效 outcomes")
        c.expectEqual(result.remainingLinks, [Links.u2, Links.u3], "登录失效 剩余链接留在输入框")
        c.expect(DownloadSubmissionRunner.shouldLogout(after: result.stop, start: start, current: h.currentSession),
                 "同一会话登录失效应该登出")
        let text = result.displayText()
        c.expect(text.contains("登录已失效"), "文案说明登录失效")
        c.expect(text.contains("第 2 个") && text.contains("第 3 个"), "文案用序号定位")
    }

    // 10) 输入内重复但前一条失败：后一条不能当"确认重复"删掉
    @MainActor
    static func testDuplicateOfFailedEarlierIsKept(_ c: Checker) async {
        print("== testDuplicateOfFailedEarlierIsKept")
        let h = Harness()
        h.addProvider = { _ in throw URLError(.notConnectedToInternet) }
        let urls = [Links.u1, Links.u1]
        let result = await DownloadSubmissionRunner.run(urls: urls, cid: "0", startSession: h.currentSession, runtime: h.runtime())
        c.expectEqual(h.addCalls, [Links.u1], "前一条失败，后一条相同链接只留不提交")
        c.expectEqual(result.outcomes, [
            .failed(reason: "网络不可用", uncertain: false),
            .unattempted(reason: "前一个相同链接未成功提交"),
        ], "相同链接失败后保留")
        c.expectEqual(result.remainingLinks, urls, "两条都留在输入框")
        c.expectEqual(result.duplicateCount, 0, "没确认重复就不算跳过")
        c.expectEqual(result.failedCount, 1, "failedCount")
        c.expectEqual(result.unattemptedCount, 1, "unattemptedCount")
    }

    // 11) 超时：可能已被 115 接受，标明不确定且不自动重试
    @MainActor
    static func testTimeoutIsUncertainAndNotRetried(_ c: Checker) async {
        print("== testTimeoutIsUncertainAndNotRetried")
        let h = Harness()
        h.addProvider = { _ in throw URLError(.timedOut) }
        let urls = [Links.u1, Links.u2]
        let result = await DownloadSubmissionRunner.run(urls: urls, cid: "0", startSession: h.currentSession, runtime: h.runtime())
        c.expectEqual(h.addCalls, [Links.u1, Links.u2], "超时后不自动重试，只继续后面的链接")
        c.expectEqual(result.outcomes, [
            .failed(reason: "请求超时", uncertain: true),
            .failed(reason: "请求超时", uncertain: true),
        ], "超时标记为不确定")
        c.expectEqual(result.stop, nil, "普通失败不阻断后续")
        let text = result.displayText()
        c.expect(text.contains("115 可能已收到这个任务"), "文案提示可能已被接受")
        c.expect(text.contains("不会自动重试"), "文案说明不会自动重试")
        c.expect(text.contains("第 1、2 个"), "同类原因按序号归并")
        c.expect(!leaksAnyLink(text, urls), "文案不泄露链接")
    }

    // 12) 全部重复
    @MainActor
    static func testAllDuplicates(_ c: Checker) async {
        print("== testAllDuplicates")
        let h = Harness()
        h.pageProvider = { stat, page in
            if stat == 12 && page == 1 { return [DirectTask(id: "1", hash: Links.hashA)] }
            return []
        }
        let urls = [Links.magnetA, Links.magnetAUpper]
        let result = await DownloadSubmissionRunner.run(urls: urls, cid: "0", startSession: h.currentSession, runtime: h.runtime())
        c.expectEqual(h.addCalls, [], "全部重复时不提交")
        c.expectEqual(result.outcomes, [.duplicate, .duplicate], "magnet hash 大小写不同也算重复")
        c.expectEqual(result.duplicateCount, 2, "duplicateCount")
        c.expect(result.isCleanSuccess, "全部重复是干净结果")
        c.expectEqual(result.remainingLinks, [], "全部重复时清空输入")
        c.expect(result.displayText().contains("成功 0 个，跳过重复 2 个，失败 0 个"), "汇总计数")
        c.expect(result.displayText().contains("没有重复提交"), "说明这些链接已存在")
        c.expect(!h.progress.contains(.adding(index: 1, total: 0)), "没有待提交项时不显示添加进度")
    }

    // 13) 普通 URL：path / query 大小写不同不能算重复；host / scheme 大小写不同要算重复；发给 115 的原文不变
    @MainActor
    static func testURLCaseIsNotModified(_ c: Checker) async {
        print("== testURLCaseIsNotModified")
        let h = Harness()
        let urls = [Links.u1, Links.u1PathLower, Links.u1QueryLower, Links.u1HostCase]
        let result = await DownloadSubmissionRunner.run(urls: urls, cid: "0", startSession: h.currentSession, runtime: h.runtime())
        c.expectEqual(result.outcomes, [
            .added(message: "已提交下载"),
            .added(message: "已提交下载"),
            .added(message: "已提交下载"),
            .duplicate,
        ], "path/query 大小写不同不算重复，scheme/host 大小写不同算重复")
        c.expectEqual(h.addCalls, [Links.u1, Links.u1PathLower, Links.u1QueryLower], "提交给 115 的 URL 原文大小写不变")
        c.expectEqual(result.remainingLinks, [], "都处理完清空输入")
    }

    // 14) magnet / ed2k 相等比较保持
    @MainActor
    static func testMagnetAndEd2kEquality(_ c: Checker) async {
        print("== testMagnetAndEd2kEquality")
        c.expectEqual(
            DownloadLinkNormalizer.keys(for: Links.magnetA),
            DownloadLinkNormalizer.keys(for: Links.magnetAUpper),
            "magnet hex 大小写等价"
        )
        // 32 位 base32 与 40 位 hex 等价
        let hex32 = "0123456789abcdef0123456789abcdef01234567"
        let base32 = "AERUKZ4JVPG66AJDIVTYTK6N54ASGRLH" // 解码后正好是上面那 20 字节
        let magnetHex = "magnet:?xt=urn:btih:\(hex32)"
        let magnetBase = "magnet:?xt=urn:btih:\(base32)"
        c.expectEqual(
            DownloadLinkNormalizer.keys(for: magnetHex),
            Set(["hash:" + hex32]),
            "hex magnet 的 key"
        )
        c.expectEqual(
            DownloadLinkNormalizer.keys(for: magnetBase).intersection(DownloadLinkNormalizer.keys(for: magnetHex)),
            Set(["hash:" + hex32]),
            "base32 magnet 与 hex magnet 命中同一个 hash key"
        )
        c.expectEqual(
            DownloadLinkNormalizer.keys(for: "magnet:?xt=urn:btih:\(hex32.uppercased())"),
            DownloadLinkNormalizer.keys(for: magnetHex),
            "hex 大小写等价"
        )
        // ed2k
        let ed2kLower = "ed2k://|file|name.mkv|123|0123456789ABCDEF0123456789ABCDEF|/"
        let ed2kUpper = "ed2k://|file|name.mkv|123|0123456789abcdef0123456789abcdef|/"
        c.expectEqual(DownloadLinkNormalizer.keys(for: ed2kLower), DownloadLinkNormalizer.keys(for: ed2kUpper), "ed2k hash 大小写等价")
        // 已有任务 hash 与 magnet 匹配
        let task = DirectTask(id: "x", hash: "0123456789ABCDEF0123456789ABCDEF01234567")
        c.expect(!DownloadLinkNormalizer.keys(for: task).isDisjoint(with: DownloadLinkNormalizer.keys(for: Links.magnetA)),
                 "任务 hash 与 magnet 命中")
        // 无 hash 的 magnet 退化成整串比较，不误判
        c.expect(DownloadLinkNormalizer.keys(for: "magnet:?dn=Foo").isDisjoint(with: DownloadLinkNormalizer.keys(for: "magnet:?dn=foo")),
                 "无 btih 的 magnet 不做大小写折叠")
    }

    // 15) 错误文案安全：不把 .message / .data 原文放进界面文字
    @MainActor
    static func testSafeErrorText(_ c: Checker) async {
        print("== testSafeErrorText")
        c.expectEqual(DownloadSubmissionErrorText.friendly(API115Error.message("链接 https://x.example/secret 无效")),
                      "115 拒绝了这次提交", ".message 不带原文")
        c.expectEqual(DownloadSubmissionErrorText.friendly(API115Error.data("新建任务响应异常（HTTP 200，12 字节，开头 7b2261）")),
                      "115 返回的响应异常", ".data 不带响应片段")
        c.expectEqual(DownloadSubmissionErrorText.friendly(API115Error.http(503)), "115 服务暂时不可用（HTTP 503）", "5xx 文案")
        c.expectEqual(DownloadSubmissionErrorText.friendly(API115Error.http(429)), "请求过于频繁（HTTP 429）", "429 文案")
        c.expectEqual(DownloadSubmissionErrorText.friendly(API115Error.http(403)), "115 返回 HTTP 403", "其它 HTTP 文案")
        c.expectEqual(DownloadSubmissionErrorText.friendly(API115Error.sessionExpired), "登录已失效", "sessionExpired 文案")
        c.expectEqual(DownloadSubmissionErrorText.friendly(URLError(.timedOut)), "请求超时", "超时文案")
        c.expectEqual(DownloadSubmissionErrorText.friendly(URLError(.networkConnectionLost)), "网络连接中断", "断网文案")
        c.expectEqual(DownloadSubmissionErrorText.friendly(CancellationError()), "请求已取消", "取消文案")
        c.expectEqual(DownloadSubmissionErrorText.friendly(NSError(domain: "x", code: 1)), "出现未知错误", "未知错误不带原文")
        c.expect(DownloadSubmissionErrorText.mayHaveBeenAccepted(URLError(.timedOut)), "超时算可能已接受")
        c.expect(DownloadSubmissionErrorText.mayHaveBeenAccepted(API115Error.data("x")), ".data 算可能已接受")
        c.expect(DownloadSubmissionErrorText.mayHaveBeenAccepted(API115Error.http(502)), "502 算可能已接受")
        c.expect(!DownloadSubmissionErrorText.mayHaveBeenAccepted(API115Error.http(403)), "403 不算已接受")
        c.expect(!DownloadSubmissionErrorText.mayHaveBeenAccepted(API115Error.message("x")), "明确拒绝不算已接受")

        // 端到端：服务端错误原文不出现在 summary
        let h = Harness()
        h.addProvider = { _ in throw API115Error.data("新建任务响应异常（HTTP 200，1180 字节，开头 7b2264617461）") }
        let result = await DownloadSubmissionRunner.run(urls: [Links.u1], cid: "0", startSession: h.currentSession, runtime: h.runtime())
        let text = result.displayText()
        c.expectNotContains(text, "字节", "summary 不含响应长度")
        c.expectNotContains(text, "7b22", "summary 不含响应 hex")
        c.expectEqual(result.outcomes, [.failed(reason: "115 返回的响应异常", uncertain: true)], "响应异常标为不确定")
        c.expect(!leaksAnyLink(text, [Links.u1]), "summary 不含链接")
    }

    // 16) 登出判断
    @MainActor
    static func testShouldLogout(_ c: Checker) async {
        print("== testShouldLogout")
        let start = DownloadSubmissionSession(isLoggedIn: true, fingerprint: "A")
        let same = DownloadSubmissionSession(isLoggedIn: true, fingerprint: "A")
        let other = DownloadSubmissionSession(isLoggedIn: true, fingerprint: "B")
        let loggedOut = DownloadSubmissionSession(isLoggedIn: false, fingerprint: "none")
        c.expect(DownloadSubmissionRunner.shouldLogout(after: .sessionExpired, start: start, current: same), "同会话失效 → 登出")
        c.expect(!DownloadSubmissionRunner.shouldLogout(after: .sessionExpired, start: start, current: other), "换了账号 → 不登出")
        c.expect(!DownloadSubmissionRunner.shouldLogout(after: .sessionExpired, start: start, current: loggedOut), "已经登出 → 不重复登出")
        c.expect(!DownloadSubmissionRunner.shouldLogout(after: .cancelled, start: start, current: same), "取消不登出")
        c.expect(!DownloadSubmissionRunner.shouldLogout(after: nil, start: start, current: same), "成功不登出")
        c.expect(!DownloadSubmissionRunner.shouldLogout(after: .sessionChanged, start: start, current: same), "会话切换不登出")
    }

    // 17) 进度文案
    @MainActor
    static func testProgressText(_ c: Checker) async {
        print("== testProgressText")
        c.expectEqual(DownloadSubmissionProgress.checkingDuplicates.text, "正在查重…", "查重文案")
        c.expectEqual(DownloadSubmissionProgress.adding(index: 2, total: 5).text, "正在添加 2/5…", "添加文案")
    }

    // MARK: - 独立复核补充

    // 18) 点"开始下载"之后、Task 真正开始之前就换了账号：一条请求都不能用旧会话发出去
    @MainActor
    static func testSessionSwitchWhileQueuedSendsNothing(_ c: Checker) async {
        print("== testSessionSwitchWhileQueuedSendsNothing")
        let h = Harness()
        let start = h.currentSession      // 点击那一刻拍下的快照（账号 A）
        h.fingerprint = "session-B"       // Task 还在排队，用户已经换了账号
        let urls = [Links.u1, Links.u2]
        let result = await DownloadSubmissionRunner.run(urls: urls, cid: "0", startSession: start, runtime: h.runtime())
        c.expectEqual(h.pageCalls, [], "排队期间换账号：查重请求一个都不发")
        c.expectEqual(h.addCalls, [], "排队期间换账号：提交请求一个都不发（不误用旧会话）")
        c.expectEqual(h.maxInFlight, 0, "排队期间换账号：没有任何在途请求")
        c.expectEqual(result.stop, .sessionChanged, "排队期间换账号 → 会话切换")
        c.expectEqual(result.outcomes, [
            .unattempted(reason: "登录会话已切换"),
            .unattempted(reason: "登录会话已切换"),
        ], "排队期间换账号：全部未尝试")
        c.expectEqual(result.remainingLinks, urls, "排队期间换账号：链接原样留在输入框")
        c.expect(!DownloadSubmissionRunner.shouldLogout(after: result.stop, start: start, current: h.currentSession),
                 "排队期间换账号不该把新账号登出")
    }

    // 19) 开始前就已经没登录 / 已被取消：不发任何请求
    @MainActor
    static func testStartGuards(_ c: Checker) async {
        print("== testStartGuards")
        let loggedOut = Harness()
        loggedOut.loggedIn = false
        let startLoggedOut = loggedOut.currentSession
        let r1 = await DownloadSubmissionRunner.run(urls: [Links.u1], cid: "0", startSession: startLoggedOut, runtime: loggedOut.runtime())
        c.expectEqual(r1.stop, .sessionExpired, "开始前没登录 → 登录失效")
        c.expectEqual(r1.outcomes, [.unattempted(reason: "登录已失效")], "开始前没登录：未尝试")
        c.expectEqual(loggedOut.pageCalls, [], "开始前没登录：不发请求")
        c.expectEqual(loggedOut.addCalls, [], "开始前没登录：不提交")
        c.expect(!DownloadSubmissionRunner.shouldLogout(after: r1.stop, start: startLoggedOut, current: startLoggedOut),
                 "本来就没登录，不再重复登出")

        let cancelled = Harness()
        cancelled.cancelled = true
        let r2 = await DownloadSubmissionRunner.run(urls: [Links.u1, Links.u2], cid: "0", startSession: cancelled.currentSession, runtime: cancelled.runtime())
        c.expectEqual(r2.stop, .cancelled, "开始前已取消 → 取消")
        c.expectEqual(cancelled.pageCalls, [], "开始前已取消：不发请求")
        c.expectEqual(cancelled.addCalls, [], "开始前已取消：不提交")
        c.expectEqual(r2.outcomes, [.unattempted(reason: "已取消"), .unattempted(reason: "已取消")], "开始前已取消：全部未尝试")
        c.expectEqual(r2.remainingLinks, [Links.u1, Links.u2], "开始前已取消：链接留在输入框")
    }

    // 20) 查重中途失败：就算前面的页里已经看到重复，也不能声称查过、更不能提交任何一条
    @MainActor
    static func testDedupIncompleteNeverClaimsDuplicates(_ c: Checker) async {
        print("== testDedupIncompleteNeverClaimsDuplicates")
        let h = Harness()
        let fullPage = (0..<50).map { i -> DirectTask in
            if i == 7 { return DirectTask(id: "hit", hash: Links.hashA) }
            return DirectTask(id: "t\(i)", hash: String(format: "%040llx", UInt64(i + 1)))
        }
        h.pageProvider = { stat, page in
            if stat == 12 && page == 1 { return fullPage }
            if stat == 12 && page == 2 { throw URLError(.networkConnectionLost) }
            return []
        }
        let urls = [Links.magnetA, Links.u1]
        let result = await DownloadSubmissionRunner.run(urls: urls, cid: "0", startSession: h.currentSession, runtime: h.runtime())
        c.expectEqual(h.pageCalls, ["12/1", "12/2"], "第 2 页失败后立刻停，不再翻后面的页或 stat")
        c.expectEqual(h.addCalls, [], "查重不完整时零提交")
        c.expectEqual(result.outcomes, [
            .unattempted(reason: "未提交"),
            .unattempted(reason: "未提交"),
        ], "第一页命中的重复也不能算确认重复")
        c.expectEqual(result.duplicateCount, 0, "查重不完整时不声称跳过重复")
        c.expectEqual(result.stop, .deduplicationFailed(reason: "网络连接中断"), "查重失败原因")
        c.expectEqual(result.remainingLinks, urls, "查重不完整时链接都留在输入框")
        let text = result.displayText()
        c.expect(text.contains("跳过重复 0 个"), "汇总里跳过重复为 0")
        c.expect(!text.contains("这些链接 115 里都已经有了"), "不冒充已经查过")
        c.expect(!leaksAnyLink(text, urls), "文案不泄露链接")
    }

    // 21) 查重阶段报错的归因：换账号 / 已登出 / 已取消
    @MainActor
    static func testDedupFailureAttribution(_ c: Checker) async {
        print("== testDedupFailureAttribution")
        // a) 990001 但账号已经换了 → 会话切换
        let a = Harness()
        a.pageProvider = { _, _ in
            a.fingerprint = "session-B"
            throw API115Error.sessionExpired
        }
        let startA = a.currentSession
        let ra = await DownloadSubmissionRunner.run(urls: [Links.u1], cid: "0", startSession: startA, runtime: a.runtime())
        c.expectEqual(ra.stop, .sessionChanged, "查重 990001 + 已换账号 → 会话切换")
        c.expectEqual(a.addCalls, [], "查重换账号后零提交")
        c.expectEqual(ra.remainingLinks, [Links.u1], "查重换账号后链接留在输入框")
        c.expect(!DownloadSubmissionRunner.shouldLogout(after: ra.stop, start: startA, current: a.currentSession),
                 "旧会话 990001 不登出新账号")

        // b) 回包失败时本地已经登出 → 归为登录失效，且不重复登出
        let b = Harness()
        b.pageProvider = { _, _ in
            b.loggedIn = false
            throw URLError(.notConnectedToInternet)
        }
        let startB = b.currentSession
        let rb = await DownloadSubmissionRunner.run(urls: [Links.u1], cid: "0", startSession: startB, runtime: b.runtime())
        c.expectEqual(rb.stop, .sessionExpired, "查重回包时已登出 → 登录失效")
        c.expectEqual(rb.unattemptedCount, 1, "已登出：全部未尝试")
        c.expect(!DownloadSubmissionRunner.shouldLogout(after: rb.stop, start: startB, current: b.currentSession),
                 "已登出就不再登出")
        c.expect(rb.displayText().contains("登录已失效"), "文案说明登录失效")

        // c) 报错的同时用户点了取消 → 归为取消
        let d = Harness()
        d.pageProvider = { _, _ in
            d.cancelled = true
            throw URLError(.timedOut)
        }
        let rd = await DownloadSubmissionRunner.run(urls: [Links.u1], cid: "0", startSession: d.currentSession, runtime: d.runtime())
        c.expectEqual(rd.stop, .cancelled, "查重报错 + 已取消 → 取消")
        c.expectEqual(rd.outcomes, [.unattempted(reason: "已取消")], "取消归因的未尝试原因")
        c.expectEqual(d.addCalls, [], "查重报错 + 取消：零提交")
    }

    // 22) 前面失败、后面相同链接：后一条既不发送也不删掉，其它链接继续
    @MainActor
    static func testDuplicateAfterFailuresKeepsOrder(_ c: Checker) async {
        print("== testDuplicateAfterFailuresKeepsOrder")
        let h = Harness()
        h.addProvider = { url in
            if url == Links.u2 { throw URLError(.notConnectedToInternet) }
            return "已提交下载"
        }
        let urls = [Links.u1, Links.u2, Links.u2, Links.u3]
        let result = await DownloadSubmissionRunner.run(urls: urls, cid: "0", startSession: h.currentSession, runtime: h.runtime())
        c.expectEqual(h.addCalls, [Links.u1, Links.u2, Links.u3], "失败的 u2 后面的相同 u2 不再发送，其它继续")
        c.expectEqual(result.outcomes, [
            .added(message: "已提交下载"),
            .failed(reason: "网络不可用", uncertain: false),
            .unattempted(reason: "前一个相同链接未成功提交"),
            .added(message: "已提交下载"),
        ], "失败那条与它后面相同链接的结局")
        c.expectEqual(result.remainingLinks, [Links.u2, Links.u2], "两条 u2 都留在输入框，顺序不变")
        c.expectEqual(result.duplicateCount, 0, "没确认重复就不算跳过")
        c.expectEqual(result.addedCount, 2, "其余继续提交成功")
        c.expectEqual(result.stop, nil, "普通失败不中断")
    }

    // 23) 超时那条后面的相同链接也不能当重复删掉；不自动重试
    @MainActor
    static func testUncertainEarlierDuplicateIsKept(_ c: Checker) async {
        print("== testUncertainEarlierDuplicateIsKept")
        let h = Harness()
        h.addProvider = { _ in throw URLError(.timedOut) }
        let urls = [Links.u1, Links.u1]
        let result = await DownloadSubmissionRunner.run(urls: urls, cid: "0", startSession: h.currentSession, runtime: h.runtime())
        c.expectEqual(h.addCalls, [Links.u1], "超时后既不自动重试，也不补发重复的那条")
        c.expectEqual(result.outcomes, [
            .failed(reason: "请求超时", uncertain: true),
            .unattempted(reason: "前一个相同链接未成功提交"),
        ], "超时那条后面的相同链接保留")
        c.expectEqual(result.remainingLinks, urls, "两条都留在输入框")
        c.expectEqual(result.stop, nil, "超时是普通失败，不中断后面的链接")
        let text = result.displayText()
        c.expect(text.contains("115 可能已收到这个任务"), "提示可能已被接受")
        c.expect(text.contains("不会自动重试"), "说明不会自动重试")
        c.expect(text.contains("这 2 个链接已留在输入框"), "说明两条都留在输入框")
        c.expect(!leaksAnyLink(text, urls), "文案不泄露链接")
    }

    // 24) 第一条成功后取消：剩下的（包括本可以判为重复的那条）都按原顺序原文留在输入框
    @MainActor
    static func testCancelAfterFirstSuccessKeepsRest(_ c: Checker) async {
        print("== testCancelAfterFirstSuccessKeepsRest")
        let h = Harness()
        h.afterAdd = { url in if url == Links.u1 { h.cancelled = true } }
        let urls = [Links.u1, Links.u2, Links.u3, Links.u1]
        let result = await DownloadSubmissionRunner.run(urls: urls, cid: "0", startSession: h.currentSession, runtime: h.runtime())
        c.expectEqual(h.addCalls, [Links.u1], "取消后不再发后面的请求")
        c.expectEqual(result.outcomes, [
            .added(message: "已提交下载"),
            .unattempted(reason: "已取消"),
            .unattempted(reason: "已取消"),
            .unattempted(reason: "已取消"),
        ], "取消后的结局")
        c.expectEqual(result.stop, .cancelled, "取消 stop")
        c.expectEqual(result.remainingLinks, [Links.u2, Links.u3, Links.u1], "剩下的按原顺序原文留在输入框（重复的那条也不丢）")
        c.expectEqual(result.duplicateCount, 0, "取消时不说已经跳过重复")
        c.expect(result.displayText().contains("第 2、3、4 个（已取消）"), "未尝试按序号归并")
    }

    // 25) 中途失败 + 取消：失败的在前面也不影响剩余顺序
    @MainActor
    static func testCancelAfterFailureKeepsRest(_ c: Checker) async {
        print("== testCancelAfterFailureKeepsRest")
        let h = Harness()
        let u4 = "https://cdn.example.com/e/f.mkv"
        h.addProvider = { url in
            if url == Links.u2 { throw URLError(.notConnectedToInternet) }
            return "已提交下载"
        }
        h.afterAdd = { url in if url == Links.u3 { h.cancelled = true } }
        let urls = [Links.u1, Links.u2, Links.u3, u4]
        let result = await DownloadSubmissionRunner.run(urls: urls, cid: "0", startSession: h.currentSession, runtime: h.runtime())
        c.expectEqual(h.addCalls, [Links.u1, Links.u2, Links.u3], "取消后不再发最后一条")
        c.expectEqual(result.outcomes, [
            .added(message: "已提交下载"),
            .failed(reason: "网络不可用", uncertain: false),
            .added(message: "已提交下载"),
            .unattempted(reason: "已取消"),
        ], "失败 + 取消的结局")
        c.expectEqual(result.stop, .cancelled, "取消 stop")
        c.expectEqual(result.remainingLinks, [Links.u2, u4], "失败的和没尝试的都留在输入框，顺序原文不变")
        c.expect(!result.isCleanSuccess, "取消不算干净结果")
        c.expectEqual(h.maxInFlight, 1, "全程串行")
    }

    // 26) 最后一条成功之后才发现会话变了：没有未结清的条目，不该报"已停止提交"
    @MainActor
    static func testSessionChangeAfterLastAddIsNotReportedAsStop(_ c: Checker) async {
        print("== testSessionChangeAfterLastAddIsNotReportedAsStop")
        let h = Harness()
        h.afterAdd = { url in if url == Links.u2 { h.fingerprint = "session-B" } }
        let start = h.currentSession
        let urls = [Links.u1, Links.u2]
        let result = await DownloadSubmissionRunner.run(urls: urls, cid: "0", startSession: start, runtime: h.runtime())
        c.expectEqual(h.addCalls, urls, "两条都提交成功")
        c.expectEqual(result.outcomes, [.added(message: "已提交下载"), .added(message: "已提交下载")], "两条都是成功")
        c.expectEqual(result.stop, nil, "全部已结清时不报中途停止")
        c.expect(result.isCleanSuccess, "全部成功算干净结果")
        c.expectEqual(result.remainingLinks, [], "输入框清空")
        let text = result.displayText()
        c.expect(!text.contains("已停止提交"), "不出现误导性的“已停止提交”")
        c.expect(!text.contains("登录会话已切换"), "不出现误导性的会话切换提示")
        c.expect(text.hasPrefix("成功 2 个，跳过重复 0 个，失败 0 个"), "汇总照常给出成功数")
    }

    // 27) 最后一条失败之后再发现会话变了：还有失败链接要重试，仍然报告会话切换
    @MainActor
    static func testSessionChangeAfterLastAddFailureStillReportsStop(_ c: Checker) async {
        print("== testSessionChangeAfterLastAddFailureStillReportsStop")
        let h = Harness()
        h.addProvider = { url in
            if url == Links.u2 {
                h.fingerprint = "session-B"
                throw URLError(.notConnectedToInternet)
            }
            return "已提交下载"
        }
        let start = h.currentSession
        let result = await DownloadSubmissionRunner.run(urls: [Links.u1, Links.u2], cid: "0", startSession: start, runtime: h.runtime())
        c.expectEqual(result.outcomes, [
            .added(message: "已提交下载"),
            .failed(reason: "网络不可用", uncertain: false),
        ], "失败那条记失败，成功那条保留")
        c.expectEqual(result.stop, .sessionChanged, "还有失败链接时仍报告会话切换")
        c.expectEqual(result.remainingLinks, [Links.u2], "失败的链接留在输入框")
        c.expect(result.displayText().contains("登录会话已切换"), "文案说明会话切换")
        c.expect(!DownloadSubmissionRunner.shouldLogout(after: result.stop, start: start, current: h.currentSession),
                 "会话切换不登出")
    }

    // 28) 服务端返回的成功提示（可能含链接）不进界面摘要
    @MainActor
    static func testServerSuccessMessageNotShown(_ c: Checker) async {
        print("== testServerSuccessMessageNotShown")
        let serverNote = "已添加：https://leak.example.com/secret?Cookie=SID"
        let h = Harness()
        h.addProvider = { _ in serverNote }
        let urls = [Links.u1]
        let result = await DownloadSubmissionRunner.run(urls: urls, cid: "0", startSession: h.currentSession, runtime: h.runtime())
        c.expectEqual(result.outcomes, [.added(message: serverNote)], "服务端 message 只留在内存里")
        let text = result.displayText()
        c.expectNotContains(text, "leak.example.com", "成功摘要不含服务端原文里的链接")
        c.expectNotContains(text, "Cookie", "成功摘要不含 Cookie 字样")
        c.expectNotContains(text, "SID", "成功摘要不含 Cookie 值")
        c.expect(!leaksAnyLink(text, urls), "成功摘要不泄露输入链接")
        c.expect(text.hasPrefix("成功 1 个，跳过重复 0 个，失败 0 个"), "成功摘要只报计数")
    }

    // 29) 5xx 算"可能已收到"，4xx 算明确失败；两者都是普通失败，继续后面的链接
    @MainActor
    static func testServerErrorIsUncertainAndContinues(_ c: Checker) async {
        print("== testServerErrorIsUncertainAndContinues")
        let h = Harness()
        h.addProvider = { url in
            if url == Links.u1 { throw API115Error.http(503) }
            if url == Links.u2 { throw API115Error.http(403) }
            return "已提交下载"
        }
        let urls = [Links.u1, Links.u2, Links.u3]
        let result = await DownloadSubmissionRunner.run(urls: urls, cid: "0", startSession: h.currentSession, runtime: h.runtime())
        c.expectEqual(h.addCalls, urls, "5xx / 4xx 都是普通失败，继续后面的链接，每条只发一次")
        c.expectEqual(result.outcomes, [
            .failed(reason: "115 服务暂时不可用（HTTP 503）", uncertain: true),
            .failed(reason: "115 返回 HTTP 403", uncertain: false),
            .added(message: "已提交下载"),
        ], "状态码分类")
        c.expectEqual(result.stop, nil, "普通失败不中断")
        let text = result.displayText()
        c.expect(text.contains("第 1 个（115 服务暂时不可用（HTTP 503），115 可能已收到这个任务"), "5xx 带“可能已收到”提示")
        c.expect(text.contains("第 2 个（115 返回 HTTP 403）"), "4xx 是确定失败，不带“可能已收到”")
        c.expect(!leaksAnyLink(text, urls), "不泄露链接")
    }

    // 30) URL 规范化的边界：只折叠 scheme / host，其余原样；解析不了的退回整串比较
    @MainActor
    static func testURLIdentityEdges(_ c: Checker) async {
        print("== testURLIdentityEdges")
        c.expectEqual(DownloadLinkNormalizer.urlIdentity("HTTPS://Example.COM:8443/Path/File.MP4?Q=Ab&R=cd#Frag"),
                      "https://example.com:8443/Path/File.MP4?Q=Ab&R=cd#Frag",
                      "scheme / host 小写，端口 / path / query / fragment 原样")
        c.expectEqual(DownloadLinkNormalizer.urlIdentity("https://example.com/A%2Fb?X=%7e"),
                      "https://example.com/A%2Fb?X=%7e", "百分号编码的写法本身不被改写")
        c.expectEqual(DownloadLinkNormalizer.urlIdentity("not a url"), "not a url", "解析不了的链接原样比较")
        c.expectEqual(DownloadLinkNormalizer.urlIdentity("magnet:?dn=Foo"), "magnet:?dn=Foo", "没有 host 的链接原样比较")
        c.expect(DownloadLinkNormalizer.keys(for: "https://example.com/Path?a=1#A").isDisjoint(
            with: DownloadLinkNormalizer.keys(for: "https://example.com/Path?a=1#a")), "fragment 大小写区分")
        c.expect(DownloadLinkNormalizer.keys(for: "https://example.com:8443/Path").isDisjoint(
            with: DownloadLinkNormalizer.keys(for: "https://example.com/Path")), "端口不同不算重复")
        c.expectEqual(DownloadLinkNormalizer.keys(for: "https://example.com/Path"),
                      DownloadLinkNormalizer.keys(for: "HTTPS://EXAMPLE.COM/Path"), "scheme / host 大小写等价")
        c.expect(DownloadLinkNormalizer.keys(for: "https://example.com/Path?A=1").isDisjoint(
            with: DownloadLinkNormalizer.keys(for: "https://example.com/Path?a=1")), "query 大小写区分")
        c.expect(DownloadLinkNormalizer.keys(for: "https://example.com/a").isDisjoint(
            with: DownloadLinkNormalizer.keys(for: "https://example.com/A")), "path 大小写区分")
        c.expectEqual(DownloadLinkNormalizer.keys(for: DirectTask(id: "x", hash: "   ")), Set<String>(),
                      "没有 hash 的任务不产生查重 key")
        c.expectEqual(DownloadLinkNormalizer.keys(for: "MAGNET:?XT=URN:BTIH:\(Links.hashA.uppercased())"),
                      DownloadLinkNormalizer.keys(for: Links.magnetA), "magnet 前缀 / 参数大小写不影响 hash 比较")
        c.expectEqual(DownloadLinkNormalizer.keys(for: "  \(Links.magnetA)  "),
                      DownloadLinkNormalizer.keys(for: Links.magnetA), "首尾空白不影响比较")
        c.expectEqual(DownloadLinkNormalizer.keys(for: "ED2K://|file|name.mkv|123|0123456789ABCDEF0123456789ABCDEF|/"),
                      DownloadLinkNormalizer.keys(for: "ed2k://|file|name.mkv|123|0123456789abcdef0123456789abcdef|/"),
                      "ed2k 前缀大小写与 hash 大小写都等价")
    }

    // 31) 分页边界：不足 50 条就是最后一页，每个 stat 只请求第 1 页
    @MainActor
    static func testDedupPageBoundary(_ c: Checker) async {
        print("== testDedupPageBoundary")
        let h = Harness()
        let almostFull = (0..<49).map { DirectTask(id: "t\($0)", hash: String(format: "%040llx", UInt64($0 + 1))) }
        h.pageProvider = { _, _ in almostFull }
        let result = await DownloadSubmissionRunner.run(urls: [Links.u1], cid: "0", startSession: h.currentSession, runtime: h.runtime())
        c.expectEqual(h.pageCalls, ["12/1", "11/1", "9/1"], "每页不足 50 条时各 stat 只请求第 1 页")
        c.expectEqual(h.addCalls, [Links.u1], "正常提交")
        c.expectEqual(result.outcomes, [.added(message: "已提交下载")], "正常成功")
        c.expectEqual(h.maxInFlight, 1, "串行")
    }
}
