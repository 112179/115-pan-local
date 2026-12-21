import Foundation

// MARK: - 完成检测（纯逻辑）
//
// 只在“前台真实观测到的状态变化”上做判断：
// 1. 首次观察到一批任务时只建立基线，绝不把历史任务当成“刚刚完成”；
// 2. 从进行中（未完成）变成 100% —— 直接观测到完成；
// 3. 任务从进行中列表里消失 —— 不能断言完成，只能作为“待验证”；
//    必须再拿到“进度 100%”或“出现在已完成(stat=11)列表里”的证据才算完成；
// 4. 没被观测过的任务（第一次拉到已完成列表里的旧历史任务）不会产生事件。

struct KnownTaskState: Equatable {
    var percent: Double
    /// 是否已经见过它完成（100% 或出现在已完成列表）
    var sawFinished: Bool
}

struct CompletionEvent: Equatable {
    let key: String
    let storeKey: String
    let name: String
    /// 115 返回的真实完成时间（0 表示服务端没给）
    let finishTime: Int
    /// true = 通过 stat=11 已完成列表验证；false = 直接看到 percent >= 100
    let validatedByCompletedList: Bool
}

struct CompletionTracker {
    private(set) var known: [String: KnownTaskState] = [:]
    /// 是否已经建立过基线（观测过至少一次数据）
    private(set) var hasBaseline = false
    /// 未完成时被观测过、后来从进行中列表消失的 key（待验证，不是完成）
    private(set) var pendingVerification: Set<String> = []

    mutating func reset() {
        known = [:]
        pendingVerification = []
        hasBaseline = false
    }

    func wasKnownUnfinished(_ key: String) -> Bool {
        guard let state = known[key] else { return false }
        return !state.sawFinished
    }

    /// 观察一批从服务端拿到的任务。
    /// - Parameters:
    ///   - stat: 这批数据来自哪个列表（12 进行中 / 11 已完成 / 9 失败）
    ///   - authoritative: 这批数据是否代表“该列表完整结果”（用于判断消失，仅作标记）
    /// - Returns: 本次观测新确认完成的任务（首次基线观测不会返回任何事件）
    ///   - completeListing: false 表示这只是列表的一部分（如加载下一页），不要据此把其它任务标成“消失待验证”
    mutating func observe<T: TaskRecord>(_ items: [T], stat: Int, completeListing: Bool = true) -> [CompletionEvent] {
        let firstObservation = !hasBaseline
        var events: [CompletionEvent] = []
        var eventKeys = Set<String>()
        var present = Set<String>()

        for task in items {
            let key = task.taskKey
            guard !present.contains(key) else { continue }
            present.insert(key)
            let prev = known[key]

            switch stat {
            case 12:
                let isComplete = task.isFinished
                if let prev, !prev.sawFinished, isComplete {
                    // 直接看到 100%（或服务端给出了完成时间）
                    if !eventKeys.contains(key) {
                        eventKeys.insert(key)
                        events.append(CompletionEvent(key: key,
                                                      storeKey: task.taskStoreKey,
                                                      name: task.taskName,
                                                      finishTime: task.taskFinishTime,
                                                      validatedByCompletedList: false))
                    }
                }
                known[key] = KnownTaskState(
                    percent: max(prev?.percent ?? 0, task.taskPercent),
                    sawFinished: (prev?.sawFinished ?? false) || isComplete
                )
                pendingVerification.remove(key)

            case 11:
                // 出现在已完成列表里 = 已验证完成
                if let prev, !prev.sawFinished, !eventKeys.contains(key) {
                    eventKeys.insert(key)
                    events.append(CompletionEvent(key: key,
                                                  storeKey: task.taskStoreKey,
                                                  name: task.taskName,
                                                  finishTime: task.taskFinishTime,
                                                  validatedByCompletedList: true))
                }
                known[key] = KnownTaskState(percent: 100, sawFinished: true)
                pendingVerification.remove(key)

            default:
                // 失败列表：只更新进度，不视作完成
                known[key] = KnownTaskState(percent: task.taskPercent,
                                            sawFinished: prev?.sawFinished ?? false)
            }
        }

        // 进行中列表里：之前未完成、这次不在列表里 → 只记为待验证，不产生事件
        if stat == 12 && completeListing {
            for (key, state) in known where !state.sawFinished && !present.contains(key) {
                pendingVerification.insert(key)
            }
        }
        if !firstObservation || !items.isEmpty { hasBaseline = true }
        return events
    }

    /// 批量删除/任务确实被用户删除后，忘掉这些 key，避免之后误判
    mutating func forget(keys: Set<String>) {
        for key in keys {
            known.removeValue(forKey: key)
            pendingVerification.remove(key)
        }
    }
}

// MARK: - “发现完成于”记录
//
// 旧版本持久化的 completionTimes 都是本地观察值（不是 115 的完成时间），只能显示为
// “发现完成于”。只有确实观测到状态变化的任务才记录观察时间；历史任务不记录，
// 避免把“今天第一次打开列表”的时间伪装成完成时间。

enum ObservedCompletionPolicy {
    /// 把本轮确认完成的 事件 写进观察时间表：
    /// - 服务端给了真实 finishTime 的，不需要观察值（顺手清掉旧记录）
    /// - 其余在本轮之前没有记录的，记为本轮观察时间
    static func apply(events: [CompletionEvent], existing: [String: Double], now: Double) -> [String: Double] {
        var result = existing
        for event in events {
            if event.finishTime > 0 {
                result.removeValue(forKey: event.storeKey)
            } else if result[event.storeKey] == nil {
                result[event.storeKey] = now
            }
        }
        return result
    }

    static let limit = 500

    /// 最多保留最新的 limit 条
    static func pruned(_ map: [String: Double], limit: Int = limit) -> [String: Double] {
        guard map.count > limit else { return map }
        let sorted = map.sorted { $0.value > $1.value }.prefix(limit)
        return Dictionary(uniqueKeysWithValues: sorted.map { ($0.key, $0.value) })
    }
}

// MARK: - 完成时间展示
enum TaskCompletionDisplay: Equatable {
    /// 不显示完成时间（未完成，或完成但既没有服务端时间也没有观察记录）
    case none
    /// 115 返回的真实完成时间 → “完成于”
    case finishedAt(Date)
    /// 本地首次观察到完成的时间 → “发现完成于”
    case observedAt(Date)

    static func resolve(isFinished: Bool, finishTime: Int, observedAt: Double?) -> TaskCompletionDisplay {
        guard isFinished else { return .none }
        if finishTime > 0 {
            return .finishedAt(Date(timeIntervalSince1970: Double(finishTime)))
        }
        if let observed = observedAt, observed > 0 {
            return .observedAt(Date(timeIntervalSince1970: observed))
        }
        return .none
    }
}

// MARK: - 前台 banner 文案
struct CompletionBanner: Equatable {
    let names: [String]
    let total: Int

    init(events: [CompletionEvent]) {
        var names: [String] = []
        var seen = Set<String>()
        for e in events where !seen.contains(e.key) {
            seen.insert(e.key)
            names.append(e.name)
        }
        self.names = Array(names.prefix(3))
        self.total = seen.count
    }

    var text: String {
        if total <= 0 { return "" }
        if total <= 3 {
            return "已完成：\(names.joined(separator: "、"))"
        }
        return "\(names.joined(separator: "、")) 等 \(total) 个任务已完成"
    }
}
