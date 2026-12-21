import Foundation

// MARK: - 云下载提交的进度 / 结果模型
//
// 这里放「提交一批链接」的调度逻辑：谁被跳过、谁失败、谁没尝试、什么时候停。
// 约束：
//   * 不新增任何 115 请求并发：查重仍然逐页串行，提交仍然逐个串行（网络请求由调用方注入的闭包发起）。
//   * 界面文字不出现链接内容 / Cookie / 服务端原始响应，只用序号、计数和按错误类型归纳的原因。
//   * 查重不完整时不冒充"查过了"，宁可整体不发并在界面上说明。

/// 提交过程中反馈给界面的阶段
enum DownloadSubmissionProgress: Equatable {
    /// 正在读取 115 已有任务做查重
    case checkingDuplicates
    /// 正在提交第 index 个（从 1 开始）/ 共 total 个
    case adding(index: Int, total: Int)

    /// 界面文案
    var text: String {
        switch self {
        case .checkingDuplicates:
            return "正在查重…"
        case .adding(let index, let total):
            return "正在添加 \(index)/\(total)…"
        }
    }
}

/// 单条链接的结局
enum DownloadLinkOutcome: Equatable {
    /// 已成功提交（message 是 115 返回的提示，仅保存在内存，不展示原文）
    case added(message: String)
    /// 确认重复：115 已有，或与输入里已被成功提交的链接相同 —— 不再发送，并从输入框移除
    case duplicate
    /// 提交失败 —— 留在输入框可重试；uncertain 表示"115 可能已经收到"
    case failed(reason: String, uncertain: Bool)
    /// 没尝试提交 —— 原样留在输入框
    case unattempted(reason: String)

    /// 是否已经有确定结局、可以从输入框移除
    var isSettled: Bool {
        switch self {
        case .added, .duplicate: return true
        case .failed, .unattempted: return false
        }
    }
}

/// 中途停止的原因
enum DownloadSubmissionStop: Equatable {
    /// 用户点了取消
    case cancelled
    /// 登录失效（990001 / 已退出登录）
    case sessionExpired
    /// 中途切换了登录会话（换账号或重新登录）
    case sessionChanged
    /// 查重没能完成：一条都没有发出去
    case deduplicationFailed(reason: String)

    /// 界面上的一句话解释
    var sentence: String? {
        switch self {
        case .cancelled:
            return "已取消，后面的链接没有提交。"
        case .sessionExpired:
            return "登录已失效，已停止提交，请重新扫码登录。"
        case .sessionChanged:
            return "登录会话已切换，已停止提交。"
        case .deduplicationFailed(let reason):
            return "查重没完成（\(reason)），为避免重复提交，没有向 115 发送任何链接。"
        }
    }

    /// 未尝试链接的简短原因
    var itemReason: String {
        switch self {
        case .cancelled:
            return "已取消"
        case .sessionExpired:
            return "登录已失效"
        case .sessionChanged:
            return "登录会话已切换"
        case .deduplicationFailed:
            return "未提交"
        }
    }
}

/// 一次提交的完整结果
struct DownloadSubmissionResult: Equatable {
    /// 输入里的链接，保持原顺序与原样（不改变任何大小写）
    let urls: [String]
    /// 与 urls 一一对应
    let outcomes: [DownloadLinkOutcome]
    /// 中途停止的原因（nil 表示全部尝试完了）
    let stop: DownloadSubmissionStop?

    var addedCount: Int {
        outcomes.reduce(0) { count, outcome in
            if case .added = outcome { return count + 1 }
            return count
        }
    }

    var duplicateCount: Int {
        outcomes.reduce(0) { count, outcome in
            if case .duplicate = outcome { return count + 1 }
            return count
        }
    }

    var failedCount: Int {
        outcomes.reduce(0) { count, outcome in
            if case .failed = outcome { return count + 1 }
            return count
        }
    }

    var unattemptedCount: Int {
        outcomes.reduce(0) { count, outcome in
            if case .unattempted = outcome { return count + 1 }
            return count
        }
    }

    /// 需要留在输入框里的链接（失败 + 未尝试），顺序与原文都不变
    var remainingLinks: [String] {
        var out: [String] = []
        out.reserveCapacity(urls.count)
        for (url, outcome) in zip(urls, outcomes) where !outcome.isSettled {
            out.append(url)
        }
        return out
    }

    /// 是否干净收尾：没有失败、没有未尝试、也没中途停止
    var isCleanSuccess: Bool {
        stop == nil && failedCount == 0 && unattemptedCount == 0
    }

    /// 把同类原因归并，按首次出现顺序拼成「第 N、M 个（原因）」
    static func described(_ items: [(index: Int, text: String)]) -> String {
        var order: [String] = []
        var indicesByText: [String: [Int]] = [:]
        for item in items {
            if indicesByText[item.text] == nil { order.append(item.text) }
            indicesByText[item.text, default: []].append(item.index)
        }
        return order.map { text in
            let numbers = (indicesByText[text] ?? []).map(String.init).joined(separator: "、")
            return "第 \(numbers) 个（\(text)）"
        }.joined(separator: "；")
    }

    /// 界面上展示的完整反馈：成功 / 跳过重复 / 失败数 + 停止原因 + 按序号定位的明细（不含链接内容）
    func displayText() -> String {
        var parts: [String] = [
            "成功 \(addedCount) 个",
            "跳过重复 \(duplicateCount) 个",
            "失败 \(failedCount) 个",
        ]
        if unattemptedCount > 0 {
            parts.append("未尝试 \(unattemptedCount) 个")
        }
        var lines: [String] = [parts.joined(separator: "，")]

        if let stop, let sentence = stop.sentence {
            lines.append(sentence)
        }

        var failures: [(index: Int, text: String)] = []
        var unattempted: [(index: Int, text: String)] = []
        for (offset, outcome) in outcomes.enumerated() {
            let position = offset + 1
            switch outcome {
            case .added, .duplicate:
                break
            case let .failed(reason, uncertain):
                let text = uncertain
                    ? "\(reason)，115 可能已收到这个任务，请先到任务列表确认后再重试，不会自动重试"
                    : reason
                failures.append((position, text))
            case let .unattempted(reason):
                unattempted.append((position, reason))
            }
        }
        if !failures.isEmpty {
            lines.append("失败：" + Self.described(failures))
        }
        if !unattempted.isEmpty {
            lines.append("未尝试：" + Self.described(unattempted))
        }

        if !remainingLinks.isEmpty {
            lines.append("这 \(remainingLinks.count) 个链接已留在输入框，可修改后重试。")
        } else if isCleanSuccess && addedCount == 0 && duplicateCount > 0 {
            lines.append("这些链接 115 里都已经有了，没有重复提交。")
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - 会话快照

/// 提交开始时拍下的登录会话快照，只用来发现中途失效 / 切换
struct DownloadSubmissionSession: Equatable {
    let isLoggedIn: Bool
    /// 会话指纹（由调用方传入，仅用于比较，不展示、不记录）
    let fingerprint: String

    init(isLoggedIn: Bool, fingerprint: String) {
        self.isLoggedIn = isLoggedIn
        self.fingerprint = fingerprint
    }

    /// 只看"是不是同一个登录会话"
    func isSameSession(as other: DownloadSubmissionSession) -> Bool {
        isLoggedIn == other.isLoggedIn && fingerprint == other.fingerprint
    }
}

// MARK: - 查重计划（纯本地计算）

/// 把输入链接分成"115 已有 / 输入内重复 / 待提交"三类，不发任何请求
enum DownloadLinkPlanner {
    enum Plan: Equatable {
        /// 115 已有这个任务 → 确认重复，不发送
        case duplicateExisting
        /// 与输入里较早的一条"待提交"链接相同 → 前面的提交成功后它才算确认重复
        case duplicateOfEarlier
        /// 需要提交
        case candidate
    }

    struct Entry: Equatable {
        let url: String
        let plan: Plan
        let keys: Set<String>
    }

    /// 保持输入顺序；与 115 已有任务的比较沿用 v1.7.7 的 DownloadLinkNormalizer 口径。
    static func plan(urls: [String], existingKeys: Set<String>) -> [Entry] {
        var seen = Set<String>()
        var entries: [Entry] = []
        entries.reserveCapacity(urls.count)
        for url in urls {
            let keys = DownloadLinkNormalizer.keys(for: url)
            if !keys.isDisjoint(with: existingKeys) {
                entries.append(Entry(url: url, plan: .duplicateExisting, keys: keys))
            } else if !keys.isDisjoint(with: seen) {
                entries.append(Entry(url: url, plan: .duplicateOfEarlier, keys: keys))
            } else {
                seen.formUnion(keys)
                entries.append(Entry(url: url, plan: .candidate, keys: keys))
            }
        }
        return entries
    }
}

// MARK: - 错误分类与安全文案

enum DownloadSubmissionErrorText {
    /// 是否属于"登录失效"（990001）
    static func isSessionExpired(_ error: Error) -> Bool {
        if let api = error as? API115Error, case .sessionExpired = api { return true }
        return false
    }

    /// 请求发出去之后有没有拿到确定答复：是的话 115 可能已经建好任务，不能当普通失败去自动重试
    static func mayHaveBeenAccepted(_ error: Error) -> Bool {
        if let api = error as? API115Error {
            switch api {
            case .data:
                // 响应解析不了 / 没收到响应：服务端到底收没收到不知道
                return true
            case .http(let code):
                return (500...599).contains(code)
            case .message, .sessionExpired:
                return false
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .networkConnectionLost, .badServerResponse:
                return true
            default:
                return false
            }
        }
        return false
    }

    /// 按现有错误类型给出易懂且**不含敏感内容**的提示：
    /// 不带服务端/响应原文（可能含链接或响应内容），只说明是哪一类问题。
    static func friendly(_ error: Error) -> String {
        if let api = error as? API115Error {
            switch api {
            case .sessionExpired:
                return "登录已失效"
            case .http(let code):
                switch code {
                case 429:
                    return "请求过于频繁（HTTP 429）"
                case 500...599:
                    return "115 服务暂时不可用（HTTP \(code)）"
                default:
                    return "115 返回 HTTP \(code)"
                }
            case .message:
                // 115 明确拒绝了这次提交（服务端原文不展示）
                return "115 拒绝了这次提交"
            case .data:
                // 响应格式异常 / 没收到响应（响应内容不展示）
                return "115 返回的响应异常"
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut:
                return "请求超时"
            case .notConnectedToInternet:
                return "网络不可用"
            case .networkConnectionLost:
                return "网络连接中断"
            case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost:
                return "连不上 115 服务器"
            case .cancelled:
                return "请求已取消"
            default:
                return "网络错误（\(urlError.code.rawValue)）"
            }
        }
        if error is CancellationError { return "请求已取消" }
        return "出现未知错误"
    }
}

// MARK: - 提交运行时依赖

/// 一次提交用到的外部依赖。网络请求全部由这些闭包**串行**发起（查重逐页、提交逐个）。
@MainActor
struct DownloadSubmissionRuntime {
    /// 当前登录会话快照（用来发现中途失效 / 切换）
    var session: () -> DownloadSubmissionSession
    /// 用户是否请求取消
    var isCancelled: () -> Bool
    /// 进度回调（"正在查重" / "正在添加 N/M"）
    var onProgress: (DownloadSubmissionProgress) -> Void
    /// 读取 115 已有任务的一页（stat: 12 进行中 / 11 已完成 / 9 失败；page 从 1 开始）。
    /// 失败要抛出，不能悄悄当成"没有重复"。
    var fetchTasksPage: (_ stat: Int, _ page: Int) async throws -> [DirectTask]
    /// 提交单个链接，返回 115 的提示文案
    var addTask: (_ url: String, _ cid: String) async throws -> String
}

// MARK: - 提交调度

@MainActor
enum DownloadSubmissionRunner {
    /// 查重范围与 v1.7.7 保持一致：进行中 12 / 已完成 11 / 失败 9，各最多 10 页
    static let dedupStats = [12, 11, 9]
    static let dedupMaxPages = 10
    /// 115 每页返回 50 条（API115.tasks 的 page_size），不足 50 条说明是最后一页
    static let dedupPageSize = 50

    /// 逐个提交（不并发、不自动重试）。
    /// 普通单项失败继续后面的链接；登录失效 / 会话切换 / 取消则立刻停下，
    /// 未尝试的链接原样留在输入框。
    /// - Parameter startSession: 点"开始下载"时拍下的会话快照（不会在 Task 真正开始后重新拍，
    ///   这样排队期间换了账号也能立刻发现并停止）。
    static func run(
        urls: [String],
        cid: String,
        startSession: DownloadSubmissionSession,
        runtime: DownloadSubmissionRuntime
    ) async -> DownloadSubmissionResult {
        // 还没开始就已经没登录 / 已经被取消
        if !startSession.isLoggedIn {
            return allUnattempted(urls: urls, stop: .sessionExpired)
        }
        if runtime.isCancelled() {
            return allUnattempted(urls: urls, stop: .cancelled)
        }

        // 1) 查重：逐页串行；每页 await 前后都检查取消 / 会话，命中就立刻停，一条都不提交
        runtime.onProgress(.checkingDuplicates)
        var existingKeys = Set<String>()
        for stat in dedupStats {
            var page = 1
            while page <= dedupMaxPages {
                if let pending = pendingStop(runtime: runtime, start: startSession) {
                    return allUnattempted(urls: urls, stop: pending)
                }
                let list: [DirectTask]
                do {
                    list = try await runtime.fetchTasksPage(stat, page)
                } catch {
                    let stop = stopAfterDedupFailure(error: error, runtime: runtime, start: startSession)
                    // 查重没完成：一条都不发，也绝不声称"查过了"
                    return DownloadSubmissionResult(
                        urls: urls,
                        outcomes: urls.map { _ in .unattempted(reason: stop.itemReason) },
                        stop: stop
                    )
                }
                // await 回来后立刻再看一眼：用户可能刚点了取消，账号可能刚被换掉
                if let pending = pendingStop(runtime: runtime, start: startSession) {
                    return allUnattempted(urls: urls, stop: pending)
                }
                for task in list {
                    existingKeys.formUnion(DownloadLinkNormalizer.keys(for: task))
                }
                if list.count < dedupPageSize { break }
                page += 1
            }
        }

        // 2) 本地分拣（不发请求）
        let entries = DownloadLinkPlanner.plan(urls: urls, existingKeys: existingKeys)
        let totalToAdd = entries.filter { $0.plan == .candidate }.count

        var outcomes: [DownloadLinkOutcome?] = Array(repeating: nil, count: urls.count)
        var sentKeys = Set<String>()
        var attempted = 0

        func finish(from index: Int, stop: DownloadSubmissionStop) -> DownloadSubmissionResult {
            var final = outcomes
            if index < urls.count {
                for i in index..<urls.count where final[i] == nil {
                    final[i] = .unattempted(reason: stop.itemReason)
                }
            }
            let resolved = final.map { $0 ?? .unattempted(reason: stop.itemReason) }
            return DownloadSubmissionResult(urls: urls, outcomes: resolved, stop: stop)
        }

        for (index, entry) in entries.enumerated() {
            switch entry.plan {
            case .duplicateExisting:
                // 确认重复：不发送，并从输入框移除
                outcomes[index] = .duplicate

            case .duplicateOfEarlier:
                if !entry.keys.isDisjoint(with: sentKeys) {
                    outcomes[index] = .duplicate
                } else {
                    // 前面那条相同链接没能成功提交（失败 / 被取消 / 没尝试），
                    // 所以不能把它当"确认重复"删掉，原样留在输入框
                    outcomes[index] = .unattempted(reason: "前一个相同链接未成功提交")
                }

            case .candidate:
                if let pending = pendingStop(runtime: runtime, start: startSession) {
                    return finish(from: index, stop: pending)
                }
                attempted += 1
                runtime.onProgress(.adding(index: attempted, total: totalToAdd))
                do {
                    let note = try await runtime.addTask(entry.url, cid)
                    outcomes[index] = .added(message: note)
                    sentKeys.formUnion(entry.keys)
                } catch {
                    let current = runtime.session()
                    if DownloadSubmissionErrorText.isSessionExpired(error) {
                        // 这条请求用的是开始时拍下的会话；如果用户已经换了账号 / 重新登录，
                        // 这是旧会话的过期错误，不能把新账号登出
                        outcomes[index] = .failed(
                            reason: DownloadSubmissionErrorText.friendly(error),
                            uncertain: false
                        )
                        let stop: DownloadSubmissionStop
                        if !current.isLoggedIn {
                            stop = .sessionExpired
                        } else if current.isSameSession(as: startSession) {
                            stop = .sessionExpired
                        } else {
                            stop = .sessionChanged
                        }
                        return finish(from: index + 1, stop: stop)
                    }
                    // 普通单项失败：记下来，继续后面的链接，不自动重试
                    outcomes[index] = .failed(
                        reason: DownloadSubmissionErrorText.friendly(error),
                        uncertain: DownloadSubmissionErrorText.mayHaveBeenAccepted(error)
                    )
                    // 失败之后再看一眼：会话失效 / 换账号 / 用户取消就停下
                    if let pending = pendingStop(runtime: runtime, start: startSession) {
                        return finish(from: index + 1, stop: pending)
                    }
                }
            }
        }

        let resolved = outcomes.map { $0 ?? .unattempted(reason: "未提交") }

        // 最后一条提交完之后，再确认一次会话有没有变（换账号 / 掉线）。
        // 只有在还有没结清的条目（失败 / 未尝试）时才算"中途停止"：
        // 全部已经成功 / 确认重复时，会话变化没有造成任何实际影响，
        // 不该在界面上报"已停止提交"（这句话和结果里的成功数自相矛盾）。
        let finalSession = runtime.session()
        let hasUnsettled = resolved.contains { !$0.isSettled }
        if hasUnsettled {
            if !finalSession.isLoggedIn {
                return DownloadSubmissionResult(urls: urls, outcomes: resolved, stop: .sessionExpired)
            }
            if !finalSession.isSameSession(as: startSession) {
                return DownloadSubmissionResult(urls: urls, outcomes: resolved, stop: .sessionChanged)
            }
        }
        return DownloadSubmissionResult(urls: urls, outcomes: resolved, stop: nil)
    }

    /// 收到结果后要不要登出：只有"登录失效"、并且当前会话仍是提交开始时那一个时才登出。
    /// 旧会话报的 990001 不能把中途新登录的账号登出。
    static func shouldLogout(
        after stop: DownloadSubmissionStop?,
        start: DownloadSubmissionSession,
        current: DownloadSubmissionSession
    ) -> Bool {
        guard stop == .sessionExpired else { return false }
        return current.isLoggedIn && current.isSameSession(as: start)
    }

    /// 全部未尝试（还没发出过任何提交请求）
    private static func allUnattempted(urls: [String], stop: DownloadSubmissionStop) -> DownloadSubmissionResult {
        DownloadSubmissionResult(
            urls: urls,
            outcomes: urls.map { _ in .unattempted(reason: stop.itemReason) },
            stop: stop
        )
    }

    /// 进入下一个动作前，是否该停下来（取消 / 登录失效 / 会话切换）
    private static func pendingStop(
        runtime: DownloadSubmissionRuntime,
        start: DownloadSubmissionSession
    ) -> DownloadSubmissionStop? {
        if runtime.isCancelled() { return .cancelled }
        let current = runtime.session()
        if !current.isLoggedIn { return .sessionExpired }
        if !current.isSameSession(as: start) { return .sessionChanged }
        return nil
    }

    /// 查重失败时归因：能明确是哪一类问题就给哪一类，其余归为"查重没完成"
    private static func stopAfterDedupFailure(
        error: Error,
        runtime: DownloadSubmissionRuntime,
        start: DownloadSubmissionSession
    ) -> DownloadSubmissionStop {
        if DownloadSubmissionErrorText.isSessionExpired(error) {
            let current = runtime.session()
            if current.isLoggedIn && !current.isSameSession(as: start) { return .sessionChanged }
            return .sessionExpired
        }
        let current = runtime.session()
        if !current.isLoggedIn { return .sessionExpired }
        if !current.isSameSession(as: start) { return .sessionChanged }
        if runtime.isCancelled() { return .cancelled }
        return .deduplicationFailed(reason: DownloadSubmissionErrorText.friendly(error))
    }
}
